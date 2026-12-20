#!/usr/bin/env bash
set -euo pipefail

echo "========================================================"
echo "🛡️  УСТАНОВКА ИЗОЛИРОВАННОГО БУНКЕРА (ЭТАЛОННАЯ ВЕРСИЯ 41)"
echo "========================================================"

# 1. Интерактивный ввод прокси или авто-подхват из /etc/bunker/proxy.conf
if [ -f /etc/bunker/proxy.conf ]; then
  source /etc/bunker/proxy.conf
  echo "ℹ️ Найден сохранённый конфиг /etc/bunker/proxy.conf (${PROXY_HOST}:${PROXY_PORT})."
  read -p "Нажмите Enter, чтобы использовать его, или введите новый (HOST:PORT:USER:PASS): " PROXY_STR
else
  read -p "Введите HTTP-прокси одной строкой (HOST:PORT:USER:PASS): " PROXY_STR
fi

if [ -n "${PROXY_STR:-}" ]; then
  IFS=':' read -r PROXY_HOST PROXY_PORT PROXY_USER PROXY_PASS <<< "$PROXY_STR"
fi

if [ -z "${PROXY_HOST:-}" ] || [ -z "${PROXY_PORT:-}" ]; then
  echo "❌ Ошибка: неверный формат прокси. Ожидается HOST:PORT:USER:PASS"
  exit 1
fi

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
BUNKER_PROFILES="${REAL_HOME}/.bunker-profiles"

echo "📦 Установка необходимых пакетов..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl wget jq iproute2 iptables netcat-openbsd dnsutils python3-pil unzip >/dev/null

# 2. Установка tun2socks (v2.5.2 — поддерживает флаг --device)
if [ ! -x /usr/local/bin/tun2socks ]; then
  echo "⬇️ Скачивание tun2socks..."
  wget -q "https://github.com/xjasonlyu/tun2socks/releases/download/v2.5.2/tun2socks-linux-amd64.zip" -O /tmp/tun2socks.zip
  unzip -qo /tmp/tun2socks.zip -d /tmp/
  sudo mv /tmp/tun2socks-linux-amd64 /usr/local/bin/tun2socks
  sudo chmod +x /usr/local/bin/tun2socks
  rm -f /tmp/tun2socks.zip
fi

# 3. Установка gost v2.11.5 (поддерживает цепочку socks5:// -> http://)
if [ ! -x /usr/local/bin/gost ]; then
  echo "⬇️ Скачивание gost..."
  wget -q "https://github.com/ginuerzh/gost/releases/download/v2.11.5/gost-linux-amd64-2.11.5.gz" -O /tmp/gost.gz
  gunzip -f /tmp/gost.gz
  sudo mv /tmp/gost /usr/local/bin/gost
  sudo chmod +x /usr/local/bin/gost
fi

# 4. Установка dnsproxy v0.73.3 (полноценный UDP+TCP DNS для Node.js / Shopify CLI / curl)
if [ ! -x /usr/local/bin/dnsproxy ]; then
  echo "⬇️ Скачивание dnsproxy..."
  wget -q "https://github.com/AdguardTeam/dnsproxy/releases/download/v0.73.3/dnsproxy-linux-amd64-v0.73.3.tar.gz" -O /tmp/dnsproxy.tar.gz
  tar -xzf /tmp/dnsproxy.tar.gz -C /tmp/
  sudo mv /tmp/linux-amd64/dnsproxy /usr/local/bin/dnsproxy
  sudo chmod +x /usr/local/bin/dnsproxy
  rm -rf /tmp/dnsproxy.tar.gz /tmp/linux-amd64
fi

# 5. Сохранение реквизитов HTTP-прокси
sudo mkdir -p /etc/bunker
sudo tee /etc/bunker/proxy.conf >/dev/null <<EOF
PROXY_HOST="${PROXY_HOST}"
PROXY_PORT="${PROXY_PORT}"
PROXY_USER="${PROXY_USER}"
PROXY_PASS="${PROXY_PASS}"
EOF
sudo chmod 600 /etc/bunker/proxy.conf

# 6. Создание структуры профилей VS Code и Chrome (~/.bunker-profiles, без переноса ~/.claude)
mkdir -p \
  "${BUNKER_PROFILES}/vscode/User" \
  "${BUNKER_PROFILES}/chrome" \
  "${BUNKER_PROFILES}/chrome-theme" \
  "${BUNKER_PROFILES}/secrets/data" \
  "${BUNKER_PROFILES}/secrets/config"
chmod 700 "${BUNKER_PROFILES}"

