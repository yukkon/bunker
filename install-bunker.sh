#!/bin/bash
set -e

echo "====================================================="
echo "🛡️  Установщик изолированного бункера для Zorin OS"
echo "    (Версия v22: tun2socks + gost + dnsproxy + IPv4)"
echo "====================================================="
echo ""
read -p "Введите данные HTTP-прокси (HOST:PORT:USER:PASS или HOST:PORT): " PROXY_INPUT

if [ -z "$PROXY_INPUT" ]; then
    echo "❌ Ошибка: строка прокси не может быть пустой."
    exit 1
fi

IFS=':' read -r PROXY_HOST PROXY_PORT PROXY_USER PROXY_PASS <<< "$PROXY_INPUT"

if [ -z "$PROXY_HOST" ] || [ -z "$PROXY_PORT" ]; then
    echo "❌ Ошибка: неверный формат. Ожидается HOST:PORT:USER:PASS или HOST:PORT."
    exit 1
fi

CURRENT_USER=$(whoami)
USER_HOME=$(eval echo ~$CURRENT_USER)

echo ""
echo "⚙️  Настраиваем бункер для пользователя $CURRENT_USER..."

# 1. Установка необходимых утилит (tun2socks, gost, dnsproxy)
sudo mkdir -p /usr/local/bin

if [ ! -x /usr/local/bin/tun2socks ]; then
    echo "📥 Скачиваем tun2socks..."
    HOST_GH="https://github.com"
    REPO_TUN="xjasonlyu/tun2socks"
    FILE_TUN="tun2socks-linux-amd64.zip"
    wget -q "${HOST_GH}/${REPO_TUN}/releases/latest/download/${FILE_TUN}" -O /tmp/tun2socks.zip
    unzip -qo /tmp/tun2socks.zip -d /tmp/tun2socks_dir
    sudo mv /tmp/tun2socks_dir/tun2socks-linux-amd64 /usr/local/bin/tun2socks
    sudo chmod +x /usr/local/bin/tun2socks
    rm -rf /tmp/tun2socks.zip /tmp/tun2socks_dir
fi

if [ ! -x /usr/local/bin/gost ]; then
    echo "📥 Скачиваем gost..."
    HOST_GH="https://github.com"
    REPO_GOST="ginuerzh/gost"
    FILE_GOST="gost-linux-amd64-2.11.5.gz"
    wget -q "${HOST_GH}/${REPO_GOST}/releases/download/v2.11.5/${FILE_GOST}" -O /tmp/gost.gz
    gunzip -f /tmp/gost.gz
    sudo mv /tmp/gost /usr/local/bin/gost
    sudo chmod +x /usr/local/bin/gost
fi

if [ ! -x /usr/local/bin/dnsproxy ]; then
    echo "📥 Скачиваем dnsproxy..."
    HOST_GH="https://github.com"
    REPO_DNS="AdguardTeam/dnsproxy"
    VER_DNS="v0.73.3"
    FILE_DNS="dnsproxy-linux-amd64-${VER_DNS}.tar.gz"
    wget -q "${HOST_GH}/${REPO_DNS}/releases/download/${VER_DNS}/${FILE_DNS}" -O /tmp/dnsproxy.tar.gz
    tar -xzf /tmp/dnsproxy.tar.gz -C /tmp
    sudo mv /tmp/linux-amd64/dnsproxy /usr/local/bin/dnsproxy
    sudo chmod +x /usr/local/bin/dnsproxy
    rm -rf /tmp/dnsproxy.tar.gz /tmp/linux-amd64
fi

echo "✔️  Утилиты tun2socks, gost и dnsproxy готовы."

# Формируем строку подключения к прокси
if [ -n "$PROXY_USER" ] && [ -n "$PROXY_PASS" ]; then
    PROXY_URL="http://${PROXY_USER}:${PROXY_PASS}@${PROXY_HOST}:${PROXY_PORT}"
else
    PROXY_URL="http://${PROXY_HOST}:${PROXY_PORT}"
fi

# 2. Создаем скрипт запуска бункера /usr/local/bin/bunker-up.sh
sudo tee /usr/local/bin/bunker-up.sh > /dev/null << EOF
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

