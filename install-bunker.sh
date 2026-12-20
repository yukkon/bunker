#!/bin/bash

echo "=========================================="
echo "   Установка изолированного Proxy-бункера"
echo "=========================================="
echo ""

# Интерактивный ввод данных прокси
read -p "Введите IP-адрес или домен прокси: " PROXY_IP
while [ -z "$PROXY_IP" ]; do
    read -p "Адрес не может быть пустым. Введите IP или домен: " PROXY_IP
done

read -p "Введите порт прокси (например, 8080): " PROXY_PORT
while [ -z "$PROXY_PORT" ]; do
    read -p "Порт не может быть пустым. Введите порт: " PROXY_PORT
done

read -p "Введите логин прокси (оставьте пустым, если без авторизации): " PROXY_USER

if [ -n "$PROXY_USER" ]; then
    read -s -p "Введите пароль прокси (символы скрыты): " PROXY_PASS
    echo ""
fi

echo ""
REAL_USER=${SUDO_USER:-$USER}
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

echo "⚙️  Начинаем автоматическую установку и настройку для пользователя $REAL_USER..."

# Формирование строки подключения для gost
if [ -n "$PROXY_USER" ]; then
    PROXY_URL="http://${PROXY_USER}:${PROXY_PASS}@${PROXY_IP}:${PROXY_PORT}"
else
    PROXY_URL="http://${PROXY_IP}:${PROXY_PORT}"
fi

# 1. Проверка и установка утилит tun2socks и gost
if ! command -v tun2socks >/dev/null 2>&1 || ! command -v gost >/dev/null 2>&1; then
    echo "📥 Скачиваем недостающие утилиты (tun2socks и gost)..."
    sudo apt-get update -qq && sudo apt-get install -y -qq wget unzip >/dev/null 2>&1
    
    HOST="https://github.com"
    if ! command -v tun2socks >/dev/null 2>&1; then
        wget -q "${HOST}/xjasonlyu/tun2socks/releases/latest/download/tun2socks-linux-amd64.zip" -O /tmp/tun2socks.zip
        unzip -q -o /tmp/tun2socks.zip -d /tmp/
        sudo mv /tmp/tun2socks-linux-amd64 /usr/local/bin/tun2socks
        sudo chmod +x /usr/local/bin/tun2socks
        rm -f /tmp/tun2socks.zip
    fi

    if ! command -v gost >/dev/null 2>&1; then
        wget -q "${HOST}/ginuerzh/gost/releases/download/v2.11.5/gost-linux-amd64-2.11.5.gz" -O /tmp/gost.gz
        gunzip -f /tmp/gost.gz
        sudo mv /tmp/gost /usr/local/bin/gost
        sudo chmod +x /usr/local/bin/gost
    fi
fi

# 2. Создаем системный скрипт запуска бункера
sudo tee /usr/local/bin/bunker-up.sh > /dev/null << EOF
#!/bin/bash
NS="bunker"

ip netns del \$NS 2>/dev/null
ip link del veth-host 2>/dev/null
pkill -f "gost -L socks5://10.200.1.1:1080" 2>/dev/null

gost -L socks5://10.200.1.1:1080 -F "${PROXY_URL}" >/dev/null 2>&1 &

ip netns add \$NS
ip netns exec \$NS ip link set lo up

ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns \$NS

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec \$NS ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec \$NS ip link set veth-bunker up

ip netns exec \$NS ip tuntap add mode tun dev tun0
ip netns exec \$NS ip addr add 198.18.0.1/15 dev tun0
ip netns exec \$NS ip link set dev tun0 up
ip netns exec \$NS ip route add default dev tun0

mkdir -p /etc/netns/\$NS
echo "nameserver 8.8.8.8" > /etc/netns/\$NS/resolv.conf

ip netns exec \$NS tun2socks -device tun0 -proxy socks5://10.200.1.1:1080 >/dev/null 2>&1 &
EOF
sudo chmod 700 /usr/local/bin/bunker-up.sh

# 3. Создаем системный скрипт остановки бункера
sudo tee /usr/local/bin/bunker-down.sh > /dev/null << 'EOF'
#!/bin/bash
ip netns del bunker 2>/dev/null
ip link del veth-host 2>/dev/null
pkill -f "gost -L socks5://10.200.1.1:1080" 2>/dev/null
EOF
sudo chmod 755 /usr/local/bin/bunker-down.sh

# 4. Настраиваем права sudo без пароля для ярлыков
echo "$REAL_USER ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/sbin/ip netns exec bunker *, /sbin/ip netns exec bunker *" | sudo tee /etc/sudoers.d/bunker > /dev/null
sudo chmod 440 /etc/sudoers.d/bunker

# 5. Создаем ярлыки в меню приложений Zorin OS
APP_DIR="$REAL_HOME/.local/share/applications"
mkdir -p "$APP_DIR"

cat << EOF > "$APP_DIR/chrome-bunker.desktop"
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Изолированный Chrome через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u $REAL_USER DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS google-chrome --user-data-dir=$REAL_HOME/.chrome-bunker --no-first-run"
Icon=google-chrome
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

cat << EOF > "$APP_DIR/vscode-bunker.desktop"
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Изолированный VS Code через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u $REAL_USER DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS code --user-data-dir=$REAL_HOME/.vscode-bunker"
Icon=visual-studio-code
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

cat << EOF > "$APP_DIR/bunker-stop.desktop"
[Desktop Entry]
Name=Stop Bunker Proxy
Comment=Выключить изолированную сеть прокси
Exec=sudo /usr/local/bin/bunker-down.sh
Icon=network-offline
Terminal=false
Type=Application
Categories=System;Network;
EOF

chown -R "$REAL_USER:$REAL_USER" "$APP_DIR"

echo ""
echo "✅ Установка завершена! Теперь в меню Zorin OS доступны ярлыки:"
echo "   • Chrome (Bunker)"
echo "   • VS Code (Bunker)"
echo "   • Stop Bunker Proxy"
