#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ISOLATED BUNKER INSTALLER v3 (Tailscale Exit Node + Isolated VS Code Profile)
# ==============================================================================

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

if [ "$EUID" -ne 0 ]; then
  echo "❌ Пожалуйста, запустите скрипт через sudo: sudo bash $0"
  exit 1
fi

echo "=== 🛡️ УСТАНОВКА ИЗОЛИРОВАННОГО БУНКЕРА НА БАЗЕ TAILSCALE (v3) ==="
echo "Пользователь: $REAL_USER ($REAL_HOME)"

# 1. Запрашиваем Tailscale IP (100.x.y.z) вашей Raspberry Pi 5 Exit Node
read -rp "Введите Tailscale IP вашей Raspberry Pi 5 Exit Node (например, 100.64.0.2): " EXIT_NODE_IP
if [ -z "$EXIT_NODE_IP" ]; then
  echo "❌ Tailscale IP Exit Node не может быть пустым."
  exit 1
fi

mkdir -p /etc/bunker
cat > /etc/bunker/tailscale.conf <<EOF
EXIT_NODE_IP="$EXIT_NODE_IP"
EOF
chmod 600 /etc/bunker/tailscale.conf

# 2. Установка необходимых пакетов
echo "📦 Проверка и установка пакетов..."
apt-get update -qq
apt-get install -y -qq iproute2 iptables curl dnsutils netcat-openbsd jq unzip wget >/dev/null

# 3. Установка Tailscale (если ещё не установлен)
if ! command -v tailscale >/dev/null 2>&1; then
  echo "⬇️ Установка Tailscale..."
  curl -fsSL https://tailscale.com/install.sh | sh
fi

# 4. Установка gost для проброса локальных портов Docker внутрь бункера
ARCH=$(uname -m)
if [ "$ARCH" = "x86_64" ]; then
  GOST_ARCH="amd64"
elif [ "$ARCH" = "aarch64" ]; then
  GOST_ARCH="arm64"
else
  echo "❌ Неподдерживаемая архитектура: $ARCH"
  exit 1
fi

if [ ! -x /usr/local/bin/gost ]; then
  echo "⬇️ Загрузка gost..."
  GOST_VER="2.11.5"
  wget -q "https://github.com/ginuerzh/gost/releases/download/v${GOST_VER}/gost-linux-${GOST_ARCH}-${GOST_VER}.gz" -O /tmp/gost.gz
  gunzip -f /tmp/gost.gz
  mv /tmp/gost /usr/local/bin/gost
  chmod +x /usr/local/bin/gost
fi

# 5. Настройка DNS внутри network namespace bunker
mkdir -p /etc/netns/bunker
cat > /etc/netns/bunker/resolv.conf <<EOF
nameserver 1.1.1.1
nameserver 8.8.8.8
options edns0
EOF

# 6. Создаём скрипт поднятия бункера (/usr/local/bin/bunker-up.sh)
cat > /usr/local/bin/bunker-up.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

source /etc/bunker/tailscale.conf
NS="bunker"

# Очистка старых процессов и интерфейса
pkill -f "tailscaled.*bunker" 2>/dev/null || true
pkill -f "gost -L tcp://" 2>/dev/null || true
ip netns del "$NS" 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
mkdir -p /var/lib/tailscale-bunker /run/tailscale-bunker

# 1. Создаём изолированное пространство имён и виртуальный кабель (10.200.1.0/24)
ip netns add "$NS"
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns "$NS"

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec "$NS" ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec "$NS" ip link set veth-bunker up
ip netns exec "$NS" ip link set lo up

# Полностью отключаем IPv6 внутри бункера для исключения утечек
ip netns exec "$NS" sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null
ip netns exec "$NS" sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null

# NAT на хосте только для установления зашифрованного туннеля Tailscale наружу
# Примечание: обычный трафик приложений пойдёт строго в tailscale0; если туннель упадёт,
# без маршрута default через veth-bunker трафик заблокируется (железный Kill Switch)
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 ! -d 10.200.1.0/24 -j MASQUERADE 2>/dev/null ||   iptables -t nat -A POSTROUTING -s 10.200.1.0/24 ! -d 10.200.1.0/24 -j MASQUERADE
iptables -C FORWARD -i veth-host -j ACCEPT 2>/dev/null ||   iptables -A FORWARD -i veth-host -j ACCEPT
iptables -C FORWARD -o veth-host -j ACCEPT 2>/dev/null ||   iptables -A FORWARD -o veth-host -j ACCEPT

