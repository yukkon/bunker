#!/bin/bash

echo "========================================================"
echo "🛡️  Мастер установки Bunker Proxy v16 (Zorin OS)"
echo "========================================================"
echo ""

read -p "Введите прокси в формате HOST:PORT:USER:PASS (или HOST:PORT): " PROXY_INPUT

if [ -z "$PROXY_INPUT" ]; then
    echo "❌ Ошибка: строка прокси не может быть пустой."
    exit 1
fi

IFS=':' read -r PROXY_HOST PROXY_PORT PROXY_USER PROXY_PASS <<< "$PROXY_INPUT"

if [ -z "$PROXY_HOST" ] || [ -z "$PROXY_PORT" ]; then
    echo "❌ Ошибка: неверный формат. Используйте HOST:PORT:USER:PASS или HOST:PORT."
    exit 1
fi

if [ -n "$PROXY_USER" ] && [ -n "$PROXY_PASS" ]; then
    PROXY_URL="http://${PROXY_USER}:${PROXY_PASS}@${PROXY_HOST}:${PROXY_PORT}"
else
    PROXY_URL="http://${PROXY_HOST}:${PROXY_PORT}"
fi

CURRENT_USER=$USER
USER_HOME=$HOME

echo ""
echo "⚙️  Настраиваем бункер для ${CURRENT_USER} (включая проброс PostgreSQL 5433)..."

# 1. Проверка и установка утилит
if [ -x /usr/local/bin/tun2socks ] && [ -x /usr/local/bin/gost ]; then
    echo "✔️  Утилиты tun2socks и gost уже установлены."
else
    echo "📥 Скачиваем недостающие утилиты..."
    HOST="https://github.com"
    if [ ! -x /usr/local/bin/tun2socks ]; then
        wget -q "${HOST}/xjasonlyu/tun2socks/releases/latest/download/tun2socks-linux-amd64.zip" -O /tmp/tun2socks.zip
        unzip -qo /tmp/tun2socks.zip -d /tmp/
        sudo mv /tmp/tun2socks-linux-amd64 /usr/local/bin/tun2socks
        sudo chmod +x /usr/local/bin/tun2socks
        rm -f /tmp/tun2socks.zip
    fi
    if [ ! -x /usr/local/bin/gost ]; then
        wget -q "${HOST}/ginuerzh/gost/releases/download/v2.11.5/gost-linux-amd64-2.11.5.gz" -O /tmp/gost.gz
        gunzip -f /tmp/gost.gz
        sudo mv /tmp/gost /usr/local/bin/gost
        sudo chmod +x /usr/local/bin/gost
    fi
fi

# 2. Разрешаем IP forwarding и настраиваем UFW / NAT
sudo sysctl -w net.ipv4.ip_forward=1 >/dev/null

if command -v ufw >/dev/null 2>&1 && sudo ufw status | grep -q "Status: active"; then
    sudo ufw route allow in on veth-host >/dev/null 2>&1
    sudo ufw allow in on veth-host to any port 5433 proto tcp >/dev/null 2>&1
fi

# 3. Создаем /usr/local/bin/bunker-up.sh
sudo tee /usr/local/bin/bunker-up.sh > /dev/null << EOF
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

NS="bunker"
PROXY_HOST="${PROXY_HOST}"
PROXY_URL="${PROXY_URL}"

# Очистка предыдущего состояния
ip netns del \$NS 2>/dev/null
ip link del veth-host 2>/dev/null
pkill -f "gost -L" 2>/dev/null
iptables -t nat -D POSTROUTING -s 10.200.1.0/24 -j MASQUERADE 2>/dev/null

# Разрешаем IPv4 forwarding и NAT для подсети бункера
sysctl -w net.ipv4.ip_forward=1 >/dev/null
iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -j MASQUERADE
iptables -I FORWARD 1 -i veth-host -j ACCEPT 2>/dev/null
iptables -I FORWARD 1 -o veth-host -j ACCEPT 2>/dev/null

# Резолвим IP внешнего прокси до изоляции
RESOLVED_PROXY_IP=\$(getent ahostsv4 "\$PROXY_HOST" | awk '{print \$1; exit}')
if [ -z "\$RESOLVED_PROXY_IP" ]; then
    RESOLVED_PROXY_IP="\$PROXY_HOST"
fi

# 1. Создаем изолированное сетевое пространство
ip netns add \$NS
ip netns exec \$NS ip link set lo up

# 2. Создаем пару виртуальных интерфейсов veth
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns \$NS

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec \$NS ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec \$NS ip link set veth-bunker up

# Точечный маршрут только до внешнего прокси через veth-host
ip netns exec \$NS ip route add "\${RESOLVED_PROXY_IP}/32" via 10.200.1.1 dev veth-bunker

