#!/bin/bash
set -e

REAL_USER="${SUDO_USER:-$USER}"
if [ "$REAL_USER" = "root" ] || [ -z "$REAL_USER" ]; then
    echo "❌ Пожалуйста, запустите этот скрипт от имени вашего обычного пользователя (без sudo в начале команды)."
    exit 1
fi
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

echo "====================================================="
echo "🛡️  Установка изолированного бункера (v25) для $REAL_USER"
echo "====================================================="
echo "Введите данные вашего HTTP/HTTPS или SOCKS5 прокси одной строкой:"
echo "Формат: HOST:PORT:USER:PASS  (или HOST:PORT, если без пароля)"
read -r -p "Прокси: " PROXY_RAW

PROXY_RAW=$(echo "$PROXY_RAW" | tr -d '[:space:]')
if [ -z "$PROXY_RAW" ]; then
    echo "❌ Вы не ввели прокси. Установка прервана."
    exit 1
fi

IFS=':' read -r PROXY_HOST PROXY_PORT PROXY_USER PROXY_PASS <<< "$PROXY_RAW"

if [ -z "$PROXY_HOST" ] || [ -z "$PROXY_PORT" ]; then
    echo "❌ Неверный формат прокси. Ожидается HOST:PORT или HOST:PORT:USER:PASS"
    exit 1
fi

if [ -n "$PROXY_USER" ] && [ -n "$PROXY_PASS" ]; then
    GOST_UPSTREAM="http://${PROXY_USER}:${PROXY_PASS}@${PROXY_HOST}:${PROXY_PORT}"
else
    GOST_UPSTREAM="http://${PROXY_HOST}:${PROXY_PORT}"
fi

echo ""
echo "⚙️  Запрашиваем права sudo для настройки сети и утилит..."
sudo -v

echo "📦 Проверяем и устанавливаем необходимые утилиты (tun2socks, gost, dnsproxy)..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl wget unzip tar netcat-openbsd dnsutils iproute2 iptables ufw python3 >/dev/null

# 1. Установка gost v2.11.5
if [ ! -x /usr/local/bin/gost ]; then
    wget -q "https://github.com/ginuerzh/gost/releases/download/v2.11.5/gost-linux-amd64-2.11.5.gz" -O /tmp/gost.gz
    gunzip -f /tmp/gost.gz
    sudo mv /tmp/gost /usr/local/bin/gost
    sudo chmod +x /usr/local/bin/gost
fi

# 2. Установка tun2socks v2.5.2
if [ ! -x /usr/local/bin/tun2socks ]; then
    wget -q "https://github.com/xjasonlyu/tun2socks/releases/download/v2.5.2/tun2socks-linux-amd64.zip" -O /tmp/tun2socks.zip
    unzip -qo /tmp/tun2socks.zip -d /tmp/tun2socks_dir
    sudo mv /tmp/tun2socks_dir/tun2socks-linux-amd64 /usr/local/bin/tun2socks
    sudo chmod +x /usr/local/bin/tun2socks
    rm -rf /tmp/tun2socks.zip /tmp/tun2socks_dir
fi

# 3. Установка dnsproxy v0.73.3 (для полноценного UDP+TCP DNS в Node.js/Shopify CLI/Ruby)
if [ ! -x /usr/local/bin/dnsproxy ]; then
    wget -q "https://github.com/AdguardTeam/dnsproxy/releases/download/v0.73.3/dnsproxy-linux-amd64-v0.73.3.tar.gz" -O /tmp/dnsproxy.tar.gz
    tar -xzf /tmp/dnsproxy.tar.gz -C /tmp
    sudo mv /tmp/linux-amd64/dnsproxy /usr/local/bin/dnsproxy
    sudo chmod +x /usr/local/bin/dnsproxy
    rm -rf /tmp/dnsproxy.tar.gz /tmp/linux-amd64
fi

echo "✔️  Утилиты tun2socks, gost и dnsproxy готовы."

# 4. Настройка изолированного DNS для namespace bunker
sudo mkdir -p /etc/netns/bunker
sudo tee /etc/netns/bunker/resolv.conf >/dev/null <<'EOF'
nameserver 127.0.0.1
options use-vc
EOF

# 5. Скрипт остановки бункера (/usr/local/bin/bunker-down.sh)
sudo tee /usr/local/bin/bunker-down.sh >/dev/null <<'EOF'
#!/bin/bash
NS="bunker"
pkill -f "tun2socks -device tun0" 2>/dev/null || true
pkill -f "gost -L" 2>/dev/null || true
pkill -f "dnsproxy -l 127.0.0.1" 2>/dev/null || true
ip netns del $NS 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
EOF
sudo chmod +x /usr/local/bin/bunker-down.sh

