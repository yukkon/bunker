#!/bin/bash
set -e

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

echo "====================================================="
echo "🛡️  Установка изолированного бункера (v23 - Final)"
echo "   Для пользователя: $REAL_USER ($REAL_HOME)"
echo "====================================================="

# 1. Ввод прокси одной строкой HOST:PORT:USER:PASS
read -rp "Введите прокси (HOST:PORT:USER:PASS или HOST:PORT): " PROXY_INPUT
PROXY_INPUT=$(echo "$PROXY_INPUT" | tr -d '[:space:]')

if [ -z "$PROXY_INPUT" ]; then
    echo "❌ Ошибка: строка прокси не может быть пустой."
    exit 1
fi

IFS=':' read -r P_HOST P_PORT P_USER P_PASS <<< "$PROXY_INPUT"

if [ -z "$P_HOST" ] || [ -z "$P_PORT" ]; then
    echo "❌ Ошибка: неверный формат. Используйте HOST:PORT:USER:PASS или HOST:PORT."
    exit 1
fi

if [ -n "$P_USER" ] && [ -n "$P_PASS" ]; then
    PROXY_URL="http://${P_USER}:${P_PASS}@${P_HOST}:${P_PORT}"
else
    PROXY_URL="http://${P_HOST}:${P_PORT}"
fi

echo "⚙️  Проверяем и устанавливаем зависимости (tun2socks, gost, dnsproxy)..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl wget netcat-openbsd dnsutils iproute2 iptables ufw python3

# Установка tun2socks
if [ ! -x /usr/local/bin/tun2socks ]; then
    T2S_VER="v2.5.2"
    wget -q "https://github.com/xjasonlyu/tun2socks/releases/download/${T2S_VER}/tun2socks-linux-amd64.zip" -O /tmp/tun2socks.zip
    python3 -c 'import zipfile; zipfile.ZipFile("/tmp/tun2socks.zip").extractall("/tmp/t2s")'
    sudo mv /tmp/t2s/tun2socks-linux-amd64 /usr/local/bin/tun2socks
    sudo chmod +x /usr/local/bin/tun2socks
    rm -rf /tmp/tun2socks.zip /tmp/t2s
fi

# Установка gost
if [ ! -x /usr/local/bin/gost ]; then
    GOST_VER="2.11.5"
    wget -q "https://github.com/ginuerzh/gost/releases/download/v${GOST_VER}/gost-linux-amd64-${GOST_VER}.gz" -O /tmp/gost.gz
    gunzip -f /tmp/gost.gz
    sudo mv /tmp/gost /usr/local/bin/gost
    sudo chmod +x /usr/local/bin/gost
fi

# Установка dnsproxy (UDP+TCP DNS для Node.js, Shopify CLI, cloudflared)
if [ ! -x /usr/local/bin/dnsproxy ]; then
    DNS_VER="v0.73.3"
    wget -q "https://github.com/AdguardTeam/dnsproxy/releases/download/${DNS_VER}/dnsproxy-linux-amd64-${DNS_VER}.tar.gz" -O /tmp/dnsproxy.tar.gz
    tar -xzf /tmp/dnsproxy.tar.gz -C /tmp
    sudo mv /tmp/linux-amd64/dnsproxy /usr/local/bin/dnsproxy
    sudo chmod +x /usr/local/bin/dnsproxy
    rm -rf /tmp/dnsproxy.tar.gz /tmp/linux-amd64
fi

echo "✔️  Все сетевые утилиты готовы."

# 2. Создаем скрипты управления бункером
sudo tee /usr/local/bin/bunker-down.sh > /dev/null << 'EOF'
#!/bin/bash
NS="bunker"
pkill -f "tun2socks --device tun0" 2>/dev/null || true
pkill -f "gost -L" 2>/dev/null || true
pkill -f "dnsproxy -l 127.0.0.1" 2>/dev/null || true
ip netns del $NS 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
EOF
sudo chmod +x /usr/local/bin/bunker-down.sh

sudo tee /usr/local/bin/bunker-up.sh > /dev/null << EOF
#!/bin/bash
set -e
NS="bunker"
PROXY_HOST="${P_HOST}"
PROXY_URL="${PROXY_URL}"

/usr/local/bin/bunker-down.sh

# Разрешаем IP прокси заранее
RESOLVED_PROXY_IP=\$(getent ahostsv4 "\$PROXY_HOST" | awk '{print \$1; exit}')
[ -z "\$RESOLVED_PROXY_IP" ] && RESOLVED_PROXY_IP="\$PROXY_HOST"

# 1. Создаем изолированное сетевое пространство и пару veth
ip netns add \$NS
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns \$NS

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec \$NS ip link set lo up
# Отключаем IPv6 внутри бункера, чтобы localhost всегда резолвился в 127.0.0.1
ip netns exec \$NS sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
ip netns exec \$NS sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1

