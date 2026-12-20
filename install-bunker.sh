#!/bin/bash
set -e

# ==============================================================================
# УСТАНОВЩИК ИЗОЛИРОВАННОГО СЕТЕВОГО БУНКЕРА (v27 - ФИНАЛЬНЫЙ)
# Включает: tun2socks + gost + dnsproxy, отключение IPv6, проброс Docker-портов
# (5433, 6380, 1026, 1081), mise для Ruby LSP, перехватчик ссылок xdg-open,
# тему Chrome #7F1D1D, утилиту bunker-run и диагностику check-bunker.
# ==============================================================================

if [ "$EUID" -eq 0 ]; then
  echo "❌ Запустите этот скрипт от имени обычного пользователя (без sudo). Скрипт сам запросит sudo при необходимости."
  exit 1
fi

echo "=== 🛡️ УСТАНОВКА ИЗОЛИРОВАННОГО БУНКЕРА (v27) ==="
read -rp "Введите прокси в формате HOST:PORT:USER:PASS: " PROXY_INPUT

IFS=':' read -r PROXY_HOST PROXY_PORT PROXY_USER PROXY_PASS <<< "$PROXY_INPUT"
if [ -z "$PROXY_HOST" ] || [ -z "$PROXY_PORT" ]; then
  echo "❌ Неверный формат прокси. Ожидается HOST:PORT:USER:PASS"
  exit 1
fi

USER_NAME="$USER"
USER_HOME="$HOME"

echo "1/8. Установка системных зависимостей..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl wget unzip tar jq netcat-openbsd iproute2 iptables ufw python3

echo "2/8. Загрузка бинарников tun2socks, gost и dnsproxy..."
ARCH="amd64"

if [ ! -x /usr/local/bin/tun2socks ]; then
  T2S_VER="v2.5.2"
  wget -q "https://github.com/xjasonlyu/tun2socks/releases/download/${T2S_VER}/tun2socks-linux-${ARCH}.zip" -O /tmp/t2s.zip
  unzip -qo /tmp/t2s.zip -d /tmp/t2s
  sudo mv /tmp/t2s/tun2socks-linux-${ARCH} /usr/local/bin/tun2socks
  sudo chmod +x /usr/local/bin/tun2socks
  rm -rf /tmp/t2s.zip /tmp/t2s
fi

if [ ! -x /usr/local/bin/gost ]; then
  GOST_VER="2.11.5"
  wget -q "https://github.com/ginuerzh/gost/releases/download/v${GOST_VER}/gost-linux-${ARCH}-${GOST_VER}.gz" -O /tmp/gost.gz
  gunzip -f /tmp/gost.gz
  sudo mv /tmp/gost /usr/local/bin/gost
  sudo chmod +x /usr/local/bin/gost
fi

if [ ! -x /usr/local/bin/dnsproxy ]; then
  DNS_VER="v0.73.3"
  wget -q "https://github.com/AdguardTeam/dnsproxy/releases/download/${DNS_VER}/dnsproxy-linux-${ARCH}-${DNS_VER}.tar.gz" -O /tmp/dnsproxy.tar.gz
  tar -xzf /tmp/dnsproxy.tar.gz -C /tmp
  sudo mv /tmp/linux-${ARCH}/dnsproxy /usr/local/bin/dnsproxy
  sudo chmod +x /usr/local/bin/dnsproxy
  rm -rf /tmp/dnsproxy.tar.gz /tmp/linux-${ARCH}
fi

echo "3/8. Настройка DNS и скрипта запуска /usr/local/bin/bunker-up.sh..."
sudo mkdir -p /etc/netns/bunker
echo "nameserver 127.0.0.1" | sudo tee /etc/netns/bunker/resolv.conf >/dev/null

sudo tee /usr/local/bin/bunker-up.sh >/dev/null <<EOF
#!/bin/bash
set -e
NS="bunker"
PROXY_HOST="${PROXY_HOST}"
PROXY_PORT="${PROXY_PORT}"
PROXY_USER="${PROXY_USER}"
PROXY_PASS="${PROXY_PASS}"

# Очистка старого состояния
pkill -f "gost.*10.200.1.1" 2>/dev/null || true
pkill -f "tun2socks.*tun0" 2>/dev/null || true
ip netns pids "\$NS" 2>/dev/null | xargs -r kill -9 2>/dev/null || true
ip netns del "\$NS" 2>/dev/null || true
ip link del veth-host 2>/dev/null || true

# 1. Создаём изолированное пространство имён и отключаем IPv6
ip netns add "\$NS"
ip netns exec "\$NS" ip link set lo up
ip netns exec "\$NS" sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
ip netns exec "\$NS" sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1

# 2. Виртуальный кабель veth-host <-> veth-bunker
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns "\$NS"
ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec "\$NS" ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec "\$NS" ip link set veth-bunker up

# Маршрут только до прокси-сервера через шлюз хоста
ip netns exec "\$NS" ip route add "\$PROXY_HOST/32" via 10.200.1.1 dev veth-bunker

# Мост SOCKS5 на хосте -> внешний прокси
if [ -n "\$PROXY_USER" ]; then
  /usr/local/bin/gost -L "socks5://10.200.1.1:1080" -F "http://\${PROXY_USER}:\${PROXY_PASS}@\${PROXY_HOST}:\${PROXY_PORT}" >/dev/null 2>&1 &
else
  /usr/local/bin/gost -L "socks5://10.200.1.1:1080" -F "http://\${PROXY_HOST}:\${PROXY_PORT}" >/dev/null 2>&1 &