# 6. Скрипт запуска бункера (/usr/local/bin/bunker-up.sh)
sudo tee /usr/local/bin/bunker-up.sh >/dev/null <<EOF
#!/bin/bash
set -e

NS="bunker"
PROXY_HOST="${PROXY_HOST}"
GOST_UPSTREAM="${GOST_UPSTREAM}"

/usr/local/bin/bunker-down.sh

# Определяем IP прокси-сервера
PROXY_IP=\$(getent ahostsv4 "\$PROXY_HOST" | awk '{print \$1; exit}')
if [ -z "\$PROXY_IP" ]; then
    PROXY_IP="\$PROXY_HOST"
fi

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

# 2. Настраиваем NAT и доступ к прокси через хост
sysctl -w net.ipv4.ip_forward=1 >/dev/null
DEFAULT_IF=\$(ip route show default | awk '/default/ {print \$5; exit}')
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -o "\$DEFAULT_IF" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -o "\$DEFAULT_IF" -j MASQUERADE
iptables -C FORWARD -i veth-host -o "\$DEFAULT_IF" -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -i veth-host -o "\$DEFAULT_IF" -j ACCEPT
iptables -C FORWARD -i "\$DEFAULT_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -i "\$DEFAULT_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT

# Маршрут до IP прокси внутри бункера
ip netns exec \$NS ip route add "\$PROXY_IP/32" via 10.200.1.1 dev veth-bunker

# Локальный SOCKS5-мост внутри бункера -> внешний прокси
ip netns exec \$NS /usr/local/bin/gost -L "socks5://127.0.0.1:1080" -F "\$GOST_UPSTREAM" >/dev/null 2>&1 &
sleep 0.5

# Полноценный UDP+TCP DNS для Node.js / Shopify CLI / Ruby
ip netns exec \$NS /usr/local/bin/dnsproxy -l 127.0.0.1 -p 53 -u tcp://8.8.8.8:53 -u tcp://1.1.1.1:53 >/dev/null 2>&1 &

# Проброс локальных Docker-сервисов с хоста внутрь бункера (PostgreSQL 5433, Redis 6380, Mailcatcher 1026 & 1081)
for PORT in 5433 6380 1026 1081; do
    /usr/local/bin/gost -L "tcp://10.200.1.1:\${PORT}/127.0.0.1:\${PORT}" >/dev/null 2>&1 &
    ip netns exec \$NS /usr/local/bin/gost -L "tcp://127.0.0.1:\${PORT}/10.200.1.1:\${PORT}" >/dev/null 2>&1 &
done

# 3. Запускаем tun2socks и переводим весь трафик бункера в tun0
ip netns exec \$NS ip tuntap add mode tun dev tun0
ip netns exec \$NS ip addr add 198.18.0.1/15 dev tun0
ip netns exec \$NS ip link set dev tun0 up
ip netns exec \$NS /usr/local/bin/tun2socks -device tun0 -proxy socks5://127.0.0.1:1080 -loglevel silent >/dev/null 2>&1 &
sleep 0.5

ip netns exec \$NS ip route add default dev tun0
EOF
sudo chmod +x /usr/local/bin/bunker-up.sh

# 7. Правила UFW для моста и локальных портов Docker
if command -v ufw >/dev/null 2>&1; then
    sudo ufw allow in on veth-host to any port 53 >/dev/null 2>&1 || true
    for PORT in 5433 6380 1026 1081; do
        sudo ufw allow in on veth-host to any port "$PORT" proto tcp >/dev/null 2>&1 || true
    done
fi

# 8. Разрешение запуска бункера без ввода пароля sudo
sudo tee /etc/sudoers.d/bunker-proxy >/dev/null <<EOF
$REAL_USER ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/sbin/ip netns exec bunker *
EOF
sudo chmod 0440 /etc/sudoers.d/bunker-proxy

# 9. Перехватчики ссылок (/usr/local/bin/bunker-browser и /usr/local/bunker-bin/xdg-open)
sudo tee /usr/local/bin/bunker-browser >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="${REAL_HOME}/.chrome-bunker" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bin/bunker-browser

sudo mkdir -p /usr/local/bunker-bin
sudo tee /usr/local/bunker-bin/xdg-open >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="${REAL_HOME}/.chrome-bunker" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bunker-bin/xdg-open

# 10. Настройка визуальных тем, mise (для Ruby LSP), BROWSER и PNG-иконок со щитом
python3 - "$REAL_HOME" <<'PYEOF'
import json, os, re, glob, shutil, struct, zlib

real_home = os.sys.argv[1]

