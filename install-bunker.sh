#!/usr/bin/env bash
set -euo pipefail

# ==========================================
# НАСТРОЙКИ SOCKS5 ПРОКСИ (ЗАПОЛНИТЕ ПЕРЕД ЗАПУСКОМ)
# ==========================================
SOCKS_HOST="188.126.25.157"
SOCKS_PORT="1080"
SOCKS_USER="YOUR_USER"
SOCKS_PASS="YOUR_PASS"
# ==========================================

if [[ "$SOCKS_USER" == "YOUR_USER" || "$SOCKS_PASS" == "YOUR_PASS" ]]; then
  echo "❌ Ошибка: укажите реальные SOCKS_USER и SOCKS_PASS в начале скрипта!"
  exit 1
fi

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
BUNKER_PROFILES="${REAL_HOME}/.bunker-profiles"

echo "=== 🛡️ УСТАНОВКА ИЗОЛИРОВАННОГО БУНКЕРА v35 (SOCKS5 + tun2socks) ==="

# 1. Установка необходимых пакетов
sudo apt-get update -qq
sudo apt-get install -y -qq iproute2 iptables curl dnsutils python3-pil unzip wget

# 2. Установка tun2socks (если отсутствует)
if ! command -v tun2socks >/dev/null 2>&1; then
  echo "📦 Установка tun2socks..."
  ARCH=$(uname -m)
  case "$ARCH" in
    x86_64) T2S_ARCH="amd64" ;;
    aarch64|arm64) T2S_ARCH="arm64" ;;
    *) echo "❌ Неподдерживаемая архитектура: $ARCH"; exit 1 ;;
  esac
  TMP_DIR=$(mktemp -d)
  wget -qO "$TMP_DIR/t2s.zip" "https://github.com/xjasonlyu/tun2socks/releases/latest/download/tun2socks-linux-${T2S_ARCH}.zip"
  unzip -qo "$TMP_DIR/t2s.zip" -d "$TMP_DIR"
  sudo mv "$TMP_DIR"/tun2socks-linux-* /usr/local/bin/tun2socks
  sudo chmod 755 /usr/local/bin/tun2socks
  rm -rf "$TMP_DIR"
fi

# 3. Сохранение конфигурации прокси
sudo mkdir -p /etc/bunker
sudo tee /etc/bunker/socks.conf >/dev/null <<EOF
SOCKS_HOST="${SOCKS_HOST}"
SOCKS_PORT="${SOCKS_PORT}"
SOCKS_USER="${SOCKS_USER}"
SOCKS_PASS="${SOCKS_PASS}"
EOF
sudo chmod 600 /etc/bunker/socks.conf

# 4. Создание структуры профилей и отвязка Claude от основного окружения
mkdir -p \
  "${BUNKER_PROFILES}/vscode/User" \
  "${BUNKER_PROFILES}/chrome" \
  "${BUNKER_PROFILES}/chrome-theme" \
  "${BUNKER_PROFILES}/claude" \
  "${BUNKER_PROFILES}/secrets/data" \
  "${BUNKER_PROFILES}/secrets/config"
chmod 700 "${BUNKER_PROFILES}"

# Перенос профиля VS Code (если ещё не перенесён)
if [ -d "${REAL_HOME}/.vscode-bunker" ] && [ -z "$(ls -A "${BUNKER_PROFILES}/vscode" 2>/dev/null)" ]; then
  cp -a "${REAL_HOME}/.vscode-bunker/." "${BUNKER_PROFILES}/vscode/"
elif [ -d "${REAL_HOME}/.config/Code" ] && [ -z "$(ls -A "${BUNKER_PROFILES}/vscode" 2>/dev/null)" ]; then
  cp -a "${REAL_HOME}/.config/Code/." "${BUNKER_PROFILES}/vscode/"
fi

# Очистка следов Claude в основном профиле VS Code (без запуска обычного VS Code)
rm -rf \
  "${REAL_HOME}/.config/Code/User/globalStorage/anthropic."* \
  "${REAL_HOME}/.config/Code/User/globalStorage/state.vscdb"* \
  "${REAL_HOME}/.config/Code/Local Storage/"* \
  "${REAL_HOME}/.config/Code/Session Storage/"* 2>/dev/null || true