# Поднимаем TUN-интерфейс внутри бункера
ip netns exec \$NS ip tuntap add mode tun dev tun0
ip netns exec \$NS ip addr add 198.18.0.1/15 dev tun0
ip netns exec \$NS ip link set dev tun0 up
ip netns exec \$NS ip route add default dev tun0

# Настраиваем DNS (TCP-режим через локальный мост 127.0.0.1:53)
mkdir -p /etc/netns/\$NS
cat << DNS_EOF > /etc/netns/\$NS/resolv.conf
nameserver 127.0.0.1
options use-vc
DNS_EOF

# Запускаем SOCKS5-мост и TCP-DNS внутри бункера
ip netns exec \$NS /usr/local/bin/gost -L "socks5://127.0.0.1:1080" -F "\$PROXY_URL" >/tmp/bunker-gost.log 2>&1 &
sleep 1
ip netns exec \$NS /usr/local/bin/gost -L "tcp://127.0.0.1:53/8.8.8.8:53" -F "socks5://127.0.0.1:1080" >/tmp/bunker-dns.log 2>&1 &

# Проброс локального Docker PostgreSQL (5433) с хоста внутрь бункера
/usr/local/bin/gost -L "tcp://10.200.1.1:5433/127.0.0.1:5433" >/dev/null 2>&1 &
ip netns exec \$NS /usr/local/bin/gost -L "tcp://127.0.0.1:5433/10.200.1.1:5433" >/dev/null 2>&1 &

# 3. Запускаем tun2socks внутри бункера
ip netns exec \$NS /usr/local/bin/tun2socks --device tun0 --proxy socks5://127.0.0.1:1080 --interface veth-bunker >/tmp/bunker-tun.log 2>&1 &
sleep 2
EOF

sudo chmod 755 /usr/local/bin/bunker-up.sh

# 4. Создаем /usr/local/bin/bunker-down.sh
sudo tee /usr/local/bin/bunker-down.sh > /dev/null << 'EOF'
#!/bin/bash
ip netns del bunker 2>/dev/null
ip link del veth-host 2>/dev/null
pkill -f "gost -L" 2>/dev/null
iptables -t nat -D POSTROUTING -s 10.200.1.0/24 -j MASQUERADE 2>/dev/null
iptables -D FORWARD -i veth-host -j ACCEPT 2>/dev/null
iptables -D FORWARD -o veth-host -j ACCEPT 2>/dev/null
EOF

sudo chmod 755 /usr/local/bin/bunker-down.sh

# 5. Настраиваем sudoers для запуска без пароля
echo "${CURRENT_USER} ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/sbin/ip netns exec bunker *" | sudo tee /etc/sudoers.d/bunker > /dev/null
sudo chmod 440 /etc/sudoers.d/bunker

# 6. Создаем ярлыки в меню приложений Zorin OS
mkdir -p "${USER_HOME}/.local/share/applications"

cat << EOF > "${USER_HOME}/.local/share/applications/chrome-bunker.desktop"
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Изолированный Chrome через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${CURRENT_USER} DISPLAY=\$DISPLAY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY XDG_RUNTIME_DIR=\$XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS google-chrome --user-data-dir=${USER_HOME}/.chrome-bunker --no-first-run"
Icon=google-chrome
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

cat << EOF > "${USER_HOME}/.local/share/applications/vscode-bunker.desktop"
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Изолированный VS Code через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${CURRENT_USER} DISPLAY=\$DISPLAY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY XDG_RUNTIME_DIR=\$XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS code --user-data-dir=${USER_HOME}/.vscode-bunker"
Icon=visual-studio-code
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

cat << EOF > "${USER_HOME}/.local/share/applications/bunker-stop.desktop"
[Desktop Entry]
Name=Stop Bunker Proxy
Comment=Выключить изолированную сеть прокси
Exec=sudo /usr/local/bin/bunker-down.sh
Icon=network-offline
Terminal=false
Type=Application
Categories=System;Network;
EOF

update-desktop-database "${USER_HOME}/.local/share/applications" 2>/dev/null

# 7. Тестовый запуск и проверка связи
echo "🔄 Запускаем бункер и проверяем связь..."
sudo /usr/local/bin/bunker-up.sh

EXT_IP=$(sudo ip netns exec bunker curl -s --max-time 8 https://api.ipify.org)
PG_STATUS=$(sudo ip netns exec bunker nc -z -w 2 127.0.0.1 5433 && echo "OK" || echo "недоступен")

if [ -n "$EXT_IP" ]; then
    echo "✅ Успех! Бункер работает. Внешний IP внутри бункера: ${EXT_IP}"
    echo "🗄️  Локальный PostgreSQL (127.0.0.1:5433): ${PG_STATUS}"
else
    echo "⚠️  Бункер создан, но внешний IP не определился. Проверьте /tmp/bunker-gost.log и /tmp/bunker-tun.log"
fi