# --- 10.1 Настройка профиля VS Code (Bunker) ---
vscode_dir = os.path.join(real_home, ".vscode-bunker", "User")
os.makedirs(vscode_dir, exist_ok=True)
vscode_settings = os.path.join(vscode_dir, "settings.json")

data = {}
if os.path.exists(vscode_settings):
    try:
        with open(vscode_settings, "r", encoding="utf-8") as f:
            clean = re.sub(r"//.*", "", f.read())
            clean = re.sub(r",\s*([}\]])", r"\1", clean)
            data = json.loads(clean)
    except Exception:
        data = {}

data["window.title"] = "🛡️ [BUNKER] ${dirty}${activeEditorShort}${separator}${rootName}"
colors = data.get("workbench.colorCustomizations", {})
colors.update({
    "titleBar.activeBackground": "#7f1d1d",
    "titleBar.activeForeground": "#ffffff",
    "titleBar.inactiveBackground": "#450a0a",
    "titleBar.inactiveForeground": "#fca5a5",
    "statusBar.background": "#7f1d1d",
    "statusBar.foreground": "#ffffff",
    "activityBar.border": "#ef4444"
})
data["workbench.colorCustomizations"] = colors

# Поиск mise для Ruby LSP
mise_bin = shutil.which("mise") or os.path.join(real_home, ".local", "bin", "mise")
if not os.path.exists(mise_bin):
    for p in ["/usr/local/bin/mise", "/usr/bin/mise", os.path.join(real_home, ".local", "share", "mise", "bin", "mise")]:
        if os.path.exists(p):
            mise_bin = p
            break

if os.path.exists(mise_bin):
    data["rubyLsp.rubyVersionManager"] = {
        "identifier": "mise",
        "miseExecutablePath": mise_bin
    }

# Проброс /usr/local/bunker-bin, mise shims и BROWSER в терминал VS Code (Bunker)
env = data.setdefault("terminal.integrated.env.linux", {})
env["BROWSER"] = "/usr/local/bin/bunker-browser"
mise_shims = os.path.join(real_home, ".local", "share", "mise", "shims")
cur_path = env.get("PATH", "${env:PATH}")
prefix_parts = ["/usr/local/bunker-bin"]
if os.path.isdir(mise_shims):
    prefix_parts.append(mise_shims)
for p in reversed(prefix_parts):
    if p not in cur_path:
        cur_path = f"{p}:{cur_path}"
env["PATH"] = cur_path

with open(vscode_settings, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=4, ensure_ascii=False)

# --- 10.2 Настройка профиля Chrome (Bunker) ---
chrome_pref_dir = os.path.join(real_home, ".chrome-bunker", "Default")
os.makedirs(chrome_pref_dir, exist_ok=True)
chrome_pref = os.path.join(chrome_pref_dir, "Preferences")

cdata = {}
if os.path.exists(chrome_pref):
    try:
        with open(chrome_pref, "r", encoding="utf-8") as f:
            cdata = json.load(f)
    except Exception:
        cdata = {}

cdata.setdefault("profile", {})["name"] = "🛡️ BUNKER"
cdata.setdefault("browser", {}).setdefault("theme", {})["user_color2"] = -8446691

with open(chrome_pref, "w", encoding="utf-8") as f:
    json.dump(cdata, f, indent=2, ensure_ascii=False)

# --- 10.3 Генерация PNG-иконок 128x128 со щитом ---
icons_dir = os.path.join(real_home, ".local", "share", "icons", "hicolor", "128x128", "apps")
os.makedirs(icons_dir, exist_ok=True)

def find_icon(names):
    for name in names:
        for base in ["/usr/share/icons", "/usr/share/pixmaps"]:
            matches = glob.glob(f"{base}/**/{name}*.png", recursive=True)
            matches.sort(key=lambda x: ("128" in x, "256" in x, len(x)), reverse=True)
            if matches:
                return matches[0]
    return ""