ip netns exec \$NS ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec \$NS ip link set veth-bunker up

# NAT и форвардинг на хосте
sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
WAN_IF=\$(ip route show default | awk '/default/ {print \$5; exit}')
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -o "\$WAN_IF" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -o "\$WAN_IF" -j MASQUERADE
iptables -C FORWARD -i veth-host -o "\$WAN_IF" -j ACCEPT 2>/dev/null || \
    iptables -I FORWARD 1 -i veth-host -o "\$WAN_IF" -j ACCEPT
iptables -C FORWARD -i "\$WAN_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
    iptables -I FORWARD 1 -i "\$WAN_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT
ufw route allow in on veth-host >/dev/null 2>&1 || true

# Настраиваем DNS бункера на локальный dnsproxy
mkdir -p /etc/netns/\$NS
cat << DNS > /etc/netns/\$NS/resolv.conf
nameserver 127.0.0.1
DNS

# 2. Запускаем локальный SOCKS5-мост в HTTP-прокси внутри бункера
ip netns exec \$NS /usr/local/bin/gost -L "socks5://127.0.0.1:1080" -F "\$PROXY_URL" >/dev/null 2>&1 &

# Полноценный UDP+TCP DNS для Node.js, Shopify CLI, cloudflared и Ruby
ip netns exec \$NS /usr/local/bin/dnsproxy -l 127.0.0.1 -p 53 -u tcp://8.8.8.8:53 -u tcp://1.1.1.1:53 >/dev/null 2>&1 &

# Проброс локальных Docker-портов (PostgreSQL 5433, Redis 6380, Mailcatcher 1026/1081)
for PORT in 5433 6380 1026 1081; do
    /usr/local/bin/gost -L "tcp://10.200.1.1:\${PORT}/127.0.0.1:\${PORT}" >/dev/null 2>&1 &
    ip netns exec \$NS /usr/local/bin/gost -L "tcp://127.0.0.1:\${PORT}/10.200.1.1:\${PORT}" >/dev/null 2>&1 &
    ufw allow in on veth-host to any port \$PORT proto tcp >/dev/null 2>&1 || true
done

# 3. Запускаем tun2socks
ip netns exec \$NS ip tuntap add mode tun dev tun0
ip netns exec \$NS ip addr add 198.18.0.1/15 dev tun0
ip netns exec \$NS ip link set tun0 up

ip netns exec \$NS ip route add "\$RESOLVED_PROXY_IP/32" via 10.200.1.1 dev veth-bunker
ip netns exec \$NS ip route add default dev tun0

ip netns exec \$NS /usr/local/bin/tun2socks --device tun0 --proxy socks5://127.0.0.1:1080 --interface veth-bunker >/dev/null 2>&1 &
sleep 1
EOF
sudo chmod +x /usr/local/bin/bunker-up.sh

# 3. Визуальная маркировка профилей (красные рамки, заголовок [BUNKER] и настройка mise для Ruby LSP)
sudo -u "$REAL_USER" python3 - "$REAL_HOME" << 'PYEOF'
import json, os, sys, glob, base64, struct, zlib

home = sys.argv[1]

# Поиск mise для Ruby LSP
mise_bin = os.path.join(home, ".local/bin/mise")
if not os.path.exists(mise_bin):
    for p in ["/usr/local/bin/mise", "/usr/bin/mise", os.path.join(home, ".local/share/mise/bin/mise")]:
        if os.path.exists(p):
            mise_bin = p
            break

# Настройка VS Code (Bunker)
vs_dir = os.path.join(home, ".vscode-bunker/User")
os.makedirs(vs_dir, exist_ok=True)
vs_settings = os.path.join(vs_dir, "settings.json")
try:
    with open(vs_settings, "r", encoding="utf-8") as f:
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

if os.path.exists(mise_bin):
    vs_data["rubyLsp.rubyVersionManager"] = {
        "identifier": "mise",
        "miseExecutablePath": mise_bin
    }
env = vs_data.get("terminal.integrated.env.linux", {})
env["PATH"] = os.path.join(home, ".local/share/mise/shims:") + "${env:PATH}"
vs_data["terminal.integrated.env.linux"] = env

with open(vs_settings, "w", encoding="utf-8") as f:
    json.dump(vs_data, f, indent=4, ensure_ascii=False)

# Настройка Chrome (Bunker)
ch_dir = os.path.join(home, ".chrome-bunker/Default")
os.makedirs(ch_dir, exist_ok=True)
ch_prefs = os.path.join(ch_dir, "Preferences")
try:
    with open(ch_prefs, "r", encoding="utf-8") as f:
        ch_data = json.load(f)
except Exception:
    ch_data = {}

ch_data.setdefault("profile", {})["name"] = "🛡️ BUNKER"
ch_data.setdefault("browser", {}).setdefault("theme", {})["user_color2"] = -8446691