if [ -d "${REAL_HOME}/.vscode-bunker" ] && [ -z "$(ls -A "${BUNKER_PROFILES}/vscode" 2>/dev/null)" ]; then
  cp -a "${REAL_HOME}/.vscode-bunker/." "${BUNKER_PROFILES}/vscode/"
elif [ -d "${REAL_HOME}/.config/Code" ] && [ -z "$(ls -A "${BUNKER_PROFILES}/vscode" 2>/dev/null)" ]; then
  cp -a "${REAL_HOME}/.config/Code/." "${BUNKER_PROFILES}/vscode/"
fi

if [ -d "${REAL_HOME}/.chrome-bunker" ] && [ -z "$(ls -A "${BUNKER_PROFILES}/chrome" 2>/dev/null)" ]; then
  cp -a "${REAL_HOME}/.chrome-bunker/." "${BUNKER_PROFILES}/chrome/"
fi

# Очистка следов расширения Claude в обычном профиле VS Code (~/.config/Code), не запуская его
rm -rf \
  "${REAL_HOME}/.config/Code/User/globalStorage/anthropic."* \
  "${REAL_HOME}/.config/Code/User/globalStorage/state.vscdb"* \
  "${REAL_HOME}/.config/Code/Local Storage/"* \
  "${REAL_HOME}/.config/Code/Session Storage/"* 2>/dev/null || true

# Симлинк gem для совместимости с mise / RubyGems при переопределении XDG_DATA_HOME
mkdir -p "${REAL_HOME}/.local/share/gem"
rm -rf "${BUNKER_PROFILES}/secrets/data/gem"
ln -s "${REAL_HOME}/.local/share/gem" "${BUNKER_PROFILES}/secrets/data/gem"

chown -R "${REAL_USER}:${REAL_USER}" "${BUNKER_PROFILES}"

# 7. Основной скрипт запуска сети /usr/local/bin/bunker-up.sh
# Точная логика вашего рабочего /usr/local/bin/bunker-up.sh + проброс портов Docker через ядро (iptables DNAT) без конфликта с 0.0.0.0
sudo tee /usr/local/bin/bunker-up.sh >/dev/null <<'EOF'
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
source /etc/bunker/proxy.conf
NS="bunker"

ip netns del $NS 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
pkill -f "gost -L" 2>/dev/null || true
pkill -f "tun2socks.*tun0" 2>/dev/null || true
pkill -f "dnsproxy -l 127.0.0.1" 2>/dev/null || true

# Включаем форвардинг, route_localnet и NAT на хосте + разрешаем транзит в UFW
sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
sysctl -w net.ipv4.conf.all.route_localnet=1 >/dev/null 2>&1
if command -v ufw >/dev/null 2>&1; then
    ufw route allow in on veth-host >/dev/null 2>&1 || true
    ufw route allow out on veth-host >/dev/null 2>&1 || true
fi
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -j MASQUERADE
iptables -C FORWARD -i veth-host -j ACCEPT 2>/dev/null || \
  iptables -I FORWARD 1 -i veth-host -j ACCEPT
iptables -C FORWARD -o veth-host -j ACCEPT 2>/dev/null || \
  iptables -I FORWARD 1 -o veth-host -j ACCEPT

# Разрешаем адрес прокси на хосте
RESOLVED_PROXY_IP=$(getent ahostsv4 "$PROXY_HOST" | awk '{print $1; exit}')
if [ -z "$RESOLVED_PROXY_IP" ]; then
    RESOLVED_PROXY_IP="$PROXY_HOST"
fi

# Создаём сетевое пространство и виртуальный кабель
ip netns add $NS
ip netns exec $NS ip link set lo up
ip netns exec $NS sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
ip netns exec $NS sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1

ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns $NS

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec $NS ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec $NS ip link set veth-bunker up

# Поднимаем TUN-интерфейс внутри бункера
ip netns exec $NS ip tuntap add mode tun dev tun0
ip netns exec $NS ip addr add 198.18.0.1/15 dev tun0
ip netns exec $NS ip link set dev tun0 up

# Прямой маршрут ТОЛЬКО к IP вашего прокси-сервера через veth-bunker
ip netns exec $NS ip route add "$RESOLVED_PROXY_IP"/32 via 10.200.1.1 dev veth-bunker

# Весь остальной трафик идёт строго в tun0
ip netns exec $NS ip route add default dev tun0

if [ -n "${PROXY_USER:-}" ]; then
    DIRECT_PROXY_URL="http://${PROXY_USER}:${PROXY_PASS}@${RESOLVED_PROXY_IP}:${PROXY_PORT}"
else
    DIRECT_PROXY_URL="http://${RESOLVED_PROXY_IP}:${PROXY_PORT}"
