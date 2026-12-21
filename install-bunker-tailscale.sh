#!/usr/bin/env bash
set -euo pipefail

echo "================================================================"
echo " 🛡️  УСТАНОВЩИК ИЗОЛИРОВАННОГО БУНКЕРА (TAILSCALE EXIT NODE)"
echo "================================================================"
echo ""

# 1. Запрос IP Exit Node и опционального часового пояса
read -rp "Введите Tailscale IP вашего Exit Node (например, 100.x.x.x): " EXIT_NODE_IP
if [[ -z "${EXIT_NODE_IP}" ]]; then
  echo "❌ Ошибка: Tailscale IP Exit Node не может быть пустым."
  exit 1
fi

read -rp "Часовой пояс внутри бункера (Enter — оставить системный, или например America/New_York): " BUNKER_TZ

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(eval echo "~${REAL_USER}")

echo ""
echo "▶ Проверка и установка необходимых пакетов..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl wget netcat-openbsd iproute2 iptables ufw python3

# Установка Tailscale, если ещё не установлен
if ! command -v tailscale >/dev/null 2>&1; then
  echo "▶ Установка Tailscale..."
  curl -fsSL https://tailscale.com/install.sh | sh
fi

# Установка gost для проброса локальных портов Docker
if [ ! -x /usr/local/bin/gost ]; then
  echo "▶ Установка gost v2.11.5..."
  wget -q "https://github.com/ginuerzh/gost/releases/download/v2.11.5/gost-linux-amd64-2.11.5.gz" -O /tmp/gost.gz
  gunzip -f /tmp/gost.gz
  sudo mv /tmp/gost /usr/local/bin/gost
  sudo chmod +x /usr/local/bin/gost
fi

echo "▶ Создание конфигурации /etc/bunker-tailscale.conf..."
sudo tee /etc/bunker-tailscale.conf >/dev/null <<EOF
EXIT_NODE_IP="${EXIT_NODE_IP}"
BUNKER_TZ="${BUNKER_TZ}"
BUNKER_USER="${REAL_USER}"
EOF
sudo chmod 600 /etc/bunker-tailscale.conf

echo "▶ Настройка DNS (MagicDNS 100.100.100.100) для пространства bunker..."
sudo mkdir -p /etc/netns/bunker
sudo tee /etc/netns/bunker/resolv.conf >/dev/null <<'EOF'
nameserver 100.100.100.100
EOF

echo "▶ Создание скрипта запуска сети бункера (/usr/local/bin/bunker-up.sh)..."
sudo tee /usr/local/bin/bunker-up.sh >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

source /etc/bunker-tailscale.conf
NS="bunker"
VETH_HOST="veth-host"
VETH_NS="veth-bunker"
HOST_IP="10.200.1.1"
NS_IP="10.200.1.2"

# Очистка старого пространства и процессов
pkill -f "tailscaled.*tailscale-bunker" 2>/dev/null || true
pkill -f "gost -L tcp://10.200.1.1" 2>/dev/null || true
ip netns del "$NS" 2>/dev/null || true
ip link del "$VETH_HOST" 2>/dev/null || true

# Создание нового сетевого пространства и виртуального кабеля
ip netns add "$NS"
ip netns exec "$NS" ip link set lo up
ip netns exec "$NS" sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
ip netns exec "$NS" sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1

ip link add "$VETH_HOST" type veth peer name "$VETH_NS"
ip link set "$VETH_NS" netns "$NS"

ip addr add "${HOST_IP}/24" dev "$VETH_HOST"
ip link set "$VETH_HOST" up

ip netns exec "$NS" ip addr add "${NS_IP}/24" dev "$VETH_NS"
ip netns exec "$NS" ip link set "$VETH_NS" up
ip netns exec "$NS" ip route add default via "$HOST_IP"

# Включаем NAT на хосте только для выхода самого tailscaled к координаторам/Exit Node
sysctl -w net.ipv4.ip_forward=1 >/dev/null
WAN_IF=$(ip -o route get 8.8.8.8 | awk '{print $5; exit}')
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -o "$WAN_IF" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -o "$WAN_IF" -j MASQUERADE

