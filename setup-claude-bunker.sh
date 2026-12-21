#!/bin/bash
set -e

if [ "$EUID" -ne 0 ]; then
  echo "Ошибка: запустите скрипт от имени root (через sudo ./setup-claude-bunker.sh)"
  exit 1
fi

REAL_USER="${SUDO_USER:-$(logname 2>/dev/null || echo "")}"
if [ -z "$REAL_USER" ] || [ "$REAL_USER" == "root" ]; then
  read -p "Введите имя вашего обычного пользователя в Zorin OS: " REAL_USER
fi

REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
if [ -z "$REAL_HOME" ] || [ ! -d "$REAL_HOME" ]; then
  echo "Ошибка: домашняя директория для пользователя $REAL_USER не найдена."
  exit 1
fi

echo "=== Настройка изолированного окружения Claude (Tailscale NetNS) ==="
echo "Пользователь: $REAL_USER ($REAL_HOME)"
echo ""

# Выбор браузера
BROWSER_CMD=""
BROWSER_ICON=""
if command -v brave-browser >/dev/null 2>&1; then
  BROWSER_CMD='brave-browser --no-sandbox --user-data-dir="'"$REAL_HOME"'/.brave-claude"'
  BROWSER_ICON="brave-browser"
elif command -v google-chrome >/dev/null 2>&1; then
  BROWSER_CMD='google-chrome --no-sandbox --user-data-dir="'"$REAL_HOME"'/.chrome-claude"'
  BROWSER_ICON="google-chrome"
elif command -v firefox >/dev/null 2>&1; then
  BROWSER_CMD='firefox --no-remote -profile "'"$REAL_HOME"'/.firefox-claude"'
  BROWSER_ICON="firefox"
else
  echo "Внимание: Brave, Chrome или Firefox не найдены в PATH. Используется brave-browser по умолчанию."
  BROWSER_CMD='brave-browser --no-sandbox --user-data-dir="'"$REAL_HOME"'/.brave-claude"'
  BROWSER_ICON="brave-browser"
fi

read -p "Введите IP-адрес или имя вашего Tailscale Exit Node (оставьте пустым, чтобы настроить позже): " EXIT_NODE

echo "[1/6] Создание скрипта управления сетевым пространством (/usr/local/bin/claude-netns.sh)..."
cat << 'EOF' > /usr/local/bin/claude-netns.sh
#!/bin/bash
set -e

NS="claude-ns"
VETH_HOST="veth-claude-h"
VETH_NS="veth-claude-n"
WAN_IF=$(ip route | grep default | awk '{print $5}' | head -n1)

cleanup() {
    pkill -f "/var/run/tailscale-claude/tailscaled.sock" || true
    ip netns del $NS 2>/dev/null || true
    ip link del $VETH_HOST 2>/dev/null || true
    if [ -n "$WAN_IF" ]; then
        iptables -t nat -D POSTROUTING -s 10.200.200.0/24 -o $WAN_IF -j MASQUERADE 2>/dev/null || true
    fi
}

if [ "$1" == "stop" ]; then
    cleanup
    exit 0
fi

cleanup

ip netns add $NS
ip link add $VETH_HOST type veth peer name $VETH_NS
ip link set $VETH_NS netns $NS

ip addr add 10.200.200.1/24 dev $VETH_HOST
ip link set $VETH_HOST up

ip netns exec $NS ip addr add 10.200.200.2/24 dev $VETH_NS
ip netns exec $NS ip link set $VETH_NS up
ip netns exec $NS ip link set lo up
ip netns exec $NS ip route add default via 10.200.200.1

sysctl -w net.ipv4.ip_forward=1 > /dev/null
if [ -n "$WAN_IF" ]; then
    iptables -t nat -A POSTROUTING -s 10.200.200.0/24 -o $WAN_IF -j MASQUERADE
fi

# Железный Kill Switch: только root (tailscaled) может идти через veth, все остальные — только через tailscale0
ip netns exec $NS iptables -A OUTPUT -o lo -j ACCEPT
ip netns exec $NS iptables -A OUTPUT -o tailscale0 -j ACCEPT
ip netns exec $NS iptables -A OUTPUT -o $VETH_NS -m owner --uid-owner root -j ACCEPT
ip netns exec $NS iptables -A OUTPUT -o $VETH_NS -j REJECT --reject-with icmp-net-unreachable

# Изолированный DNS без утечек
mkdir -p /etc/netns/$NS
echo "nameserver 1.1.1.1" > /etc/netns/$NS/resolv.conf
echo "nameserver 8.8.8.8" >> /etc/netns/$NS/resolv.conf

mkdir -p /var/lib/tailscale-claude /var/run/tailscale-claude
exec ip netns exec $NS tailscaled   --state=/var/lib/tailscale-claude/tailscaled.state   --socket=/var/run/tailscale-claude/tailscaled.sock   --tun=tailscale0
EOF
chmod +x /usr/local/bin/claude-netns.sh