# Перенос конфигов и сессии Claude (~/.claude и ~/.claude.json) в бункер
if [ -d "${REAL_HOME}/.claude" ] && [ ! -L "${REAL_HOME}/.claude" ]; then
  cp -a "${REAL_HOME}/.claude/." "${BUNKER_PROFILES}/claude/"
  rm -rf "${REAL_HOME}/.claude"
fi
if [ -f "${REAL_HOME}/.claude.json" ] && [ ! -L "${REAL_HOME}/.claude.json" ]; then
  cp -a "${REAL_HOME}/.claude.json" "${BUNKER_PROFILES}/claude/.claude.json"
  rm -f "${REAL_HOME}/.claude.json"
fi

# Симлинк gem для сохранения совместимости с mise / RubyGems при переопределении XDG_DATA_HOME
mkdir -p "${REAL_HOME}/.local/share/gem"
rm -rf "${BUNKER_PROFILES}/secrets/data/gem"
ln -s "${REAL_HOME}/.local/share/gem" "${BUNKER_PROFILES}/secrets/data/gem"

chown -R "${REAL_USER}:${REAL_USER}" "${BUNKER_PROFILES}"

# 5. Скрипт подъёма сетевого пространства bunker (/usr/local/bin/bunker-up.sh)
sudo tee /usr/local/bin/bunker-up.sh >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

source /etc/bunker/socks.conf

# Очистка предыдущего состояния
ip netns del bunker 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
pkill -f "tun2socks.*tun0" 2>/dev/null || true

# Настройка TCP-DNS для netns bunker (важно для SOCKS5 без UDP)
mkdir -p /etc/netns/bunker
cat > /etc/netns/bunker/resolv.conf <<DNS
nameserver 1.1.1.1
nameserver 8.8.8.8
options use-vc
DNS

# Создание netns и пары veth
ip netns add bunker
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns bunker

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec bunker ip addr add 127.0.0.1/8 dev lo
ip netns exec bunker ip link set lo up
ip netns exec bunker ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec bunker ip link set veth-bunker up

# Отключение IPv6 внутри бункера
ip netns exec bunker sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null
ip netns exec bunker sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null

# Маршрутизация и NAT на хосте
sysctl -w net.ipv4.ip_forward=1 >/dev/null
sysctl -w net.ipv4.conf.all.route_localnet=1 >/dev/null

WAN_IF=$(ip -o route get 8.8.8.8 | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n1)
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -o "$WAN_IF" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -o "$WAN_IF" -j MASQUERADE
iptables -C FORWARD -i veth-host -o "$WAN_IF" -j ACCEPT 2>/dev/null || \
  iptables -A FORWARD -i veth-host -o "$WAN_IF" -j ACCEPT
iptables -C FORWARD -i "$WAN_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
  iptables -A FORWARD -i "$WAN_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT

# Проброс локальных портов Docker (10.200.1.1 -> 127.0.0.1) через ядро без занятия сокетов
for PORT in 5433 6380 1026 1081; do
  iptables -t nat -C PREROUTING -i veth-host -d 10.200.1.1 -p tcp --dport "$PORT" -j DNAT --to-destination "127.0.0.1:${PORT}" 2>/dev/null || \
    iptables -t nat -A PREROUTING -i veth-host -d 10.200.1.1 -p tcp --dport "$PORT" -j DNAT --to-destination "127.0.0.1:${PORT}"
done

# Прямой маршрут до SOCKS5 сервера через шлюз хоста
ip netns exec bunker ip route add "${SOCKS_HOST}/32" via 10.200.1.1 dev veth-bunker

# Подъём tun0 внутри бункера через tun2socks
ip netns exec bunker ip tuntap add mode tun dev tun0
ip netns exec bunker ip addr add 198.18.0.1/15 dev tun0
ip netns exec bunker ip link set dev tun0 up

PROXY_URL="socks5://${SOCKS_USER}:${SOCKS_PASS}@${SOCKS_HOST}:${SOCKS_PORT}"
nohup ip netns exec bunker tun2socks -device tun0 -proxy "$PROXY_URL" >/var/log/bunker-tun2socks.log 2>&1 &
sleep 1