NS="bunker"
PROXY_HOST="${PROXY_HOST}"
PROXY_URL="${PROXY_URL}"

# Очистка предыдущего состояния
ip netns del \$NS 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
pkill -f "gost -L" 2>/dev/null || true
pkill -f "tun2socks" 2>/dev/null || true
pkill -f "dnsproxy" 2>/dev/null || true

# Разрешаем IP-форвардинг на хосте
sysctl -w net.ipv4.ip_forward=1 >/dev/null

# Разрешаем резолвинг адреса прокси до включения изоляции
RESOLVED_PROXY_IP=\$(getent ahostsv4 "\$PROXY_HOST" | awk '{print \$1; exit}')
if [ -z "\$RESOLVED_PROXY_IP" ]; then
    RESOLVED_PROXY_IP="\$PROXY_HOST"
fi
FINAL_PROXY_URL=\$(echo "\$PROXY_URL" | sed "s|\${PROXY_HOST}|\${RESOLVED_PROXY_IP}|g")

# 1. Создаем изолированное сетевое пространство
ip netns add \$NS
ip netns exec \$NS ip link set lo up
ip netns exec \$NS sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
ip netns exec \$NS sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1

# 2. Создаем виртуальный кабель (veth) между хостом и бункером
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns \$NS

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec \$NS ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec \$NS ip link set veth-bunker up

# Настраиваем NAT и правила UFW/iptables для выхода бункера только к прокси и локальным портам
WAN_IF=\$(ip route show default | awk '/default/ {print \$5; exit}')
if [ -n "\$WAN_IF" ]; then
    iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -o "\$WAN_IF" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -o "\$WAN_IF" -j MASQUERADE
fi
iptables -C FORWARD -i veth-host -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i veth-host -j ACCEPT
iptables -C FORWARD -o veth-host -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -o veth-host -j ACCEPT

if command -v ufw >/dev/null 2>&1; then
    ufw route allow in on veth-host >/dev/null 2>&1 || true
    for PORT in 5433 6380 1026 1081; do
        ufw allow in on veth-host to any port \$PORT proto tcp >/dev/null 2>&1 || true
    done
fi

# Точечный маршрут внутри бункера до внешнего прокси-сервера
ip netns exec \$NS ip route add "\${RESOLVED_PROXY_IP}/32" via 10.200.1.1 dev veth-bunker

# Поднимаем TUN-интерфейс внутри бункера
ip netns exec \$NS ip tuntap add mode tun dev tun0
ip netns exec \$NS ip addr add 198.18.0.1/15 dev tun0
ip netns exec \$NS ip link set dev tun0 up
ip netns exec \$NS ip route add default dev tun0

# Настраиваем локальный DNS внутри бункера
mkdir -p /etc/netns/\$NS
cat << DNS_EOF > /etc/netns/\$NS/resolv.conf
nameserver 127.0.0.1
options use-vc
DNS_EOF

# Запускаем мост gost (SOCKS5 -> внешний HTTP прокси)
ip netns exec \$NS /usr/local/bin/gost -L "socks5://127.0.0.1:1080" -F "\$FINAL_PROXY_URL" >/dev/null 2>&1 &

# Проброс локальных Docker-сервисов (Postgres 5433, Redis 6380, Mailcatcher 1026/1081)
for PORT in 5433 6380 1026 1081; do
    /usr/local/bin/gost -L "tcp://10.200.1.1:\${PORT}/127.0.0.1:\${PORT}" >/dev/null 2>&1 &
    ip netns exec \$NS /usr/local/bin/gost -L "tcp://127.0.0.1:\${PORT}/10.200.1.1:\${PORT}" >/dev/null 2>&1 &
done

# Полноценный UDP+TCP DNS-прокси внутри бункера (для Node.js, Shopify CLI, Ruby, браузеров)
ip netns exec \$NS /usr/local/bin/dnsproxy -l 127.0.0.1 -p 53 -u tcp://8.8.8.8:53 -u tcp://1.1.1.1:53 >/dev/null 2>&1 &

