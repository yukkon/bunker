#!/bin/bash
set -e

echo "========================================================"
echo "🛡️  УСТАНОВКА ИЗОЛИРОВАННОГО БУНКЕРА (ВЕРСИЯ 28)"
echo "========================================================"

read -p "Введите прокси одной строкой (HOST:PORT:USER:PASS): " PROXY_STR
IFS=':' read -r PROXY_HOST PROXY_PORT PROXY_USER PROXY_PASS <<< "$PROXY_STR"

if [ -z "$PROXY_HOST" ] || [ -z "$PROXY_PORT" ]; then
  echo "❌ Ошибка: неверный формат прокси. Ожидается HOST:PORT:USER:PASS"
  exit 1
fi

echo "📦 Установка необходимых пакетов..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl wget jq iproute2 iptables netcat-openbsd python3-pil unzip >/dev/null

# 1. Установка tun2socks
if [ ! -x /usr/local/bin/tun2socks ]; then
  echo "⬇️ Скачивание tun2socks..."
  wget -q "https://github.com/xjasonlyu/tun2socks/releases/download/v2.5.2/tun2socks-linux-amd64.zip" -O /tmp/tun2socks.zip
  unzip -qo /tmp/tun2socks.zip -d /tmp/
  sudo mv /tmp/tun2socks-linux-amd64 /usr/local/bin/tun2socks
  sudo chmod +x /usr/local/bin/tun2socks
  rm -f /tmp/tun2socks.zip
fi

# 2. Установка gost
if [ ! -x /usr/local/bin/gost ]; then
  echo "⬇️ Скачивание gost..."
  wget -q "https://github.com/ginuerzh/gost/releases/download/v2.11.5/gost-linux-amd64-2.11.5.gz" -O /tmp/gost.gz
  gunzip -f /tmp/gost.gz
  sudo mv /tmp/gost /usr/local/bin/gost
  sudo chmod +x /usr/local/bin/gost
fi

# 3. Установка dnsproxy (UDP+TCP DNS для Node.js / Shopify CLI)
if [ ! -x /usr/local/bin/dnsproxy ]; then
  echo "⬇️ Скачивание dnsproxy..."
  wget -q "https://github.com/AdguardTeam/dnsproxy/releases/download/v0.73.3/dnsproxy-linux-amd64-v0.73.3.tar.gz" -O /tmp/dnsproxy.tar.gz
  tar -xzf /tmp/dnsproxy.tar.gz -C /tmp/
  sudo mv /tmp/linux-amd64/dnsproxy /usr/local/bin/dnsproxy
  sudo chmod +x /usr/local/bin/dnsproxy
  rm -rf /tmp/dnsproxy.tar.gz /tmp/linux-amd64
fi

# 4. Создание основного скрипта запуска сети /usr/local/bin/bunker-up.sh
sudo tee /usr/local/bin/bunker-up.sh >/dev/null <<EOF
#!/bin/bash
set -e

NS="bunker"
PROXY_HOST="$PROXY_HOST"
PROXY_PORT="$PROXY_PORT"
PROXY_USER="$PROXY_USER"
PROXY_PASS="$PROXY_PASS"

# Очистка старых процессов и сети при перезапуске
pkill -f "tun2socks.*tun0" 2>/dev/null || true
pkill -f "gost -L.*10.200.1.1" 2>/dev/null || true
pkill -f "gost -L.*1080" 2>/dev/null || true
pkill -f "dnsproxy -l 127.0.0.1" 2>/dev/null || true
ip netns del \$NS 2>/dev/null || true
ip link del veth-host 2>/dev/null || true

# Создание изолированного сетевого пространства и отключение IPv6
ip netns add \$NS
ip netns exec \$NS ip link set lo up
ip netns exec \$NS sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
ip netns exec \$NS sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1

# Создание виртуального кабеля veth-host <-> veth-bunker
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns \$NS
ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec \$NS ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec \$NS ip link set veth-bunker up

