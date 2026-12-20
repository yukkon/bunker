#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ISOLATED BUNKER INSTALLER v29 (SOCKS5 + Isolated VS Code Profile & Keyring)
# ==============================================================================

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

if [ "$EUID" -ne 0 ]; then
  echo "❌ Пожалуйста, запустите скрипт через sudo: sudo bash $0"
  exit 1
fi

echo "=== 🛡️ УСТАНОВКА ИЗОЛИРОВАННОГО БУНКЕРА (v29) ==="
echo "Пользователь: $REAL_USER ($REAL_HOME)"

# 1. Запрашиваем параметры SOCKS5 прокси
read -rp "Введите IP-адрес SOCKS5 прокси: " PROXY_IP
read -rp "Введите порт SOCKS5 прокси: " PROXY_PORT
read -rp "Введите логин SOCKS5 (оставьте пустым, если без авторизации): " PROXY_USER
read -rsp "Введите пароль SOCKS5 (оставьте пустым, если без авторизации): " PROXY_PASS
echo ""

# Сохраняем конфигурацию
mkdir -p /etc/bunker
cat > /etc/bunker/proxy.conf <<EOF
PROXY_IP="$PROXY_IP"
PROXY_PORT="$PROXY_PORT"
PROXY_USER="$PROXY_USER"
PROXY_PASS="$PROXY_PASS"
EOF
chmod 600 /etc/bunker/proxy.conf

# 2. Установка необходимых пакетов
echo "📦 Проверка и установка пакетов..."
apt-get update -qq
apt-get install -y -qq iproute2 iptables curl dnsutils netcat-openbsd jq unzip wget >/dev/null

# 3. Установка tun2socks и gost (если ещё не установлены)
ARCH=$(uname -m)
if [ "$ARCH" = "x86_64" ]; then
  T2S_ARCH="amd64"
  GOST_ARCH="amd64"
elif [ "$ARCH" = "aarch64" ]; then
  T2S_ARCH="arm64"
  GOST_ARCH="arm64"
else
  echo "❌ Неподдерживаемая архитектура: $ARCH"
  exit 1
fi

if [ ! -x /usr/local/bin/tun2socks ]; then
  echo "⬇️ Загрузка tun2socks..."
  T2S_VER="v2.5.2"
  wget -q "https://github.com/xjasonlyu/tun2socks/releases/download/${T2S_VER}/tun2socks-linux-${T2S_ARCH}.zip" -O /tmp/tun2socks.zip
  unzip -qo /tmp/tun2socks.zip -d /tmp/t2s
  mv /tmp/t2s/tun2socks-linux-${T2S_ARCH} /usr/local/bin/tun2socks
  chmod +x /usr/local/bin/tun2socks
  rm -rf /tmp/tun2socks.zip /tmp/t2s
fi

if [ ! -x /usr/local/bin/gost ]; then
  echo "⬇️ Загрузка gost..."
  GOST_VER="2.11.5"
  wget -q "https://github.com/ginuerzh/gost/releases/download/v${GOST_VER}/gost-linux-${GOST_ARCH}-${GOST_VER}.gz" -O /tmp/gost.gz
  gunzip -f /tmp/gost.gz
  mv /tmp/gost /usr/local/bin/gost
  chmod +x /usr/local/bin/gost
fi

# 4. Настройка DNS внутри network namespace bunker
mkdir -p /etc/netns/bunker
cat > /etc/netns/bunker/resolv.conf <<EOF
nameserver 1.1.1.1
nameserver 8.8.8.8
options edns0
EOF

# 5. Создаём скрипт поднятия бункера (/usr/local/bin/bunker-up.sh)
cat > /usr/local/bin/bunker-up.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

source /etc/bunker/proxy.conf
NS="bunker"

# Очистка старых процессов и интерфейса
pkill -f "tun2socks.*tun0" 2>/dev/null || true
pkill -f "gost -L tcp://" 2>/dev/null || true
ip netns del "$NS" 2>/dev/null || true
ip link del veth-host 2>/dev/null || true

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

# Маршрут до самого SOCKS5 прокси через шлюз хоста (с NAT)
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -d "$PROXY_IP" -j MASQUERADE 2>/dev/null ||   iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -d "$PROXY_IP" -j MASQUERADE
iptables -C FORWARD -i veth-host -d "$PROXY_IP" -j ACCEPT 2>/dev/null ||   iptables -A FORWARD -i veth-host -d "$PROXY_IP" -j ACCEPT
iptables -C FORWARD -o veth-host -s "$PROXY_IP" -j ACCEPT 2>/dev/null ||   iptables -A FORWARD -o veth-host -s "$PROXY_IP" -j ACCEPT