# 3. Запускаем tun2socks
ip netns exec \$NS /usr/local/bin/tun2socks --device tun0 --proxy "socks5://127.0.0.1:1080" --interface veth-bunker >/dev/null 2>&1 &
EOF

sudo chmod 755 /usr/local/bin/bunker-up.sh

# 3. Создаем скрипт выключения бункера /usr/local/bin/bunker-down.sh
sudo tee /usr/local/bin/bunker-down.sh > /dev/null << 'EOF'
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ip netns del bunker 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
pkill -f "gost -L" 2>/dev/null || true
pkill -f "tun2socks" 2>/dev/null || true
pkill -f "dnsproxy" 2>/dev/null || true
echo "✅ Бункер остановлен."
EOF
sudo chmod 755 /usr/local/bin/bunker-down.sh

# 4. Настраиваем sudoers для запуска без пароля
echo "${CURRENT_USER} ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/sbin/ip netns exec bunker *" | sudo tee /etc/sudoers.d/bunker > /dev/null
sudo chmod 440 /etc/sudoers.d/bunker

# 5. Настраиваем визуальную маркировку профилей и PNG-иконки
python3 - << 'PYEOF'
import json, os, glob, struct, zlib

# 5.1. VS Code (Bunker)
vscode_settings = os.path.expanduser("~/.vscode-bunker/User/settings.json")
os.makedirs(os.path.dirname(vscode_settings), exist_ok=True)
try:
    with open(vscode_settings, "r", encoding="utf-8") as f:
        vs_data = json.load(f)
except Exception:
    vs_data = {}

vs_data["window.title"] = "🛡️ [BUNKER] ${dirty}${activeEditorShort}${separator}${rootName}"
colors = vs_data.get("workbench.colorCustomizations", {})
colors.update({
    "titleBar.activeBackground": "#7f1d1d",
    "titleBar.activeForeground": "#ffffff",
    "titleBar.inactiveBackground": "#450a0a",
    "titleBar.inactiveForeground": "#fca5a5",
    "statusBar.background": "#7f1d1d",
    "statusBar.foreground": "#ffffff",
    "activityBar.border": "#ef4444"
})
vs_data["workbench.colorCustomizations"] = colors
with open(vscode_settings, "w", encoding="utf-8") as f:
    json.dump(vs_data, f, indent=4, ensure_ascii=False)

# 5.2. Chrome (Bunker)
chrome_prefs = os.path.expanduser("~/.chrome-bunker/Default/Preferences")
os.makedirs(os.path.dirname(chrome_prefs), exist_ok=True)
try:
    with open(chrome_prefs, "r", encoding="utf-8") as f:
        ch_data = json.load(f)
except Exception:
    ch_data = {}

ch_data.setdefault("profile", {})["name"] = "🛡️ BUNKER"
ch_data.setdefault("browser", {}).setdefault("theme", {})["user_color2"] = -8446691
with open(chrome_prefs, "w", encoding="utf-8") as f:
    json.dump(ch_data, f, indent=2, ensure_ascii=False)

# 5.3. Генерация PNG-иконок со щитом
icons_dir = os.path.expanduser("~/.local/share/icons/hicolor/128x128/apps")
os.makedirs(icons_dir, exist_ok=True)

def find_icon(names):
    for name in names:
        for base in ["/usr/share/icons", "/usr/share/pixmaps"]:
            matches = glob.glob(f"{base}/**/{name}*.png", recursive=True)
            matches.sort(key=lambda x: ("256" in x, "128" in x, len(x)), reverse=True)
            if matches:
                return matches[0]
    return ""