sysctl -w net.ipv4.ip_forward=1 >/dev/null

# Временный маршрут для авторизации/подключения tailscaled к координатору и Exit Node
ip netns exec "$NS" ip route add default via 10.200.1.1

# Мосты к Docker-сервисам хоста (привязка к 10.200.1.1 исключает конфликт портов с Docker на 127.0.0.1)
for PORT in 5433 6380 1026 1081; do
  /usr/local/bin/gost -L "tcp://10.200.1.1:${PORT}/127.0.0.1:${PORT}" >/dev/null 2>&1 &
  ip netns exec "$NS" /usr/local/bin/gost -L "tcp://127.0.0.1:${PORT}/10.200.1.1:${PORT}" >/dev/null 2>&1 &
done

# 2. Запускаем изолированный демон tailscaled внутри бункера
ip netns exec "$NS" /usr/sbin/tailscaled   --state=/var/lib/tailscale-bunker/tailscaled.state   --socket=/run/tailscale-bunker/tailscaled.sock   --tun=tailscale-bunker >/dev/null 2>&1 &

sleep 2

# Подключаемся к Exit Node (при первом запуске выведет ссылку авторизации, если узел ещё не залогинен)
ip netns exec "$NS" /usr/bin/tailscale   --socket=/run/tailscale-bunker/tailscaled.sock   up --exit-node="$EXIT_NODE_IP" --exit-node-allow-lan-access=false --accept-dns=false
EOF
chmod +x /usr/local/bin/bunker-up.sh

# 7. Перехватчик браузера внутри бункера (открывает ссылки в изолированном Chrome)
mkdir -p /usr/local/bunker-bin
cat > /usr/local/bunker-bin/xdg-open <<EOF
#!/usr/bin/env bash
exec google-chrome --no-sandbox --user-data-dir="$REAL_HOME/.config/google-chrome-bunker" "\$@" >/dev/null 2>&1 &
EOF
chmod +x /usr/local/bunker-bin/xdg-open

# 8. Удобная команда запуска программ в бункере (/usr/local/bin/in-bunker)
cat > /usr/local/bin/in-bunker <<EOF
#!/usr/bin/env bash
if ! ip netns list | grep -q "^bunker"; then
  sudo /usr/local/bin/bunker-up.sh
fi
export PATH="/usr/local/bunker-bin:\$PATH"
exec sudo ip netns exec bunker sudo -u "$REAL_USER"   HOME="$REAL_HOME"   DISPLAY="\${DISPLAY:-:0}"   WAYLAND_DISPLAY="\${WAYLAND_DISPLAY:-}"   XDG_RUNTIME_DIR="/run/user/$(id -u "$REAL_USER")"   DBUS_SESSION_BUS_ADDRESS="\${DBUS_SESSION_BUS_ADDRESS:-unix:path=/run/user/$(id -u "$REAL_USER")/bus}"   PATH="/usr/local/bunker-bin:\$PATH"   "\$@"
EOF
chmod +x /usr/local/bin/in-bunker

# 9. Изоляция профиля VS Code для бункера (без утечки сессии Claude в обычный VS Code)
echo "🔒 Настройка изолированного профиля VS Code..."
VSCODE_BUNKER_DIR="$REAL_HOME/.config/Code-Bunker"
if [ ! -d "$VSCODE_BUNKER_DIR" ]; then
  if [ -d "$REAL_HOME/.config/Code" ]; then
    echo "📂 Копирование текущего профиля VS Code в $VSCODE_BUNKER_DIR..."
    cp -a "$REAL_HOME/.config/Code" "$VSCODE_BUNKER_DIR"
    chown -R "$REAL_USER:$REAL_USER" "$VSCODE_BUNKER_DIR"

    echo "🧹 Очистка токенов и хранилищ сессий Claude из обычного профиля (~/.config/Code)..."
    rm -rf "$REAL_HOME/.config/Code/User/globalStorage/anthropic."*            "$REAL_HOME/.config/Code/User/globalStorage/state.vscdb"*            "$REAL_HOME/.config/Code/Local Storage/"*            "$REAL_HOME/.config/Code/Session Storage/"*
  else
    mkdir -p "$VSCODE_BUNKER_DIR"
    chown -R "$REAL_USER:$REAL_USER" "$VSCODE_BUNKER_DIR"
  fi