# Настройка DNS внутри бункера
mkdir -p /etc/netns/\$NS
echo "nameserver 127.0.0.1" > /etc/netns/\$NS/resolv.conf

# Разрешаем доступ к прокси через шлюз хоста и включаем NAT на хосте
MAIN_IF=\$(ip -o route get 8.8.8.8 | awk '{print \$5; exit}')
sysctl -w net.ipv4.ip_forward=1 >/dev/null
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -o "\$MAIN_IF" -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -o "\$MAIN_IF" -j MASQUERADE
iptables -C FORWARD -i veth-host -o "\$MAIN_IF" -j ACCEPT 2>/dev/null || iptables -A FORWARD -i veth-host -o "\$MAIN_IF" -j ACCEPT
iptables -C FORWARD -i "\$MAIN_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -A FORWARD -i "\$MAIN_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT

# Маршрут до самого прокси-сервера
PROXY_IP=\$(getent ahostsv4 "\$PROXY_HOST" | awk '{print \$1; exit}')
[ -z "\$PROXY_IP" ] && PROXY_IP="\$PROXY_HOST"
ip netns exec \$NS ip route add "\$PROXY_IP/32" via 10.200.1.1 dev veth-bunker

# Локальный SOCKS5-мост внутри бункера для tun2socks
if [ -n "\$PROXY_USER" ]; then
  AUTH_PART="\${PROXY_USER}:\${PROXY_PASS}@"
else
  AUTH_PART=""
fi
ip netns exec \$NS /usr/local/bin/gost -L "socks5://127.0.0.1:1080" -F "socks5://\${AUTH_PART}\${PROXY_IP}:\${PROXY_PORT}" >/dev/null 2>&1 &
sleep 1

# Проброс портов Docker (PostgreSQL 5433, Redis 6380, Mailcatcher 1026/1081)
# На хосте слушаем строго 10.200.1.1, чтобы не конфликтовать с Docker на 127.0.0.1
for PORT in 5433 6380 1026 1081; do
  /usr/local/bin/gost -L "tcp://10.200.1.1:\${PORT}/127.0.0.1:\${PORT}" >/dev/null 2>&1 &
  ip netns exec \$NS /usr/local/bin/gost -L "tcp://127.0.0.1:\${PORT}/10.200.1.1:\${PORT}" >/dev/null 2>&1 &
  ufw allow in on veth-host to any port \$PORT proto tcp >/dev/null 2>&1 || true
done

# Полноценный UDP+TCP DNS для Node.js / Shopify CLI
ip netns exec \$NS /usr/local/bin/dnsproxy -l 127.0.0.1 -p 53 -u tcp://8.8.8.8:53 -u tcp://1.1.1.1:53 >/dev/null 2>&1 &

# Запуск tun2socks и перевод всего дефолтного трафика в tun0
ip netns exec \$NS ip tuntap add mode tun dev tun0
ip netns exec \$NS ip addr add 198.18.0.1/15 dev tun0
ip netns exec \$NS ip link set dev tun0 up
ip netns exec \$NS /usr/local/bin/tun2socks -device tun0 -proxy socks5://127.0.0.1:1080 >/dev/null 2>&1 &
sleep 1
ip netns exec \$NS ip route add default dev tun0
EOF
sudo chmod +x /usr/local/bin/bunker-up.sh

# 5. Настройка беспарольного sudo для управления бункером
echo "$USER ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/sbin/ip netns exec bunker *" | sudo tee /etc/sudoers.d/bunker >/dev/null
sudo chmod 0440 /etc/sudoers.d/bunker

# 6. Перехватчики браузера и ссылок для изоляции от основной системы
sudo mkdir -p /usr/local/bunker-bin
sudo tee /usr/local/bunker-bin/xdg-open >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="$HOME/.chrome-bunker" --load-extension="$HOME/.chrome-bunker-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bunker-bin/xdg-open