def make_png_icon(src_path, out_path, base_rgb):
    try:
        from PIL import Image, ImageDraw
        size = 128
        canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
        draw = ImageDraw.Draw(canvas)
        if src_path and os.path.exists(src_path):
            orig = Image.open(src_path).convert("RGBA").resize((108, 108), Image.LANCZOS)
            canvas.paste(orig, (10, 10), orig)
        else:
            draw.ellipse([10, 10, 118, 118], fill=base_rgb + (255,))
        draw.ellipse([4, 4, 124, 124], outline=(220, 38, 38, 255), width=6)
        shield = [(98, 72), (120, 80), (120, 98), (98, 122), (76, 98), (76, 80)]
        draw.polygon(shield, fill=(153, 27, 27, 255), outline=(255, 255, 255, 255))
        canvas.save(out_path, "PNG")
    except ImportError:
        w, h = 128, 128
        raw = bytearray()
        r0, g0, b0 = base_rgb
        for y in range(h):
            raw.append(0)
            for x in range(w):
                dx, dy = x - 64, y - 64
                dist = (dx*dx + dy*dy) ** 0.5
                if 76 <= x <= 120 and 74 <= y <= 120:
                    raw.extend([153, 27, 27, 255])
                elif 55 <= dist <= 61:
                    raw.extend([220, 38, 38, 255])
                elif dist < 55:
                    raw.extend([r0, g0, b0, 255])
                else:
                    raw.extend([0, 0, 0, 0])
        def chunk(tag, data):
            return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", zlib.crc32(tag + data) & 0xffffffff)
        png = bytes([137, 80, 78, 71, 13, 10, 26, 10]) + chunk(b"IHDR", struct.pack("!IIBBBBB", w, h, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(bytes(raw))) + chunk(b"IEND", b"")
        with open(out_path, "wb") as f:
            f.write(png)

make_png_icon(find_icon(["google-chrome", "chrome"]), os.path.join(icons_dir, "chrome-bunker.png"), (234, 67, 53))
make_png_icon(find_icon(["visual-studio-code", "vscode", "code"]), os.path.join(icons_dir, "vscode-bunker.png"), (0, 122, 204))
PYEOF

# 6. Создаем ярлыки в меню приложений Zorin OS
mkdir -p "${USER_HOME}/.local/share/applications"

cat << EOF > "${USER_HOME}/.local/share/applications/chrome-bunker.desktop"
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Изолированный Google Chrome через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${CURRENT_USER} env DISPLAY=\${DISPLAY:-:0} WAYLAND_DISPLAY=\${WAYLAND_DISPLAY} XDG_RUNTIME_DIR=\${XDG_RUNTIME_DIR} google-chrome --user-data-dir=${USER_HOME}/.chrome-bunker --no-first-run"
Icon=${USER_HOME}/.local/share/icons/hicolor/128x128/apps/chrome-bunker.png
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

cat << EOF > "${USER_HOME}/.local/share/applications/vscode-bunker.desktop"
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Изолированный VS Code через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${CURRENT_USER} env DISPLAY=\${DISPLAY:-:0} WAYLAND_DISPLAY=\${WAYLAND_DISPLAY} XDG_RUNTIME_DIR=\${XDG_RUNTIME_DIR} code --user-data-dir=${USER_HOME}/.vscode-bunker"
Icon=${USER_HOME}/.local/share/icons/hicolor/128x128/apps/vscode-bunker.png
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

cat << EOF > "${USER_HOME}/.local/share/applications/bunker-stop.desktop"
[Desktop Entry]
Name=Stop Bunker Proxy
Comment=Остановить изолированную сеть прокси
Exec=sudo /usr/local/bin/bunker-down.sh
Icon=network-offline
Terminal=false
Type=Application
Categories=System;Network;
EOF

update-desktop-database "${USER_HOME}/.local/share/applications" 2>/dev/null || true
gtk-update-icon-cache -f -t "${USER_HOME}/.local/share/icons/hicolor" 2>/dev/null || true

# 7. Запускаем и проверяем работу бункера
echo "🔄 Запускаем бункер и проверяем связь через прокси..."
sudo /usr/local/bin/bunker-up.sh
sleep 2

EXT_IP=\$(sudo ip netns exec bunker curl -s --max-time 10 https://api.ipify.org || true)
if [ -n "\$EXT_IP" ]; then
    echo "✅ Успех! Бункер работает. Внешний IP внутри бункера: \$EXT_IP"
else
    echo "⚠️  Внимание: не удалось получить внешний IP при проверке. Проверьте данные прокси."
fi
