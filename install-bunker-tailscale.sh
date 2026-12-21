#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Isolated Network Namespace Bunker (Tailscale Exit Node) - v7
# Features:
# - Dedicated network namespace 'bunker' with isolated tailscaled daemon
# - Full TCP & UDP routing through Raspberry Pi 5 Exit Node
# - TCP-fallback DNS (options use-vc) in /etc/netns/bunker/resolv.conf
# - Kernel iptables DNAT bridges (10.200.1.1 -> 127.0.0.1) for Docker ports
#   (5433, 6380, 1026, 1081) without holding host sockets (0.0.0.0 conflict-free)
# - Isolated profiles & XDG secret stores in ~/.bunker-profiles (no gnome-keyring)
# - Passwordless sudo rule in /etc/sudoers.d/bunker-nopasswd
# - Universal check-bunker (works both inside VS Code Bunker terminal & on host)
# ==============================================================================

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

if [[ -z "${EXIT_NODE_IP:-}" ]]; then
  read -rp "Введите Tailscale IP вашего Exit Node (например, 100.x.y.z): " EXIT_NODE_IP
fi

if [[ -z "$EXIT_NODE_IP" ]]; then
  echo "❌ Tailscale IP Exit Node не указан."
  exit 1
fi

echo ">>> 1. Установка зависимостей и Tailscale..."
sudo apt-get update -qq
sudo apt-get install -y -qq iproute2 iptables curl ca-certificates

if ! command -v tailscale >/dev/null 2>&1; then
  curl -fsSL https://tailscale.com/install.sh | sh
fi

echo ">>> 2. Сохранение конфигурации..."
sudo mkdir -p /etc/bunker /etc/netns/bunker /var/lib/tailscale-bunker /run/tailscale-bunker
cat <<EOF | sudo tee /etc/bunker/tailscale.env >/dev/null
EXIT_NODE_IP="${EXIT_NODE_IP}"
DOCKER_BRIDGE_PORTS="5433 6380 1026 1081"
EOF
sudo chmod 600 /etc/bunker/tailscale.env

cat <<'EOF' | sudo tee /etc/netns/bunker/resolv.conf >/dev/null
nameserver 1.1.1.1
nameserver 8.8.8.8
options use-vc
EOF

echo ">>> 3. Настройка изолированных профилей и хранилищ ключей (~/.bunker-profiles)..."
BUNKER_PROFILES="${REAL_HOME}/.bunker-profiles"
sudo -u "$REAL_USER" mkdir -p \
  "${BUNKER_PROFILES}/vscode" \
  "${BUNKER_PROFILES}/chrome" \
  "${BUNKER_PROFILES}/secrets/data" \
  "${BUNKER_PROFILES}/secrets/config"
sudo -u "$REAL_USER" chmod 700 "${BUNKER_PROFILES}"

if [[ -d "${REAL_HOME}/.config/Code" ]] && [[ -z "$(ls -A "${BUNKER_PROFILES}/vscode" 2>/dev/null)" ]]; then
  echo ">>> Клонирование текущего профиля VS Code в изолированную папку бункера..."
  sudo -u "$REAL_USER" cp -a "${REAL_HOME}/.config/Code/." "${BUNKER_PROFILES}/vscode/"
  sudo -u "$REAL_USER" rm -rf \
    "${REAL_HOME}/.config/Code/User/globalStorage/anthropic."* \
    "${REAL_HOME}/.config/Code/User/globalStorage/state.vscdb"* \
    "${REAL_HOME}/.config/Code/Local Storage/"* \
    "${REAL_HOME}/.config/Code/Session Storage/"* 2>/dev/null || true
fi

echo ">>> 4. Создание /usr/local/bin/bunker-up.sh и bunker-down.sh..."
cat <<'EOF' | sudo tee /usr/local/bin/bunker-up.sh >/dev/null
#!/usr/bin/env bash
set -euo pipefail