ip netns exec bunker ip route replace default dev tun0
EOF
sudo chmod 700 /usr/local/bin/bunker-up.sh

# 6. Скрипт остановки бункера (/usr/local/bin/bunker-down.sh)
sudo tee /usr/local/bin/bunker-down.sh >/dev/null <<'EOF'
#!/usr/bin/env bash
pkill -f "tun2socks.*tun0" 2>/dev/null || true
ip netns del bunker 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
EOF
sudo chmod 755 /usr/local/bin/bunker-down.sh

# 7. Права sudo без пароля (NOPASSWD)
echo "${REAL_USER} ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/bin/ip netns exec bunker *" | sudo tee /etc/sudoers.d/bunker-nopasswd >/dev/null
sudo chmod 440 /etc/sudoers.d/bunker-nopasswd
sudo visudo -cf /etc/sudoers.d/bunker-nopasswd

# 8. Перехватчик браузера внутри бункера (/usr/local/bin/bunker-browser и xdg-open)
sudo mkdir -p /usr/local/bunker-bin
sudo tee /usr/local/bin/bunker-browser >/dev/null <<EOF
#!/usr/bin/env bash
exec /usr/bin/google-chrome \
  --user-data-dir="${BUNKER_PROFILES}/chrome" \
  --password-store="basic" \
  --load-extension="${BUNKER_PROFILES}/chrome-theme" \
  --no-first-run "\$@"
EOF
sudo chmod 755 /usr/local/bin/bunker-browser

sudo tee /usr/local/bunker-bin/xdg-open >/dev/null <<'EOF'
#!/usr/bin/env bash
exec /usr/local/bin/bunker-browser "$@"
EOF
sudo chmod 755 /usr/local/bunker-bin/xdg-open

# 9. Изолированный запуск программ (/usr/local/bin/in-bunker)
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
  "${BUNKER_PROFILES}/claude" \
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
    CLAUDE_CONFIG_DIR="${BUNKER_PROFILES}/claude" \
    MISE_DATA_DIR="${TARGET_HOME}/.local/share/mise" \
    MISE_CONFIG_DIR="${TARGET_HOME}/.config/mise" \
    MISE_CACHE_DIR="${TARGET_HOME}/.cache/mise" \
    GNOME_KEYRING_CONTROL="" \
    SSH_AUTH_SOCK="" \
    DBUS_SESSION_BUS_ADDRESS="" \
    DISPLAY="${DISPLAY:-:0}" \
    WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" \
    XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u "$TARGET_USER")}" \
    "$@"
EOF
sudo chmod 755 /usr/local/bin/in-bunker

# 10. Универсальный скрипт проверки (/usr/local/bin/check-bunker)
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