sudo tee /usr/local/bin/bunker-browser >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="$HOME/.chrome-bunker" --load-extension="$HOME/.chrome-bunker-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bin/bunker-browser

# 7. Универсальная утилита bunker-run
sudo tee /usr/local/bin/bunker-run >/dev/null <<'EOF'
#!/bin/bash
if [ $# -eq 0 ]; then
  echo "Использование: bunker-run <команда и аргументы>"
  exit 1
fi
ip netns list | grep -q "^bunker" || sudo /usr/local/bin/bunker-up.sh
exec sudo ip netns exec bunker sudo -u "$USER"   DISPLAY="$DISPLAY"   XAUTHORITY="$XAUTHORITY"   WAYLAND_DISPLAY="$WAYLAND_DISPLAY"   XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR"   PATH="/usr/local/bunker-bin:$HOME/.local/share/mise/shims:$PATH"   BROWSER="/usr/local/bin/bunker-browser"   "$@"
EOF
sudo chmod +x /usr/local/bin/bunker-run

# 8. Утилита диагностики check-bunker
sudo tee /usr/local/bin/check-bunker >/dev/null <<'EOF'
#!/bin/bash
GREEN='[0;32m'
RED='[0;31m'
YELLOW='[1;33m'
NC='[0m'

echo -e "${YELLOW}=== 🛡️ ПРОВЕРКА ИЗОЛИРОВАННОГО БУНКЕРА ===${NC}"
if ! ip netns list | grep -q "^bunker"; then
  echo -e "${RED}❌ Пространство имён bunker НЕ запущено${NC}"
  exit 1
fi
echo -e "${GREEN}✅ Пространство имён bunker активно${NC}"

bunker-run bash -c '
GREEN="[0;32m"
RED="[0;31m"
NC="[0m"
IFACES=$(ip -o link show | awk -F": " "{print \$2}" | cut -d"@" -f1 | tr "
" " ")
echo -e "${GREEN}✅ Интерфейсы внутри:${NC} $IFACES"
if ip -6 addr show | grep -q "inet6"; then
  echo -e "${RED}❌ Обнаружен IPv6 внутри бункера!${NC}"
else
  echo -e "${GREEN}✅ IPv6 полностью отключён${NC}"
fi
EXT_IP=$(curl -s -m 5 https://icanhazip.com)
if [ -n "$EXT_IP" ]; then
  echo -e "${GREEN}✅ Внешний IP бункера:${NC} $EXT_IP"
else
  echo -e "${RED}❌ Нет выхода в интернет через прокси/туннель${NC}"
fi
if node -e "require("dns").lookup("shopify.com", e => process.exit(e ? 1 : 0))" 2>/dev/null; then
  echo -e "${GREEN}✅ DNS (Node.js / c-ares) работает${NC}"
else
  echo -e "${RED}❌ Ошибка DNS в Node.js${NC}"
fi
for p in 5433 6380 1026 1081; do
  if nc -zv -w 2 127.0.0.1 $p >/dev/null 2>&1; then
    echo -e "${GREEN}✅ Локальный мост порта $p (Docker) доступен${NC}"
  else
    echo -e "${RED}❌ Порт $p недоступен (проверьте Docker)${NC}"
  fi
done
echo -e "${GREEN}✅ Перехватчик браузера:${NC} $(which xdg-open)"
'
EOF
sudo chmod +x /usr/local/bin/check-bunker

# 9. Визуальное оформление: бордовая тема Chrome (#7F1D1D) и настройки VS Code + mise
python3 - <<'PYEOF'
import json, os, shutil
from PIL import Image, ImageDraw

def hex_to_rgb(h):
    h = h.lstrip("#")
    return list(int(h[i:i+2], 16) for i in (0, 2, 4))

# Тема Chrome
theme_dir = os.path.expanduser("~/.chrome-bunker-theme")
os.makedirs(theme_dir, exist_ok=True)
manifest = {
    "manifest_version": 3,
    "version": "1.0",
    "name": "Bunker Red Theme",
    "theme": {
        "colors": {
            "frame": hex_to_rgb("#7F1D1D"),
            "frame_inactive": hex_to_rgb("#450A0A"),
            "toolbar": hex_to_rgb("#991B1B"),
            "tab_text": hex_to_rgb("#FFFFFF"),
            "tab_background_text": hex_to_rgb("#FCA5A5"),
            "bookmark_text": hex_to_rgb("#FFFFFF"),
            "ntp_background": hex_to_rgb("#18181B"),
            "ntp_text": hex_to_rgb("#FFFFFF")
        }
    }
}
with open(os.path.join(theme_dir, "manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)

# Настройки VS Code (Bunker) + mise
vscode_user = os.path.expanduser("~/.vscode-bunker/User")
os.makedirs(vscode_user, exist_ok=True)
settings_path = os.path.join(vscode_user, "settings.json")
data = {}
if os.path.exists(settings_path):
    try:
        with open(settings_path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        pass

data["window.title"] = "🛡️ [BUNKER] ${dirty}${activeEditorShort}${separator}${rootName}"
data["workbench.colorCustomizations"] = {
    "titleBar.activeBackground": "#7F1D1D",
    "titleBar.activeForeground": "#FFFFFF",
    "titleBar.inactiveBackground": "#450A0A",
    "titleBar.inactiveForeground": "#FCA5A5",
    "statusBar.background": "#7F1D1D",
    "statusBar.foreground": "#FFFFFF",
    "activityBar.background": "#450A0A",
    "activityBar.foreground": "#FFFFFF"
}

mise_bin = shutil.which("mise") or os.path.expanduser("~/.local/bin/mise")
if os.path.exists(mise_bin):
    data["rubyLsp.rubyVersionManager"] = {"identifier": "mise", "miseExecutablePath": mise_bin}
if os.path.exists("web/Gemfile"):
    data["rubyLsp.bundleGemfile"] = "${workspaceFolder}/web/Gemfile"

env = data.setdefault("terminal.integrated.env.linux", {})
env["PATH"] = "/usr/local/bunker-bin:" + os.path.expanduser("~/.local/share/mise/shims:") + "${env:PATH}"
env["BROWSER"] = "/usr/local/bin/bunker-browser"

with open(settings_path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=4, ensure_ascii=False)

# PNG-иконки со щитом
icon_dir = os.path.expanduser("~/.local/share/icons/hicolor/128x128/apps")
os.makedirs(icon_dir, exist_ok=True)
for name, bg in [("chrome-bunker.png", "#991B1B"), ("vscode-bunker.png", "#7F1D1D")]:
    img = Image.new("RGBA", (128, 128), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    draw.polygon([(64, 8), (116, 28), (116, 68), (64, 120), (12, 68), (12, 28)], fill=bg, outline="#FFFFFF")
    img.save(os.path.join(icon_dir, name))
PYEOF

# 10. Ярлыки в меню приложений
mkdir -p "$HOME/.local/share/applications"

cat <<EOF > "$HOME/.local/share/applications/chrome-bunker.desktop"
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Изолированный Chrome через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u $USER DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY google-chrome --user-data-dir=$HOME/.chrome-bunker --load-extension=$HOME/.chrome-bunker-theme --no-first-run"
Icon=$HOME/.local/share/icons/hicolor/128x128/apps/chrome-bunker.png
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

cat <<EOF > "$HOME/.local/share/applications/vscode-bunker.desktop"
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Изолированный VS Code через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u $USER DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY PATH=/usr/local/bunker-bin:$HOME/.local/share/mise/shims:\$PATH BROWSER=/usr/local/bin/bunker-browser code --user-data-dir=$HOME/.vscode-bunker"
Icon=$HOME/.local/share/icons/hicolor/128x128/apps/vscode-bunker.png
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true

echo "🚀 Запуск бункера и контрольная проверка..."
sudo /usr/local/bin/bunker-up.sh
check-bunker