def make_png_badge(src_png, out_png, base_rgb):
    try:
        from PIL import Image, ImageDraw
        canvas = Image.new("RGBA", (128, 128), (0, 0, 0, 0))
        if src_png and os.path.exists(src_png):
            icon = Image.open(src_png).convert("RGBA").resize((104, 104), Image.LANCZOS)
            canvas.paste(icon, (12, 12), icon)
        else:
            draw_bg = ImageDraw.Draw(canvas)
            draw_bg.ellipse((10, 10, 118, 118), fill=base_rgb + (255,))
        draw = ImageDraw.Draw(canvas)
        draw.ellipse((4, 4, 124, 124), outline=(220, 38, 38, 255), width=6)
        shield = [(98, 72), (120, 80), (120, 98), (109, 112), (98, 122), (87, 112), (76, 98), (76, 80)]
        draw.polygon(shield, fill=(153, 27, 27, 255), outline=(255, 255, 255, 255))
        draw.line([(90, 97), (96, 104), (108, 90)], fill=(255, 255, 255, 255), width=4)
        canvas.save(out_png, "PNG")
    except Exception:
        w, h = 128, 128
        raw_rows = []
        for y in range(h):
            row = bytearray([0])
            for x in range(w):
                dx, dy = x - 64, y - 64
                dist = (dx*dx + dy*dy) ** 0.5
                if 76 <= x <= 120 and 72 <= y <= 122:
                    row.extend([153, 27, 27, 255])
                elif 56 <= dist <= 62:
                    row.extend([220, 38, 38, 255])
                elif dist < 56:
                    row.extend([base_rgb[0], base_rgb[1], base_rgb[2], 255])
                else:
                    row.extend([0, 0, 0, 0])
            raw_rows.append(bytes(row))
        raw_data = b"".join(raw_rows)
        def chunk(tag, data_bytes):
            return struct.pack("!I", len(data_bytes)) + tag + data_bytes + struct.pack("!I", zlib.crc32(tag + data_bytes) & 0xffffffff)
        png_header = bytes([137, 80, 78, 71, 13, 10, 26, 10])
        ihdr = chunk(b"IHDR", struct.pack("!IIBBBBB", w, h, 8, 6, 0, 0, 0))
        idat = chunk(b"IDAT", zlib.compress(raw_data))
        iend = chunk(b"IEND", b"")
        with open(out_png, "wb") as f:
            f.write(png_header + ihdr + idat + iend)

make_png_badge(find_icon(["google-chrome", "chrome"]), os.path.join(icons_dir, "chrome-bunker.png"), (234, 67, 53))
make_png_badge(find_icon(["visual-studio-code", "vscode", "code"]), os.path.join(icons_dir, "vscode-bunker.png"), (0, 122, 204))
PYEOF

sudo chown -R "$REAL_USER:$REAL_USER" "$REAL_HOME/.vscode-bunker" "$REAL_HOME/.chrome-bunker" "$REAL_HOME/.local/share/icons"

# 11. Создание ярлыков приложений Zorin OS
APPS_DIR="$REAL_HOME/.local/share/applications"
mkdir -p "$APPS_DIR"

cat > "$APPS_DIR/chrome-bunker.desktop" <<EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Изолированный Chrome через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u $REAL_USER DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS google-chrome --user-data-dir=$REAL_HOME/.chrome-bunker --no-first-run"
Icon=$REAL_HOME/.local/share/icons/hicolor/128x128/apps/chrome-bunker.png
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

cat > "$APPS_DIR/vscode-bunker.desktop" <<EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Изолированный VS Code через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u $REAL_USER DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS env PATH=/usr/local/bunker-bin:$REAL_HOME/.local/share/mise/shims:\$PATH BROWSER=/usr/local/bin/bunker-browser code --user-data-dir=$REAL_HOME/.vscode-bunker"
Icon=$REAL_HOME/.local/share/icons/hicolor/128x128/apps/vscode-bunker.png
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

cat > "$APPS_DIR/bunker-stop.desktop" <<EOF
[Desktop Entry]
Name=Stop Bunker Proxy
Comment=Остановить изолированный сетевой бункер
Exec=sudo /usr/local/bin/bunker-down.sh
Icon=process-stop
Terminal=false
Type=Application
Categories=System;Network;
EOF

chmod +x "$APPS_DIR/chrome-bunker.desktop" "$APPS_DIR/vscode-bunker.desktop" "$APPS_DIR/bunker-stop.desktop"
update-desktop-database "$APPS_DIR" 2>/dev/null || true
gtk-update-icon-cache -f -t "$REAL_HOME/.local/share/icons/hicolor" 2>/dev/null || true

echo "🔄 Запускаем бункер и проверяем связь через прокси и локальные порты..."
sudo /usr/local/bin/bunker-up.sh
sleep 1

EXT_IP=$(sudo ip netns exec bunker curl -s -m 8 https://api.ipify.org || true)
if [ -n "$EXT_IP" ]; then
    echo "✅ Успех! Бункер работает. Внешний IP внутри бункера: $EXT_IP"
else
    echo "⚠️  Не удалось получить внешний IP через api.ipify.org (проверьте данные прокси)."
fi

for PORT in 5433 6380 1026 1081; do
    if sudo ip netns exec bunker nc -zv -w 1 127.0.0.1 "$PORT" >/dev/null 2>&1; then
        echo "✔️  Локальный порт $PORT доступен внутри бункера."
    else
        echo "ℹ️  Локальный порт $PORT сейчас не активен на хосте (заработает автоматически после старта Docker-контейнера)."
    fi
done