source /etc/bunker/tailscale.env

mkdir -p /etc/netns/bunker /var/lib/tailscale-bunker /run/tailscale-bunker
cat <<DNS > /etc/netns/bunker/resolv.conf
nameserver 1.1.1.1
nameserver 8.8.8.8
options use-vc
DNS

pkill -f "tailscaled.*tailscale-bunker" 2>/dev/null || true
ip netns del bunker 2>/dev/null || true
ip link del veth-host 2>/dev/null || true

ip netns add bunker
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns bunker

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec bunker sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null
ip netns exec bunker sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null
ip netns exec bunker ip link set lo up
ip netns exec bunker ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec bunker ip link set veth-bunker up
ip netns exec bunker ip route add default via 10.200.1.1 dev veth-bunker

sysctl -w net.ipv4.ip_forward=1 >/dev/null
sysctl -w net.ipv4.conf.veth-host.route_localnet=1 >/dev/null

WAN_IF=$(ip -o route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')

iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -o "$WAN_IF" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -o "$WAN_IF" -j MASQUERADE
iptables -C FORWARD -i veth-host -o "$WAN_IF" -j ACCEPT 2>/dev/null || \
  iptables -A FORWARD -i veth-host -o "$WAN_IF" -j ACCEPT
iptables -C FORWARD -i "$WAN_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
  iptables -A FORWARD -i "$WAN_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT

for PORT in ${DOCKER_BRIDGE_PORTS:-5433 6380 1026 1081}; do
  iptables -t nat -C PREROUTING -i veth-host -d 10.200.1.1 -p tcp --dport "$PORT" -j DNAT --to-destination "127.0.0.1:${PORT}" 2>/dev/null || \
    iptables -t nat -A PREROUTING -i veth-host -d 10.200.1.1 -p tcp --dport "$PORT" -j DNAT --to-destination "127.0.0.1:${PORT}"
  iptables -C INPUT -i veth-host -d 127.0.0.1 -p tcp --dport "$PORT" -j ACCEPT 2>/dev/null || \
    iptables -A INPUT -i veth-host -d 127.0.0.1 -p tcp --dport "$PORT" -j ACCEPT
done

nohup ip netns exec bunker /usr/sbin/tailscaled \
  --state=/var/lib/tailscale-bunker/tailscaled.state \
  --socket=/run/tailscale-bunker/tailscaled.sock \
  --port=41642 \
  >/var/log/bunker-tailscaled.log 2>&1 &

for _ in {1..15}; do
  [[ -S /run/tailscale-bunker/tailscaled.sock ]] && break
  sleep 0.5
done

ip netns exec bunker /usr/bin/tailscale \
  --socket=/run/tailscale-bunker/tailscaled.sock \
  up --exit-node="${EXIT_NODE_IP}" \
  --exit-node-allow-lan-access=false \
  --accept-dns=false
EOF
sudo chmod 755 /usr/local/bin/bunker-up.sh

cat <<'EOF' | sudo tee /usr/local/bin/bunker-down.sh >/dev/null
#!/usr/bin/env bash
set -euo pipefail
source /etc/bunker/tailscale.env 2>/dev/null || true

pkill -f "tailscaled.*tailscale-bunker" 2>/dev/null || true
ip netns del bunker 2>/dev/null || true
ip link del veth-host 2>/dev/null || true

for PORT in ${DOCKER_BRIDGE_PORTS:-5433 6380 1026 1081}; do
  iptables -t nat -D PREROUTING -i veth-host -d 10.200.1.1 -p tcp --dport "$PORT" -j DNAT --to-destination "127.0.0.1:${PORT}" 2>/dev/null || true
  iptables -D INPUT -i veth-host -d 127.0.0.1 -p tcp --dport "$PORT" -j ACCEPT 2>/dev/null || true
done
EOF
sudo chmod 755 /usr/local/bin/bunker-down.sh

echo ">>> 5. Создание обёртки /usr/local/bin/in-bunker и перехватчика браузера..."
sudo mkdir -p /usr/local/bunker-bin

cat <<'EOF' | sudo tee /usr/local/bin/bunker-browser >/dev/null
#!/usr/bin/env bash
URL="${1:-}"
PROFILE_DIR="${HOME}/.bunker-profiles/chrome"
mkdir -p "$PROFILE_DIR"
exec google-chrome \
  --user-data-dir="$PROFILE_DIR" \
  --password-store="basic" \
  --no-first-run \
  --no-default-browser-check \
  ${URL:+"$URL"} >/dev/null 2>&1 &
EOF
sudo chmod 755 /usr/local/bin/bunker-browser
sudo ln -sf /usr/local/bin/bunker-browser /usr/local/bunker-bin/xdg-open

cat <<'EOF' | sudo tee /usr/local/bin/in-bunker >/dev/null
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

exec sudo ip netns exec bunker sudo -u "$TARGET_USER" env \
  HOME="$TARGET_HOME" \
  USER="$TARGET_USER" \
  PATH="/usr/local/bunker-bin:${PATH}" \
  BROWSER="/usr/local/bin/bunker-browser" \
  XDG_DATA_HOME="${BUNKER_PROFILES}/secrets/data" \
  XDG_CONFIG_HOME="${BUNKER_PROFILES}/secrets/config" \
  GNOME_KEYRING_CONTROL="" \
  SSH_AUTH_SOCK="" \
  DBUS_SESSION_BUS_ADDRESS="" \
  DISPLAY="${DISPLAY:-:0}" \
  WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" \
  XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u "$TARGET_USER")}" \
  "$@"
EOF
sudo chmod 755 /usr/local/bin/in-bunker

echo ">>> 6. Настройка NOPASSWD в /etc/sudoers.d/bunker-nopasswd..."
cat <<EOF | sudo tee /etc/sudoers.d/bunker-nopasswd >/dev/null
${REAL_USER} ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/bin/ip netns exec bunker *
EOF
sudo chmod 440 /etc/sudoers.d/bunker-nopasswd
sudo visudo -cf /etc/sudoers.d/bunker-nopasswd

echo ">>> 7. Создание ярлыков приложений и универсального check-bunker..."
cat <<EOF | sudo tee /usr/share/applications/code-bunker.desktop >/dev/null
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Isolated VS Code inside Tailscale Bunker
Exec=/usr/local/bin/in-bunker /usr/bin/code --no-sandbox --user-data-dir=${REAL_HOME}/.bunker-profiles/vscode --password-store="basic" %F
Icon=vscode
Type=Application
Categories=Development;IDE;
StartupNotify=true
EOF

cat <<EOF | sudo tee /usr/share/applications/chrome-bunker.desktop >/dev/null
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Isolated Google Chrome inside Tailscale Bunker
Exec=/usr/local/bin/in-bunker /usr/bin/google-chrome --user-data-dir=${REAL_HOME}/.bunker-profiles/chrome --password-store="basic" %U
Icon=google-chrome
Type=Application
Categories=Network;WebBrowser;
StartupNotify=true
EOF

cat <<'EOF' | sudo tee /usr/local/bin/check-bunker >/dev/null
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
  if [[ -z "${GNOME_KEYRING_CONTROL:-}" ]] && [[ "${XDG_DATA_HOME:-}" == *".bunker-profiles"* ]]; then
    echo "✅ Изоляция ключей и профилей (~/.bunker-profiles) активна"
  else
    echo "⚠️ Окружение не изолировано от системного keyring (проверьте in-bunker)"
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

echo ">>> 8. Настройка systemd-сервиса bunker.service..."
cat <<'EOF' | sudo tee /etc/systemd/system/bunker.service >/dev/null
[Unit]
Description=Isolated Network Namespace Tailscale Bunker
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
/usr/local/bin/check-bunker