sysctl -w net.ipv4.ip_forward=1 >/dev/null
ip netns exec "$NS" ip route add "$PROXY_IP"/32 via 10.200.1.1

# 2. Создаём TUN-интерфейс внутри бункера
ip netns exec "$NS" ip tuntap add mode tun dev tun0
ip netns exec "$NS" ip addr add 198.18.0.1/15 dev tun0
ip netns exec "$NS" ip link set dev tun0 up

# Мосты к Docker-сервисам хоста (привязка к 10.200.1.1 исключает конфликт портов с Docker на 127.0.0.1)
for PORT in 5433 6380 1026 1081; do
  /usr/local/bin/gost -L "tcp://10.200.1.1:${PORT}/127.0.0.1:${PORT}" >/dev/null 2>&1 &
  ip netns exec "$NS" /usr/local/bin/gost -L "tcp://127.0.0.1:${PORT}/10.200.1.1:${PORT}" >/dev/null 2>&1 &
done

# 3. Запускаем tun2socks
if [ -n "$PROXY_USER" ]; then
  PROXY_URL="socks5://${PROXY_USER}:${PROXY_PASS}@${PROXY_IP}:${PROXY_PORT}"
else
  PROXY_URL="socks5://${PROXY_IP}:${PROXY_PORT}"
fi

ip netns exec "$NS" /usr/local/bin/tun2socks -device tun0 -proxy "$PROXY_URL" -loglevel silent >/dev/null 2>&1 &
sleep 1

# Весь остальной трафик направляем строго в tun0 (Kill Switch)
ip netns exec "$NS" ip route add default dev tun0
EOF
chmod +x /usr/local/bin/bunker-up.sh

# 6. Перехватчик браузера внутри бункера (открывает ссылки в изолированном Chrome)
mkdir -p /usr/local/bunker-bin
cat > /usr/local/bunker-bin/xdg-open <<EOF
#!/usr/bin/env bash
exec google-chrome --no-sandbox --user-data-dir="$REAL_HOME/.config/google-chrome-bunker" "\$@" >/dev/null 2>&1 &
EOF
chmod +x /usr/local/bunker-bin/xdg-open

# 7. Удобная команда запуска программ в бункере (/usr/local/bin/in-bunker)
cat > /usr/local/bin/in-bunker <<EOF
#!/usr/bin/env bash
if ! ip netns list | grep -q "^bunker"; then
  sudo /usr/local/bin/bunker-up.sh
fi
export PATH="/usr/local/bunker-bin:\$PATH"
exec sudo ip netns exec bunker sudo -u "$REAL_USER"   HOME="$REAL_HOME"   DISPLAY="\${DISPLAY:-:0}"   WAYLAND_DISPLAY="\${WAYLAND_DISPLAY:-}"   XDG_RUNTIME_DIR="/run/user/$(id -u "$REAL_USER")"   DBUS_SESSION_BUS_ADDRESS="\${DBUS_SESSION_BUS_ADDRESS:-unix:path=/run/user/$(id -u "$REAL_USER")/bus}"   PATH="/usr/local/bunker-bin:\$PATH"   "\$@"
EOF
chmod +x /usr/local/bin/in-bunker

# 8. Изоляция профиля VS Code для бункера (без утечки сессии Claude в обычный VS Code)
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

# 9. Ярлыки рабочего стола (VS Code Bunker с --user-data-dir и --password-store="basic" + Chrome Bunker)
cat > /usr/share/applications/code-bunker.desktop <<EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Isolated VS Code inside Bunker network namespace
Exec=/usr/local/bin/in-bunker /usr/bin/code --no-sandbox --user-data-dir=$VSCODE_BUNKER_DIR --password-store="basic" %F
Icon=vscode
Type=Application
Categories=Development;IDE;
StartupNotify=true
EOF

cat > /usr/share/applications/chrome-bunker.desktop <<EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Isolated Google Chrome inside Bunker network namespace
Exec=/usr/local/bin/in-bunker /usr/bin/google-chrome --no-sandbox --user-data-dir=$REAL_HOME/.config/google-chrome-bunker %U
Icon=google-chrome
Type=Application
Categories=Network;WebBrowser;
StartupNotify=true
EOF

update-desktop-database /usr/share/applications 2>/dev/null || true

# 10. Скрипт самодиагностики (/usr/local/bin/check-bunker)
cat > /usr/local/bin/check-bunker <<'EOF'
#!/usr/bin/env bash
echo "=== 🛡️ ПРОВЕРКА ИЗОЛИРОВАННОГО БУНКЕРА ==="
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
echo "✅ Внешний IP бункера: $EXT_IP"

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

# 11. Автозапуск при старте системы (systemd)
cat > /etc/systemd/system/bunker.service <<EOF
[Unit]
Description=Isolated Network Bunker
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