EXT_IP=$($RUN_IN_NS curl -s -m 6 https://api.ipify.org || true)
if [[ -n "$EXT_IP" ]]; then
  echo "✅ Внешний IP бункера: ${EXT_IP}"
else
  echo "❌ Не удалось получить внешний IP через curl"
fi

if [[ "$CURRENT_NS" == "bunker" ]]; then
  if [[ -z "${GNOME_KEYRING_CONTROL:-}" ]] && [[ "${XDG_DATA_HOME:-}" == *".bunker-profiles"* ]] && [[ "${CLAUDE_CONFIG_DIR:-}" == *".bunker-profiles/claude"* ]]; then
    echo "✅ Изоляция ключей, профилей и Claude (~/.bunker-profiles) активна"
  else
    echo "⚠️ Окружение не полностью изолировано (проверьте in-bunker)"
  fi
fi

for PORT in 5433 6380 1026 1081; do
  if $RUN_IN_NS bash -c "echo >/dev/tcp/10.200.1.1/${PORT}" 2>/dev/null; then
    echo "✅ Локальный мост порта ${PORT} (Docker) доступен и слушает"
  else
    echo "ℹ️ Локальный мост порта ${PORT} (Docker) готов (контейнер на хосте не запущен)"
  fi
done
EOF
sudo chmod 755 /usr/local/bin/check-bunker

# 11. Визуальное оформление (иконки со щитом + бордовые темы) и ярлыки
sudo mkdir -p /usr/local/share/icons/bunker
sudo python3 - "${REAL_HOME}" <<'PY'
import sys, os, glob, json
from PIL import Image, ImageDraw

user_home = sys.argv[1]
profiles_dir = os.path.join(user_home, ".bunker-profiles")
icons_dir = "/usr/local/share/icons/bunker"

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

build_icon(["product_logo_256", "google-chrome", "chrome"], f"{icons_dir}/chrome-bunker.png", (234, 67, 53))
build_icon(["vscode", "visual-studio-code", "code"], f"{icons_dir}/vscode-bunker.png", (0, 122, 204))

theme_dir = os.path.join(profiles_dir, "chrome-theme")
manifest = {
    "manifest_version": 3,
    "version": "1.0",
    "name": "Bunker Red Theme",
    "theme": {
        "colors": {
            "frame": [127, 29, 29],
            "frame_inactive": [69, 10, 10],
            "toolbar": [153, 27, 27],
            "tab_text": [255, 255, 255],
            "tab_background_text": [252, 165, 165],
            "bookmark_text": [255, 255, 255],
            "ntp_background": [24, 24, 27],
            "ntp_text": [255, 255, 255]
        }
    }
}
with open(os.path.join(theme_dir, "manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)

vscode_settings = os.path.join(profiles_dir, "vscode/User/settings.json")
data = {}
if os.path.exists(vscode_settings):
    try:
        with open(vscode_settings, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        data = {}

colors = data.setdefault("workbench.colorCustomizations", {})
colors.update({
    "titleBar.activeBackground": "#7F1D1D",
    "titleBar.activeForeground": "#FFFFFF",
    "titleBar.inactiveBackground": "#450A0A",
    "titleBar.inactiveForeground": "#FCA5A5",
    "statusBar.background": "#7F1D1D",
    "statusBar.foreground": "#FFFFFF",
    "activityBar.background": "#450A0A",
    "activityBar.foreground": "#FFFFFF"
})
with open(vscode_settings, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=4, ensure_ascii=False)
PY

chown -R "${REAL_USER}:${REAL_USER}" "${BUNKER_PROFILES}"

# Удаляем старые дубликаты ярлыков
sudo find /usr/share/applications/ "${REAL_HOME}/.local/share/applications/" "${REAL_HOME}/Desktop/" -maxdepth 1 -name "*bunker*.desktop" ! -name "code-bunker.desktop" ! -name "chrome-bunker.desktop" -delete 2>/dev/null || true

sudo tee /usr/share/applications/code-bunker.desktop >/dev/null <<EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Isolated VS Code inside Bunker VPN
Exec=/usr/local/bin/in-bunker /usr/bin/code --no-sandbox --user-data-dir=${BUNKER_PROFILES}/vscode --password-store="basic" %F
Icon=/usr/local/share/icons/bunker/vscode-bunker.png
Terminal=false
Type=Application
Categories=Development;IDE;
StartupNotify=true
EOF

sudo tee /usr/share/applications/chrome-bunker.desktop >/dev/null <<EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Isolated Google Chrome inside Bunker VPN
Exec=/usr/local/bin/in-bunker /usr/bin/google-chrome --user-data-dir=${BUNKER_PROFILES}/chrome --password-store="basic" --load-extension=${BUNKER_PROFILES}/chrome-theme --no-first-run %U
Icon=/usr/local/share/icons/bunker/chrome-bunker.png
Terminal=false
Type=Application
Categories=Network;WebBrowser;
StartupNotify=true
EOF

sudo update-desktop-database /usr/share/applications/
sudo gtk-update-icon-cache -f /usr/share/icons/hicolor 2>/dev/null || true

# 12. Systemd сервис автозапуска бункера
sudo tee /etc/systemd/system/bunker.service >/dev/null <<'EOF'
[Unit]
Description=Isolated Bunker Network Namespace (SOCKS5)
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/bunker-up.sh
ExecStop=/usr/local/bin/bunker-down.sh

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now bunker.service

echo ""
echo "✅ Установка install-bunker-v35.sh успешно завершена!"
check-bunker