# Разрешаем транзит и порты Docker в UFW
ufw allow in on "$VETH_HOST" >/dev/null 2>&1 || true
ufw route allow in on "$VETH_HOST" out on "$WAN_IF" >/dev/null 2>&1 || true
ufw route allow in on "$WAN_IF" out on "$VETH_HOST" >/dev/null 2>&1 || true

# Проброс локальных портов Docker (PostgreSQL 5433, Redis 6380, Mailcatcher 1026/1081)
for PORT in 5433 6380 1026 1081; do
  /usr/local/bin/gost -L "tcp://${HOST_IP}:${PORT}/127.0.0.1:${PORT}" >/dev/null 2>&1 &
  ip netns exec "$NS" /usr/local/bin/gost -L "tcp://127.0.0.1:${PORT}/${HOST_IP}:${PORT}" >/dev/null 2>&1 &
done

# Запуск изолированного демона tailscaled внутри бункера
mkdir -p /var/lib/tailscale-bunker /var/run/tailscale-bunker
ip netns exec "$NS" /usr/sbin/tailscaled \
  --state=/var/lib/tailscale-bunker/tailscaled.state \
  --socket=/var/run/tailscale-bunker/tailscaled.sock \
  --port=41642 >/var/log/tailscale-bunker.log 2>&1 &

for _ in $(seq 1 20); do
  [ -S /var/run/tailscale-bunker/tailscaled.sock ] && break
  sleep 0.3
done

# Подключение к Exit Node (весь трафик строго через него, без доступа к LAN хоста)
ip netns exec "$NS" /usr/bin/tailscale \
  --socket=/var/run/tailscale-bunker/tailscaled.sock \
  up --exit-node="$EXIT_NODE_IP" --exit-node-allow-lan-access=false --accept-dns=true
EOF
sudo chmod +x /usr/local/bin/bunker-up.sh

