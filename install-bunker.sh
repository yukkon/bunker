#!/bin/bash

echo "=========================================="
echo "   Установка изолированного Proxy-бункера"
echo "=========================================="
echo ""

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

echo "⚙️  Настраиваем бункер для $REAL_USER..."

if [ -n "$PROXY_USER" ]; then
    PROXY_URL="http://${PROXY_USER}:${PROXY_PASS}@${PROXY_IP}:${PROXY_PORT}"
else
    PROXY_URL="http://${PROXY_IP}:${PROXY_PORT}"
fi

# 1. Проверка утилит
if [ ! -x /usr/local/bin/tun2socks ] || [ ! -x /usr/local/bin/gost ]; then
    echo "📥 Скачиваем недостающие утилиты..."
    sudo apt-get update -qq && sudo apt-get install -y -qq wget unzip curl >/dev/null 2>&1
    HOST="https://github.com"

    if [ ! -x /usr/local/bin/tun2socks ]; then
        wget -q "${HOST}/xjasonlyu/tun2socks/releases/latest/download/tun2socks-linux-amd64.zip" -O /tmp/tun2socks.zip
        unzip -q -o /tmp/tun2socks.zip -d /tmp/
        sudo mv -f /tmp/tun2socks-linux-amd64 /usr/local/bin/tun2socks
        sudo chmod +x /usr/local/bin/tun2socks
        rm -f /tmp/tun2socks.zip
    fi

    if [ ! -x /usr/local/bin/gost ]; then
        wget -q "${HOST}/ginuerzh/gost/releases/download/v2.11.5/gost-linux-amd64-2.11.5.gz" -O /tmp/gost.gz
        gunzip -f /tmp/gost.gz
        sudo mv -f /tmp/gost /usr/local/bin/gost
        sudo chmod +x /usr/local/bin/gost
    fi
else
    echo "✔️  Утилиты tun2socks и gost уже установлены."
fi

# 2. Создаем скрипт запуска (разрешаем домен прокси ДО запуска tun0 + исключаем 127.0.0.1 и локалку из маршрута tun0)
sudo tee /usr/local/bin/bunker-up.sh > /dev/null << EOF
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
NS="bunker"

ip netns del \$NS 2>/dev/null
ip link del veth-host 2>/dev/null
pkill -f "gost -L socks5://127.0.0.1:1080" 2>/dev/null

# Включаем форвардинг и NAT на хосте + разрешаем транзит в UFW
sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
if command -v ufw >/dev/null 2>&1; then
    ufw route allow in on veth-host >/dev/null 2>&1
    ufw route allow out on veth-host >/dev/null 2>&1
fi
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -j MASQUERADE
iptables -I FORWARD 1 -i veth-host -j ACCEPT 2>/dev/null
iptables -I FORWARD 1 -o veth-host -j ACCEPT 2>/dev/null

# Разрешаем адрес прокси на хосте (пока DNS работает напрямую)
RESOLVED_PROXY_IP=\$(getent ahostsv4 "${PROXY_IP}" | awk '{print \$1; exit}')
if [ -z "\$RESOLVED_PROXY_IP" ]; then
    RESOLVED_PROXY_IP="${PROXY_IP}"
fi

# Создаем сетевое пространство и виртуальный кабель
ip netns add \$NS
ip netns exec \$NS ip link set lo up

ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns \$NS

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec \$NS ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec \$NS ip link set veth-bunker up

# Поднимаем TUN-интерфейс внутри бункера
ip netns exec \$NS ip tuntap add mode tun dev tun0
ip netns exec \$NS ip addr add 198.18.0.1/15 dev tun0
ip netns exec \$NS ip link set dev tun0 up

# Прямой маршрут ТОЛЬКО к IP вашего прокси-сервера через veth-bunker
ip netns exec \$NS ip route add "\$RESOLVED_PROXY_IP"/32 via 10.200.1.1 dev veth-bunker

# Весь остальной трафик (включая 8.8.8.8 и 1.1.1.1) идет строго в tun0
ip netns exec \$NS ip route add default dev tun0

# Запускаем gost, подключая его сразу к разрешенному IP прокси (чтобы gost не делал DNS-запросов)
if [ -n "${PROXY_USER}" ]; then
    DIRECT_PROXY_URL="http://${PROXY_USER}:${PROXY_PASS}@\${RESOLVED_PROXY_IP}:${PROXY_PORT}"
else
    DIRECT_PROXY_URL="http://\${RESOLVED_PROXY_IP}:${PROXY_PORT}"
fi

ip netns exec \$NS /usr/local/bin/gost -L "socks5://127.0.0.1:1080" -L "dns://127.0.0.1:53?mode=tcp&dns=8.8.8.8:53,1.1.1.1:53" -F "\${DIRECT_PROXY_URL}" >/var/log/bunker-gost.log 2>&1 &

# Запускаем tun2socks
ip netns exec \$NS /usr/local/bin/tun2socks --device tun0 --proxy socks5://127.0.0.1:1080 >/var/log/bunker-tun.log 2>&1 &

# Настраиваем локальный DNS внутри бункера
mkdir -p /etc/netns/\$NS
echo "nameserver 127.0.0.1" > /etc/netns/\$NS/resolv.conf

sleep 1
EOF
sudo chmod 700 /usr/local/bin/bunker-up.sh

# 3. Создаем скрипт остановки
sudo tee /usr/local/bin/bunker-down.sh > /dev/null << 'EOF'
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ip netns del bunker 2>/dev/null
ip link del veth-host 2>/dev/null
pkill -f "gost -L socks5://127.0.0.1:1080" 2>/dev/null
EOF
sudo chmod 755 /usr/local/bin/bunker-down.sh

# 4. Правила sudoers без пароля
echo "$REAL_USER ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/sbin/ip netns exec bunker *, /sbin/ip netns exec bunker *" | sudo tee /etc/sudoers.d/bunker > /dev/null
sudo chmod 440 /etc/sudoers.d/bunker

# 5. Ярлыки в меню приложений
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

# 6. Тестовый запуск и диагностика
echo "🔄 Запускаем бункер и проверяем связь через прокси..."
sudo /usr/local/bin/bunker-up.sh
TEST_IP=$(sudo ip netns exec bunker curl -s --max-time 8 https://api.ipify.org)

if [ -n "$TEST_IP" ]; then
    echo "✅ Успех! Бункер работает. Внешний IP внутри бункера: $TEST_IP"
else
    echo "⚠️  Связь не прошла. Тест прямого DNS и IP внутри бункера:"
    echo "DNS 127.0.0.1:"
    sudo ip netns exec bunker dig +short +time=3 api.ipify.org @127.0.0.1 2>&1
    echo "HTTPS по прямому IP (1.1.1.1):"
    sudo ip netns exec bunker curl -sI --max-time 5 https://1.1.1.1 | head -n 1
fi