with open(ch_prefs, "w", encoding="utf-8") as f:
    json.dump(ch_data, f, indent=2, ensure_ascii=False)

# Генерация PNG-иконок со щитом для меню Zorin OS
icons_dir = os.path.join(home, ".local/share/icons/hicolor/128x128/apps")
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
            icon = Image.open(src_path).convert("RGBA").resize((104, 104), Image.Resampling.LANCZOS)
            canvas.paste(icon, (12, 12), icon)
        else:
            draw.ellipse((8, 8, 120, 120), fill=base_rgb + (255,))
        draw.ellipse((4, 4, 124, 124), outline=(220, 38, 38, 255), width=6)
        shield = [(98, 68), (122, 76), (122, 96), (98, 122), (74, 96), (74, 76)]
        draw.polygon(shield, fill=(153, 27, 27, 255), outline=(255, 255, 255, 255))
        canvas.save(out_path, "PNG")
    except Exception:
        w, h = 128, 128
        raw = bytearray()
        for y in range(h):
            raw.append(0)
            for x in range(w):
                dx, dy = x - 64, y - 64
                dist2 = dx*dx + dy*dy
                if 54*54 <= dist2 <= 62*62:
                    raw.extend([220, 38, 38, 255])
                elif dist2 < 54*54:
                    raw.extend([base_rgb[0], base_rgb[1], base_rgb[2], 255])
                else:
                    raw.extend([0, 0, 0, 0])
        def chunk(tag, data):
            return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", zlib.crc32(tag + data) & 0xffffffff)
        png = bytes([137, 80, 78, 71, 13, 10, 26, 10])
        png += chunk(b"IHDR", struct.pack("!IIBBBBB", w, h, 8, 6, 0, 0, 0))
        png += chunk(b"IDAT", zlib.compress(bytes(raw)))
        png += chunk(b"IEND", b"")
        with open(out_path, "wb") as f:
            f.write(png)

make_png_icon(find_icon(["google-chrome", "chrome"]), os.path.join(icons_dir, "chrome-bunker.png"), (234, 67, 53))
make_png_icon(find_icon(["visual-studio-code", "vscode", "code"]), os.path.join(icons_dir, "vscode-bunker.png"), (0, 122, 204))
PYEOF

# 4. Создаем ярлыки в меню приложений
APPS_DIR="$REAL_HOME/.local/share/applications"
sudo -u "$REAL_USER" mkdir -p "$APPS_DIR"

sudo -u "$REAL_USER" tee "$APPS_DIR/chrome-bunker.desktop" > /dev/null << EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Isolated Google Chrome via Proxy
Exec=bash -c 'ip netns list | grep -q "^bunker" || pkexec /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u $REAL_USER google-chrome --user-data-dir="$REAL_HOME/.chrome-bunker" --no-first-run'
Icon=chrome-bunker
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

sudo -u "$REAL_USER" tee "$APPS_DIR/vscode-bunker.desktop" > /dev/null << EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Isolated VS Code via Proxy
Exec=bash -c 'ip netns list | grep -q "^bunker" || pkexec /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u $REAL_USER env PATH="$REAL_HOME/.local/share/mise/shims:$REAL_HOME/.local/bin:\$PATH" code --user-data-dir="$REAL_HOME/.vscode-bunker"'
Icon=vscode-bunker
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

sudo -u "$REAL_USER" tee "$APPS_DIR/bunker-stop.desktop" > /dev/null << EOF
[Desktop Entry]
Name=Stop Bunker Proxy
Comment=Shutdown isolated bunker network
Exec=pkexec /usr/local/bin/bunker-down.sh
Icon=security-high
Terminal=false
Type=Application
Categories=System;
EOF

# Разрешаем беспарольный запуск только bunker-up/down и ip netns exec bunker для текущего пользователя
sudo tee /etc/sudoers.d/bunker-nopasswd > /dev/null << EOF
$REAL_USER ALL=(root) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/sbin/ip netns exec bunker *
EOF
sudo chmod 0440 /etc/sudoers.d/bunker-nopasswd

sudo -u "$REAL_USER" gtk-update-icon-cache -f -t "$REAL_HOME/.local/share/icons/hicolor" 2>/dev/null || true
sudo -u "$REAL_USER" update-desktop-database "$APPS_DIR" 2>/dev/null || true

# 5. Запускаем и тестируем
echo "🔄 Запускаем бункер и проверяем связь через прокси..."
sudo /usr/local/bin/bunker-up.sh
EXT_IP=$(sudo ip netns exec bunker curl -s --max-time 10 https://api.ipify.org || true)

if [ -n "$EXT_IP" ]; then
    echo "✅ Успех! Бункер работает. Внешний IP внутри бункера: $EXT_IP"
else
    echo "⚠️  Внимание: не удалось получить внешний IP при проверке. Проверьте данные прокси."
fi