echo "[2/6] Создание и запуск systemd-сервиса (claude-netns.service)..."
cat << 'EOF' > /etc/systemd/system/claude-netns.service
[Unit]
Description=Isolated Tailscale Network Namespace for Claude
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/claude-netns.sh
ExecStop=/usr/local/bin/claude-netns.sh stop
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now claude-netns.service
sleep 2

echo "[3/6] Создание лаунчеров и перехватчика ссылок..."
cat << EOF > /usr/local/bin/launch-browser-claude
#!/bin/bash
USER_NAME="$REAL_USER"
USER_UID=\$(id -u \$USER_NAME)

exec ip netns exec claude-ns sudo -u \$USER_NAME \
  DISPLAY="\${DISPLAY:-:0}" \
  WAYLAND_DISPLAY="\$WAYLAND_DISPLAY" \
  XDG_RUNTIME_DIR="/run/user/\$USER_UID" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/\$USER_UID/bus" \
  $BROWSER_CMD "\$@"
EOF
chmod +x /usr/local/bin/launch-browser-claude

cat << 'EOF' > /usr/local/bin/claude-open-url
#!/bin/bash
exec sudo /usr/local/bin/launch-browser-claude "$@"
EOF
chmod +x /usr/local/bin/claude-open-url

cat << EOF > /usr/local/bin/launch-code-claude
#!/bin/bash
USER_NAME="$REAL_USER"
USER_UID=\$(id -u \$USER_NAME)

exec ip netns exec claude-ns sudo -u \$USER_NAME \
  DISPLAY="\${DISPLAY:-:0}" \
  WAYLAND_DISPLAY="\$WAYLAND_DISPLAY" \
  XDG_RUNTIME_DIR="/run/user/\$USER_UID" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/\$USER_UID/bus" \
  BROWSER="/usr/local/bin/claude-open-url" \
  code --no-sandbox --user-data-dir="$REAL_HOME/.vscode-claude" "\$@"
EOF
chmod +x /usr/local/bin/launch-code-claude

echo "[4/6] Настройка правил sudoers (запуск ярлыков без пароля)..."
cat << EOF > /etc/sudoers.d/claude-vscode
$REAL_USER ALL=(root) NOPASSWD: /usr/local/bin/launch-code-claude
$REAL_USER ALL=(root) NOPASSWD: /usr/local/bin/launch-browser-claude
EOF
chmod 0440 /etc/sudoers.d/claude-vscode

echo "[5/6] Создание ярлыков в меню приложений Zorin OS..."
mkdir -p "$REAL_HOME/.local/share/applications"

cat << 'EOF' > "$REAL_HOME/.local/share/applications/code-claude.desktop"
[Desktop Entry]
Name=VS Code (Claude Isolated)
Comment=VS Code inside Tailscale Exit Node Bunker
Exec=sudo /usr/local/bin/launch-code-claude %F
Icon=com.visualstudio.code
Type=Application
StartupNotify=true
StartupWMClass=Code
Categories=Development;IDE;
EOF

cat << EOF > "$REAL_HOME/.local/share/applications/browser-claude.desktop"
[Desktop Entry]
Name=Browser (Claude Isolated)
Comment=Isolated Browser inside Tailscale Exit Node Bunker
Exec=sudo /usr/local/bin/launch-browser-claude %U
Icon=$BROWSER_ICON
Type=Application
StartupNotify=true
Categories=Network;WebBrowser;
EOF

chown -R "$REAL_USER:$REAL_USER" "$REAL_HOME/.local/share/applications"
sudo -u "$REAL_USER" update-desktop-database "$REAL_HOME/.local/share/applications/" 2>/dev/null || true

echo "[6/6] Подключение Tailscale Exit Node..."
if [ -n "$EXIT_NODE" ]; then
  ip netns exec claude-ns tailscale     --socket=/var/run/tailscale-claude/tailscaled.sock     up --exit-node="$EXIT_NODE" --exit-node-allow-lan-access=false
  echo ""
  echo "Проверка внешнего IP внутри бункера:"
  ip netns exec claude-ns sudo -u "$REAL_USER" curl -s --max-time 10 https://ifconfig.me || echo "Не удалось получить IP (проверьте авторизацию Tailscale)"
  echo ""
else
  echo "Exit Node не указан. Выполните эту команду вручную для привязки узла:"
  echo "  sudo ip netns exec claude-ns tailscale --socket=/var/run/tailscale-claude/tailscaled.sock up --exit-node=<IP-УЗЛА> --exit-node-allow-lan-access=false"
fi

echo ""
echo "=== Установка завершена! ==="
echo "В меню приложений Zorin OS доступны ярлыки:"
echo "  - VS Code (Claude Isolated)"
echo "  - Browser (Claude Isolated)"