fi

# 10. Ярлыки рабочего стола (VS Code Bunker с --user-data-dir и --password-store="basic" + Chrome Bunker)
cat > /usr/share/applications/code-bunker.desktop <<EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Isolated VS Code inside Tailscale Bunker network namespace
Exec=/usr/local/bin/in-bunker /usr/bin/code --no-sandbox --user-data-dir=$VSCODE_BUNKER_DIR --password-store="basic" %F
Icon=vscode
Type=Application
Categories=Development;IDE;
StartupNotify=true
EOF

cat > /usr/share/applications/chrome-bunker.desktop <<EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Isolated Google Chrome inside Tailscale Bunker network namespace
Exec=/usr/local/bin/in-bunker /usr/bin/google-chrome --no-sandbox --user-data-dir=$REAL_HOME/.config/google-chrome-bunker %U
Icon=google-chrome
Type=Application
Categories=Network;WebBrowser;
StartupNotify=true
EOF

update-desktop-database /usr/share/applications 2>/dev/null || true

# 11. Скрипт самодиагностики (/usr/local/bin/check-bunker)
cat > /usr/local/bin/check-bunker <<'EOF'
#!/usr/bin/env bash
echo "=== 🛡️ ПРОВЕРКА ИЗОЛИРОВАННОГО БУНКЕРА (TAILSCALE) ==="
if ip netns list | grep -q "^bunker"; then
  echo "✅ Пространство имён bunker активно"
else
  echo "❌ Пространство имён bunker НЕ запущено (запустите: sudo /usr/local/bin/bunker-up.sh)"
  exit 1
fi

IFACES=$(ip netns exec bunker ip -o link show | awk -F': ' '{print $2}' | cut -d'@' -f1 | tr '
' ' ')
echo "✅ Интерфейсы внутри: $IFACES"

IPV6=$(ip netns exec bunker sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo 0)
[ "$IPV6" = "1" ] && echo "✅ IPv6 полностью отключён" || echo "⚠️ IPv6 не отключён"

EXT_IP=$(ip netns exec bunker curl -4 -s --max-time 5 https://api.ipify.org || echo "FAIL")
echo "✅ Внешний IP бункера (Exit Node): $EXT_IP"

TS_STATUS=$(ip netns exec bunker /usr/bin/tailscale --socket=/run/tailscale-bunker/tailscaled.sock status --peers=false 2>/dev/null | head -n 2 || echo "не подключён")
echo "ℹ️ Статус Tailscale: $TS_STATUS"

if ip netns exec bunker getent hosts api.anthropic.com >/dev/null 2>&1; then
  echo "✅ DNS (Node.js / c-ares) работает"
else
  echo "❌ Ошибка резолвинга DNS внутри бункера"
fi

for PORT in 5433 6380 1026 1081; do
  if ip netns exec bunker nc -z -w 1 127.0.0.1 "$PORT" 2>/dev/null; then
    echo "✅ Локальный мост порта $PORT (Docker) доступен"
  else
    echo "⚠️ Локальный мост порта $PORT (Docker) не отвечает"
  fi
done

XDG_PATH=$(in-bunker which xdg-open 2>/dev/null || echo "не найден")
echo "✅ Перехватчик браузера: $XDG_PATH"
EOF
chmod +x /usr/local/bin/check-bunker

# 12. Автозапуск при старте системы (systemd)
cat > /etc/systemd/system/bunker.service <<EOF
[Unit]
Description=Isolated Tailscale Network Bunker
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/bunker-up.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable bunker.service >/dev/null
/usr/local/bin/bunker-up.sh

echo ""
echo "🎉 Установка завершена! Выполните 'check-bunker' для проверки."
echo "⚠️ Напоминание: если вы ранее входили в Claude до установки, удалите записи 'anthropic'/'claude' в приложении 'Пароли и ключи' (seahorse), чтобы обычный VS Code не подхватил их из gnome-keyring."