fi

# 1. Запускаем SOCKS5-мост внутри бункера -> внешний HTTP-прокси
ip netns exec $NS /usr/local/bin/gost -L "socks5://127.0.0.1:1080" -F "${DIRECT_PROXY_URL}" >/var/log/bunker-gost.log 2>&1 &

# 2. Полноценный UDP+TCP DNS для Node.js / Shopify CLI
ip netns exec $NS /usr/local/bin/dnsproxy -l 127.0.0.1 -p 53 -u tcp://8.8.8.8:53 -u tcp://1.1.1.1:53 >/dev/null 2>&1 &

# 3. Мосты к Docker-сервисам хоста (6379, 5433, 6380, 1026, 1081):
# На хосте используем iptables DNAT (без занятия сокетов, чтобы не блокировать 0.0.0.0 в Docker Compose),
# а внутри бункера пробрасываем 127.0.0.1:PORT -> 10.200.1.1:PORT
for PORT in 6379 5433 6380 1026 1081; do
  iptables -t nat -C PREROUTING -i veth-host -d 10.200.1.1 -p tcp --dport "$PORT" -j DNAT --to-destination "127.0.0.1:${PORT}" 2>/dev/null || \
    iptables -t nat -A PREROUTING -i veth-host -d 10.200.1.1 -p tcp --dport "$PORT" -j DNAT --to-destination "127.0.0.1:${PORT}"
  ip netns exec $NS /usr/local/bin/gost -L "tcp://127.0.0.1:${PORT}/10.200.1.1:${PORT}" >/dev/null 2>&1 &
done

# 4. Запускаем tun2socks
ip netns exec $NS /usr/local/bin/tun2socks --device tun0 --proxy socks5://127.0.0.1:1080 >/var/log/bunker-tun.log 2>&1 &

# 5. Настраиваем DNS внутри бункера с принудительным использованием TCP (use-vc)
mkdir -p /etc/netns/$NS
cat << DNS_EOF > /etc/netns/$NS/resolv.conf
nameserver 127.0.0.1
options use-vc
DNS_EOF

sleep 1
EOF
sudo chmod 700 /usr/local/bin/bunker-up.sh

# 8. Скрипт остановки бункера (/usr/local/bin/bunker-down.sh)
sudo tee /usr/local/bin/bunker-down.sh >/dev/null <<'EOF'
#!/bin/bash
pkill -f "tun2socks.*tun0" 2>/dev/null || true
pkill -f "gost -L" 2>/dev/null || true
pkill -f "dnsproxy -l 127.0.0.1" 2>/dev/null || true
ip netns del bunker 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
EOF
sudo chmod 755 /usr/local/bin/bunker-down.sh

# 9. Настройка беспарольного sudo (как в вашем /etc/sudoers.d/bunker)
sudo rm -f /etc/sudoers.d/bunker /etc/sudoers.d/bunker-nopasswd
echo "${REAL_USER} ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/sbin/ip netns exec bunker *, /sbin/ip netns exec bunker *, /usr/bin/ip netns exec bunker *" | sudo tee /etc/sudoers.d/bunker-nopasswd >/dev/null
sudo chmod 0440 /etc/sudoers.d/bunker-nopasswd
sudo visudo -cf /etc/sudoers.d/bunker-nopasswd

# 10. Перехватчики браузера и ссылок (изолированный профиль ~/.bunker-profiles/chrome)
sudo mkdir -p /usr/local/bunker-bin
sudo tee /usr/local/bunker-bin/xdg-open >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="${BUNKER_PROFILES}/chrome" --password-store="basic" --load-extension="${BUNKER_PROFILES}/chrome-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bunker-bin/xdg-open

sudo tee /usr/local/bin/bunker-browser >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="${BUNKER_PROFILES}/chrome" --password-store="basic" --load-extension="${BUNKER_PROFILES}/chrome-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bin/bunker-browser

# 11. Эталонный /usr/local/bin/in-bunker (+ симлинк bunker-run)
sudo tee /usr/local/bin/in-bunker >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if ! ip netns list | grep -q "^bunker"; then
  sudo /usr/local/bin/bunker-up.sh
fi

TARGET_USER="${SUDO_USER:-$USER}"
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
BUNKER_PROFILES="${TARGET_HOME}/.bunker-profiles"

mkdir -p \
  "${BUNKER_PROFILES}/vscode" \
  "${BUNKER_PROFILES}/chrome" \
  "${BUNKER_PROFILES}/secrets/data" \
  "${BUNKER_PROFILES}/secrets/config"