echo "▶ Создание универсальной обёртки /usr/local/bin/bunker-run..."
sudo tee /usr/local/bin/bunker-run >/dev/null <<'EOF'
#!/usr/bin/env bash
if [ $# -eq 0 ]; then
  echo "Использование: bunker-run <команда и аргументы>"
  exit 1
fi

source /etc/bunker-tailscale.conf 2>/dev/null || true
ip netns list | grep -q "^bunker" || sudo /usr/local/bin/bunker-up.sh

TZ_ENV=()
if [ -n "${BUNKER_TZ:-}" ]; then
  TZ_ENV=("TZ=${BUNKER_TZ}")
fi

exec sudo ip netns exec bunker sudo -u "$USER" \
  "${TZ_ENV[@]}" \
  DISPLAY="${DISPLAY:-:0}" \
  XAUTHORITY="${XAUTHORITY:-$HOME/.Xauthority}" \
  WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" \
  XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" \
  PATH="/usr/local/bunker-bin:$HOME/.local/share/mise/shims:$PATH" \
  BROWSER="/usr/local/bin/bunker-browser" \
  "$@"
EOF
sudo chmod +x /usr/local/bin/bunker-run

echo "▶ Создание перехватчиков ссылок для бункерного браузера..."
sudo mkdir -p /usr/local/bunker-bin
sudo tee /usr/local/bunker-bin/xdg-open >/dev/null <<EOF
#!/usr/bin/env bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="${REAL_HOME}/.chrome-bunker" --load-extension="${REAL_HOME}/.chrome-bunker-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bunker-bin/xdg-open
sudo cp /usr/local/bunker-bin/xdg-open /usr/local/bin/bunker-browser

echo "▶ Создание бордовой темы Chrome (#7F1D1D) и настройки VS Code (Bunker)..."
sudo -u "${REAL_USER}" python3 - <<'PY'
import json, os, shutil

def hex_to_rgb(h):
    h = h.lstrip("#")
    return [int(h[i:i+2], 16) for i in (0, 2, 4)]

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
    data["rubyLsp.rubyVersionManager"] = {
        "identifier": "mise",
        "miseExecutablePath": mise_bin
    }

env = data.setdefault("terminal.integrated.env.linux", {})
env["PATH"] = "/usr/local/bunker-bin:" + os.path.expanduser("~/.local/share/mise/shims:") + "${env:PATH}"
env["BROWSER"] = "/usr/local/bin/bunker-browser"

with open(settings_path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=4, ensure_ascii=False)
PY

echo "▶ Создание графических ярлыков Chrome (Bunker) и VS Code (Bunker)..."
sudo -u "${REAL_USER}" mkdir -p "${REAL_HOME}/.local/share/applications"

TZ_PREFIX=""
if [[ -n "${BUNKER_TZ}" ]]; then
  TZ_PREFIX="TZ=${BUNKER_TZ} "
fi

sudo -u "${REAL_USER}" tee "${REAL_HOME}/.local/share/applications/chrome-bunker.desktop" >/dev/null <<EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Изолированный Chrome через Tailscale Exit Node
Exec=bash -c "ip netns list | grep -q '^bunker' || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${REAL_USER} ${TZ_PREFIX}DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY google-chrome --user-data-dir=${REAL_HOME}/.chrome-bunker --load-extension=${REAL_HOME}/.chrome-bunker-theme --no-first-run"
Icon=google-chrome
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

sudo -u "${REAL_USER}" tee "${REAL_HOME}/.local/share/applications/vscode-bunker.desktop" >/dev/null <<EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Изолированный VS Code через Tailscale Exit Node
Exec=bash -c "ip netns list | grep -q '^bunker' || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${REAL_USER} ${TZ_PREFIX}DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY PATH=/usr/local/bunker-bin:${REAL_HOME}/.local/share/mise/shims:\$PATH BROWSER=/usr/local/bin/bunker-browser code --user-data-dir=${REAL_HOME}/.vscode-bunker --no-sandbox"
Icon=vscode
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

sudo -u "${REAL_USER}" update-desktop-database "${REAL_HOME}/.local/share/applications" 2>/dev/null || true

echo "▶ Установка диагностической утилиты /usr/local/bin/check-bunker..."
sudo tee /usr/local/bin/check-bunker >/dev/null <<'EOF'
#!/usr/bin/env bash
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

echo -e "${YELLOW}=== 🛡️ ПРОВЕРКА ИЗОЛИРОВАННОГО БУНКЕРА (TAILSCALE) ===${NC}"

if ! ip netns list | grep -q "^bunker"; then
  echo -e "${RED}❌ Пространство имён bunker НЕ запущено${NC}"
  exit 1
fi
echo -e "${GREEN}✅ Пространство имён bunker активно${NC}"

# Проверка статуса Tailscale Exit Node внутри бункера
TS_STATUS=$(sudo tailscale --socket=/var/run/tailscale-bunker/tailscaled.sock status 2>/dev/null | grep -E "exit node|direct|relay" | head -n 1 || true)
if [ -n "$TS_STATUS" ]; then
  echo -e "${GREEN}✅ Статус Tailscale:${NC} $TS_STATUS"
else
  echo -e "${RED}❌ Tailscale внутри бункера не подключён к Exit Node${NC}"
fi

bunker-run bash -c '
GREEN="\033[0;32m"
RED="\033[0;31m"
NC="\033[0m"

IFACES=$(ip -o link show | awk -F": " "{print \$2}" | cut -d"@" -f1 | tr "\n" " ")
echo -e "${GREEN}✅ Интерфейсы внутри:${NC} $IFACES"

if ip -6 addr show | grep -q "inet6"; then
  echo -e "${RED}❌ Обнаружен IPv6 внутри бункера!${NC}"
else
  echo -e "${GREEN}✅ IPv6 полностью отключён${NC}"
fi

EXT_IP=$(curl -s -m 5 https://icanhazip.com | tr -d "\r\n")
if [ -n "$EXT_IP" ]; then
  echo -e "${GREEN}✅ Внешний IP бункера:${NC} $EXT_IP"
else
  echo -e "${RED}❌ Нет выхода в интернет через Exit Node${NC}"
fi

if node -e "require(\"dns\").lookup(\"shopify.com\", e => process.exit(e ? 1 : 0))" 2>/dev/null; then
  echo -e "${GREEN}✅ DNS (Node.js / MagicDNS) работает${NC}"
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

echo ""
echo "▶ Первый запуск бункера (если потребуется авторизация Tailscale, откройте ссылку из терминала)..."
sudo /usr/local/bin/bunker-up.sh

echo ""
echo "▶ Запуск автоматической проверки check-bunker..."
/usr/local/bin/check-bunker

echo ""
echo "================================================================"
echo " 🎉 УСТАНОВКА ЗАВЕРШЕНА! Используйте 'check-bunker' для проверки."
echo "================================================================"