fi

# Проброс локальных портов Docker (PostgreSQL 5433, Redis 6380, Mailcatcher 1026/1081)
for PORT in 5433 6380 1026 1081; do
  /usr/local/bin/gost -L "tcp://10.200.1.1:\${PORT}/127.0.0.1:\${PORT}" >/dev/null 2>&1 &
  ip netns exec "\$NS" /usr/local/bin/gost -L "tcp://127.0.0.1:\${PORT}/10.200.1.1:\${PORT}" >/dev/null 2>&1 &
done

# Полноценный UDP+TCP DNS для Node.js / Shopify CLI / Ruby
ip netns exec "\$NS" /usr/local/bin/dnsproxy -l 127.0.0.1 -p 53 -u tcp://8.8.8.8:53 -u tcp://1.1.1.1:53 >/dev/null 2>&1 &

# 3. Запускаем tun2socks внутри бункера
ip netns exec "\$NS" ip tuntap add mode tun dev tun0
ip netns exec "\$NS" ip addr add 198.18.0.1/15 dev tun0
ip netns exec "\$NS" ip link set dev tun0 up
ip netns exec "\$NS" ip route add default dev tun0

ip netns exec "\$NS" /usr/local/bin/tun2socks -device tun0 -proxy socks5://10.200.1.1:1080 >/dev/null 2>&1 &
sleep 1
EOF
sudo chmod +x /usr/local/bin/bunker-up.sh

echo "4/8. Настройка правил фаервола UFW для мостов..."
sudo ufw allow in on veth-host to any port 1080 proto tcp >/dev/null 2>&1 || true
for PORT in 5433 6380 1026 1081; do
  sudo ufw allow in on veth-host to any port \$PORT proto tcp >/dev/null 2>&1 || true
done

echo "5/8. Создание перехватчика ссылок и утилит bunker-run / check-bunker..."
sudo mkdir -p /usr/local/bunker-bin

sudo tee /usr/local/bunker-bin/xdg-open >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="${USER_HOME}/.chrome-bunker" --load-extension="${USER_HOME}/.chrome-bunker-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bunker-bin/xdg-open

sudo tee /usr/local/bin/bunker-browser >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="${USER_HOME}/.chrome-bunker" --load-extension="${USER_HOME}/.chrome-bunker-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bin/bunker-browser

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

EXT_IP=$(curl -s -m 5 https://icanhazip.com | tr -d "
")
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

echo "6/8. Разрешение запуска без пароля (sudoers) для скриптов бункера..."
sudo tee /etc/sudoers.d/bunker-nopasswd >/dev/null <<EOF
${USER_NAME} ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/sbin/ip netns exec bunker *
EOF
sudo chmod 0440 /etc/sudoers.d/bunker-nopasswd

echo "7/8. Создание профилей, красной темы #7F1D1D и настроек VS Code (mise + Ruby LSP)..."
mkdir -p "${USER_HOME}/.chrome-bunker" "${USER_HOME}/.chrome-bunker-theme" "${USER_HOME}/.vscode-bunker/User" "${USER_HOME}/.local/share/applications"

python3 - <<PYEOF
import json, os, shutil

def hex_to_rgb(h):
    h = h.lstrip("#")
    return [int(h[i:i+2], 16) for i in (0, 2, 4)]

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

with open(os.path.expanduser("~/.chrome-bunker-theme/manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)

settings_path = os.path.expanduser("~/.vscode-bunker/User/settings.json")
data = {}
if os.path.exists(settings_path):
    try:
        with open(settings_path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        pass

data["window.title"] = "🛡️ [BUNKER] \${dirty}\${activeEditorShort}\${separator}\${rootName}"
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
    data["rubyLsp.rubyVersionManager"] = {
        "identifier": "mise",
        "miseExecutablePath": mise_bin
    }

env = data.setdefault("terminal.integrated.env.linux", {})
env["PATH"] = "/usr/local/bunker-bin:" + os.path.expanduser("~/.local/share/mise/shims:") + "\${env:PATH}"
env["BROWSER"] = "/usr/local/bin/bunker-browser"

with open(settings_path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=4, ensure_ascii=False)
PYEOF

echo "8/8. Создание ярлыков приложений и запуск бункера..."
tee "${USER_HOME}/.local/share/applications/chrome-bunker.desktop" >/dev/null <<EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Изолированный Chrome через прокси
Exec=bash -c "ip netns list | grep -q '^bunker' || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${USER_NAME} DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY google-chrome --user-data-dir=${USER_HOME}/.chrome-bunker --load-extension=${USER_HOME}/.chrome-bunker-theme --no-first-run"
Icon=google-chrome
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

tee "${USER_HOME}/.local/share/applications/vscode-bunker.desktop" >/dev/null <<EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Изолированный VS Code через прокси
Exec=bash -c "ip netns list | grep -q '^bunker' || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${USER_NAME} DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY PATH=/usr/local/bunker-bin:${USER_HOME}/.local/share/mise/shims:\$PATH BROWSER=/usr/local/bin/bunker-browser code --user-data-dir=${USER_HOME}/.vscode-bunker --no-sandbox"
Icon=vscode
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

update-desktop-database "${USER_HOME}/.local/share/applications" 2>/dev/null || true

sudo /usr/local/bin/bunker-up.sh
/usr/local/bin/check-bunker
echo "=== 🎉 УСТАНОВКА ЗАВЕРШЕНА ==="