exec sudo ip netns exec bunker sudo -u "$TARGET_USER" \
  /usr/bin/env \
    HOME="$TARGET_HOME" \
    USER="$TARGET_USER" \
    PATH="/usr/local/bunker-bin:${TARGET_HOME}/.local/share/mise/shims:${PATH}" \
    BROWSER="/usr/local/bin/bunker-browser" \
    XDG_DATA_HOME="${BUNKER_PROFILES}/secrets/data" \
    XDG_CONFIG_HOME="${BUNKER_PROFILES}/secrets/config" \
    MISE_DATA_DIR="${TARGET_HOME}/.local/share/mise" \
    MISE_CONFIG_DIR="${TARGET_HOME}/.config/mise" \
    MISE_CACHE_DIR="${TARGET_HOME}/.cache/mise" \
    GEM_HOME="${TARGET_HOME}/.local/share/gem/ruby/3.4.0" \
    GEM_PATH="${TARGET_HOME}/.local/share/gem/ruby/3.4.0:${TARGET_HOME}/.local/share/mise/installs/ruby/3.4.8/lib/ruby/gems/3.4.0" \
    GNOME_KEYRING_CONTROL="" \
    SSH_AUTH_SOCK="" \
    DBUS_SESSION_BUS_ADDRESS="" \
    DISPLAY="${DISPLAY:-:0}" \
    XAUTHORITY="${XAUTHORITY:-}" \
    WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" \
    XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u "$TARGET_USER")}" \
    "$@"
EOF
sudo chmod 755 /usr/local/bin/in-bunker
sudo rm -f /usr/local/bin/bunker-run
sudo ln -s /usr/local/bin/in-bunker /usr/local/bin/bunker-run

# 12. Эталонный /usr/local/bin/check-bunker
sudo tee /usr/local/bin/check-bunker >/dev/null <<'EOF'
#!/usr/bin/env bash
echo "=== 🛡️ ПРОВЕРКА ИЗОЛИРОВАННОГО БУНКЕРА ==="

CURRENT_NS=$(ip netns identify 2>/dev/null || true)

if [[ "$CURRENT_NS" == "bunker" ]]; then
  RUN_IN_NS=""
  echo "✅ Запущено непосредственно внутри пространства имён bunker"
else
  if ! ip netns list | grep -q "^bunker"; then
    echo "❌ Пространство имён bunker не запущено"
    exit 1
  fi
  RUN_IN_NS="sudo ip netns exec bunker"
  echo "✅ Пространство имён bunker активно (проверка с хоста)"
fi

IFACES=$($RUN_IN_NS ip -o link show | awk -F": " '{print $2}' | cut -d"@" -f1 | tr "\n" " ")
echo "✅ Интерфейсы внутри: ${IFACES}"

if $RUN_IN_NS ip -6 addr show | grep -q "inet6"; then
  echo "⚠️ IPv6 активен внутри бункера"
else
  echo "✅ IPv6 полностью отключён"
fi

if $RUN_IN_NS grep -q "use-vc" /etc/resolv.conf 2>/dev/null; then
  echo "✅ TCP-DNS (options use-vc) активен"
else
  echo "⚠️ В /etc/netns/bunker/resolv.conf отсутствует options use-vc"
fi

EXT_IP=$($RUN_IN_NS curl -s -m 6 https://api.ipify.org || $RUN_IN_NS curl -s -m 6 https://icanhazip.com || true)
if [[ -n "$EXT_IP" ]]; then
  echo "✅ Внешний IP бункера: ${EXT_IP}"
else
  echo "❌ Не удалось получить внешний IP через curl"
fi

if [[ "$CURRENT_NS" == "bunker" ]]; then
  if [[ -z "${GNOME_KEYRING_CONTROL:-}" ]] && [[ "${XDG_DATA_HOME:-}" == *".bunker-profiles"* ]]; then
    echo "✅ Изоляция ключей и профилей (~/.bunker-profiles) активна"
  else
    echo "⚠️ Окружение не изолировано от системного keyring (проверьте in-bunker)"
  fi
fi

for PORT in 6379 5433 6380 1026 1081; do
  if $RUN_IN_NS bash -c "echo >/dev/tcp/10.200.1.1/${PORT}" 2>/dev/null; then
    echo "✅ Локальный мост порта ${PORT} (Docker) доступен и слушает"
  else
    echo "ℹ️ Локальный мост порта ${PORT} (Docker) готов (контейнер на хосте не запущен)"
  fi
done
EOF
sudo chmod 755 /usr/local/bin/check-bunker

# 13. Визуальное оформление: бордовая тема Chrome, настройки VS Code + mise и иконки со щитом
sudo mkdir -p /usr/local/share/icons/bunker
sudo python3 - "${REAL_HOME}" <<'PYEOF'
import sys, json, os, shutil, glob
from PIL import Image, ImageDraw

user_home = sys.argv[1]
profiles_dir = os.path.join(user_home, ".bunker-profiles")
icons_dir = "/usr/local/share/icons/bunker"

def hex_to_rgb(h):
    h = h.lstrip("#")
    return list(int(h[i:i+2], 16) for i in (0, 2, 4))

theme_dir = os.path.join(profiles_dir, "chrome-theme")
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

vscode_user = os.path.join(profiles_dir, "vscode/User")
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
if os.path.exists(os.path.join(user_home, "_dev_/popup_app/web/Gemfile")):
    data["rubyLsp.bundleGemfile"] = "${workspaceFolder}/web/Gemfile"

env = data.setdefault("terminal.integrated.env.linux", {})
env["PATH"] = "/usr/local/bunker-bin:" + os.path.join(user_home, ".local/share/mise/shims:") + "${env:PATH}"
env["BROWSER"] = "/usr/local/bin/bunker-browser"

with open(settings_path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=4, ensure_ascii=False)

def find_icon(names):
    for name in names:
        for base in ["/opt/google/chrome", "/usr/share/pixmaps", "/usr/share/icons"]:
            matches = [
                f for f in glob.glob(f"{base}/**/{name}*.png", recursive=True)
                if os.path.isfile(f) and "web/chrome-" not in f
            ]
            matches.sort(key=lambda x: ("256" in x, "128" in x, os.path.getsize(x)), reverse=True)
            if matches:
                return matches[0]
    return None

def build_icon(names, out_path, fallback_rgb):
    src = find_icon(names)
    if src:
        base = Image.open(src).convert("RGBA").resize((112, 112), Image.Resampling.LANCZOS)
    else:
        base = Image.new("RGBA", (112, 112), (*fallback_rgb, 255))
    canvas = Image.new("RGBA", (128, 128), (0, 0, 0, 0))
    canvas.paste(base, (8, 8), base)
    draw = ImageDraw.Draw(canvas)
    draw.ellipse((3, 3, 124, 124), outline=(220, 38, 38, 255), width=6)
    shield = [(98, 72), (120, 80), (120, 98), (110, 112), (98, 118), (86, 112), (76, 98), (76, 80)]
    draw.polygon(shield, fill=(153, 27, 27, 255), outline=(255, 255, 255, 255))
    draw.line([(90, 96), (96, 102), (108, 88)], fill=(255, 255, 255, 255), width=4)
    canvas.save(out_path, "PNG")

build_icon(["product_logo_256", "google-chrome", "chrome"], f"{icons_dir}/chrome-bunker-final.png", (234, 67, 53))
build_icon(["vscode", "visual-studio-code", "code"], f"{icons_dir}/vscode-bunker-final.png", (0, 122, 204))
PYEOF

chown -R "${REAL_USER}:${REAL_USER}" "${BUNKER_PROFILES}"

# 14. Системные ярлыки в меню приложений (и очистка старых дубликатов)
sudo find /usr/share/applications/ "${REAL_HOME}/.local/share/applications/" "${REAL_HOME}/Desktop/" -maxdepth 1 -name "*bunker*.desktop" -delete 2>/dev/null || true

sudo tee /usr/share/applications/chrome-bunker.desktop >/dev/null <<EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Isolated Google Chrome inside Bunker VPN
Exec=/usr/local/bin/in-bunker /usr/bin/google-chrome --user-data-dir=${BUNKER_PROFILES}/chrome --password-store="basic" --load-extension=${BUNKER_PROFILES}/chrome-theme --no-first-run %U
Icon=/usr/local/share/icons/bunker/chrome-bunker-final.png
Terminal=false
Type=Application
Categories=Network;WebBrowser;
StartupNotify=true
EOF

sudo tee /usr/share/applications/code-bunker.desktop >/dev/null <<EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Isolated VS Code inside Bunker VPN
Exec=/usr/local/bin/in-bunker /usr/bin/code --no-sandbox --user-data-dir=${BUNKER_PROFILES}/vscode --password-store="basic" %F
Icon=/usr/local/share/icons/bunker/vscode-bunker-final.png
Terminal=false
Type=Application
Categories=Development;IDE;
StartupNotify=true
EOF

sudo update-desktop-database /usr/share/applications/ 2>/dev/null || true
sudo gtk-update-icon-cache -f /usr/share/icons/hicolor 2>/dev/null || true

echo "🚀 Запуск бункера и контрольная проверка..."
sudo /usr/local/bin/bunker-up.sh
check-bunker
