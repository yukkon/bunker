#!/bin/bash
set -e

echo "====================================================="
echo "🛡️  Установка изолированного сетевого бункера (v26)"
echo "====================================================="
echo ""

# 1. Запрос данных прокси одной строкой
read -p "Введите прокси в формате HOST:PORT:USER:PASS: " PROXY_RAW
IFS=':' read -r PROXY_HOST PROXY_PORT PROXY_USER PROXY_PASS <<< "$PROXY_RAW"

if [ -z "$PROXY_HOST" ] || [ -z "$PROXY_PORT" ] || [ -z "$PROXY_USER" ] || [ -z "$PROXY_PASS" ]; then
    echo "❌ Ошибка: неверный формат! Ожидается HOST:PORT:USER:PASS"
    exit 1
fi

REAL_USER=${SUDO_USER:-$USER}
REAL_HOME=$(eval echo "~$REAL_USER")

echo ""
echo "⏳ Проверка и установка зависимостей..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl wget jq netcat-openbsd iproute2 iptables ufw python3 python3-pil >/dev/null 2>&1 || true

# 2. Установка gost (если отсутствует)
if [ ! -x /usr/local/bin/gost ]; then
    echo "⬇️  Скачивание gost..."
    GOST_VER="2.11.5"
    wget -q "https://github.com/ginuerzh/gost/releases/download/v${GOST_VER}/gost-linux-amd64-${GOST_VER}.gz" -O /tmp/gost.gz
    gunzip -f /tmp/gost.gz
    sudo mv /tmp/gost /usr/local/bin/gost
    sudo chmod +x /usr/local/bin/gost
fi

# 3. Установка tun2socks (если отсутствует)
if [ ! -x /usr/local/bin/tun2socks ]; then
    echo "⬇️  Скачивание tun2socks..."
    T2S_VER="v2.5.2"
    wget -q "https://github.com/xjasonlyu/tun2socks/releases/download/${T2S_VER}/tun2socks-linux-amd64.zip" -O /tmp/tun2socks.zip
    python3 -c 'import zipfile; zipfile.ZipFile("/tmp/tun2socks.zip").extractall("/tmp/t2s")'
    sudo mv /tmp/t2s/tun2socks-linux-amd64 /usr/local/bin/tun2socks
    sudo chmod +x /usr/local/bin/tun2socks
    rm -rf /tmp/tun2socks.zip /tmp/t2s
fi

# 4. Установка dnsproxy для полноценного UDP+TCP DNS (Node.js / Shopify CLI / Ruby)
if [ ! -x /usr/local/bin/dnsproxy ]; then
    echo "⬇️  Скачивание dnsproxy..."
    DNS_VER="v0.73.3"
    wget -q "https://github.com/AdguardTeam/dnsproxy/releases/download/${DNS_VER}/dnsproxy-linux-amd64-${DNS_VER}.tar.gz" -O /tmp/dnsproxy.tar.gz
    tar -xzf /tmp/dnsproxy.tar.gz -C /tmp
    sudo mv /tmp/linux-amd64/dnsproxy /usr/local/bin/dnsproxy
    sudo chmod +x /usr/local/bin/dnsproxy
    rm -rf /tmp/dnsproxy.tar.gz /tmp/linux-amd64
fi

# 5. Настройка DNS для пространства имен bunker
sudo mkdir -p /etc/netns/bunker
sudo tee /etc/netns/bunker/resolv.conf >/dev/null <<'EOF'
nameserver 127.0.0.1
EOF

# 6. Создание скрипта остановки бункера /usr/local/bin/bunker-down.sh
sudo tee /usr/local/bin/bunker-down.sh >/dev/null <<'EOF'
#!/bin/bash
NS="bunker"
pkill -f "tun2socks.*tun0" >/dev/null 2>&1 || true
pkill -f "gost.*10.200.1.1" >/dev/null 2>&1 || true
pkill -f "dnsproxy.*127.0.0.1" >/dev/null 2>&1 || true
ip netns delete $NS >/dev/null 2>&1 || true
ip link delete veth-host >/dev/null 2>&1 || true
echo "🛑 Бункер остановлен."
EOF
sudo chmod +x /usr/local/bin/bunker-down.sh

# 7. Создание скрипта запуска бункера /usr/local/bin/bunker-up.sh
sudo tee /usr/local/bin/bunker-up.sh >/dev/null <<EOF
#!/bin/bash
set -e
NS="bunker"
PROXY_HOST="${PROXY_HOST}"
PROXY_PORT="${PROXY_PORT}"
PROXY_USER="${PROXY_USER}"
PROXY_PASS="${PROXY_PASS}"

/usr/local/bin/bunker-down.sh >/dev/null 2>&1 || true

# Создаем network namespace и виртуальную пару veth
ip netns add \$NS
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns \$NS

# Настройка хоста
ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

# Настройка бункера + отключение IPv6 (чтобы localhost всегда шел в 127.0.0.1)
ip netns exec \$NS ip link set lo up
ip netns exec \$NS sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
ip netns exec \$NS sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1
ip netns exec \$NS ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec \$NS ip link set veth-bunker up

# Включаем форвардинг и NAT только до IP прокси
sysctl -w net.ipv4.ip_forward=1 >/dev/null
DEFAULT_IF=\$(ip route show default | awk '/default/ {print \$5; exit}')
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -d \$PROXY_HOST -o \$DEFAULT_IF -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -d \$PROXY_HOST -o \$DEFAULT_IF -j MASQUERADE

# Разрешаем локальный проброс портов Docker в UFW
for PORT in 5433 6380 1026 1081; do
    ufw allow in on veth-host to any port \$PORT proto tcp >/dev/null 2>&1 || true
done

# Локальный SOCKS5-мост внутри бункера -> внешний HTTP/HTTPS прокси
ip netns exec \$NS /usr/local/bin/gost -L "socks5://127.0.0.1:1080" -F "http://\${PROXY_USER}:\${PROXY_PASS}@\${PROXY_HOST}:\${PROXY_PORT}" >/dev/null 2>&1 &

# Проброс локальных Docker-сервисов с хоста внутрь бункера (PostgreSQL 5433, Redis 6380, Mailcatcher 1026/1081)
for PORT in 5433 6380 1026 1081; do
    /usr/local/bin/gost -L "tcp://10.200.1.1:\${PORT}/127.0.0.1:\${PORT}" >/dev/null 2>&1 &
    ip netns exec \$NS /usr/local/bin/gost -L "tcp://127.0.0.1:\${PORT}/10.200.1.1:\${PORT}" >/dev/null 2>&1 &
done

# Полноценный UDP+TCP DNS для Node.js / Shopify CLI / Ruby
ip netns exec \$NS /usr/local/bin/dnsproxy -l 127.0.0.1 -p 53 -u tcp://8.8.8.8:53 -u tcp://1.1.1.1:53 >/dev/null 2>&1 &

# Запускаем tun2socks
ip netns exec \$NS ip tuntap add mode tun dev tun0
ip netns exec \$NS ip addr add 198.18.0.1/15 dev tun0
ip netns exec \$NS ip link set dev tun0 up
ip netns exec \$NS /usr/local/bin/tun2socks -device tun0 -proxy socks5://127.0.0.1:1080 >/dev/null 2>&1 &

sleep 1

# Маршрутизация: весь трафик в tun0, узкий маршрут до прокси через veth-bunker
ip netns exec \$NS ip route add \$PROXY_HOST via 10.200.1.1 dev veth-bunker
ip netns exec \$NS ip route add default dev tun0

echo "🛡️  Бункер запущен (Прокси: \$PROXY_HOST)"
EOF
sudo chmod +x /usr/local/bin/bunker-up.sh

# 8. Перехватчик ссылок xdg-open и bunker-browser для открытия URL строго в Chrome (Bunker)
sudo mkdir -p /usr/local/bunker-bin
sudo tee /usr/local/bunker-bin/xdg-open >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="${REAL_HOME}/.chrome-bunker" --load-extension="${REAL_HOME}/.chrome-bunker-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bunker-bin/xdg-open

sudo tee /usr/local/bin/bunker-browser >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="${REAL_HOME}/.chrome-bunker" --load-extension="${REAL_HOME}/.chrome-bunker-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bin/bunker-browser

# 9. Настройка sudoers без пароля для запуска/остановки бункера
sudo tee /etc/sudoers.d/bunker >/dev/null <<EOF
${REAL_USER} ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/bin/ip netns exec bunker *
EOF
sudo chmod 0440 /etc/sudoers.d/bunker

# 10. Настройка визуальной маркировки VS Code (Bunker), Ruby LSP (mise), темы Chrome (#7F1D1D) и иконок
sudo -u "$REAL_USER" python3 - <<PYEOF
import json, os, re, shutil, glob, struct, zlib

home = os.path.expanduser("~")

# --- A. Генерация распакованной бордовой темы #7F1D1D для Chrome (Bunker) ---
def hex_to_rgb(h):
    h = h.lstrip("#")
    return list(int(h[i:i+2], 16) for i in (0, 2, 4))

theme_dir = os.path.join(home, ".chrome-bunker-theme")
os.makedirs(theme_dir, exist_ok=True)
manifest = {
    "manifest_version": 3,
    "version": "1.0",
    "name": "Bunker Red Theme",
    "theme": {
        "colors": {
            "frame": hex_to_rgb("#7F1D1D"),
            "frame_inactive": hex_to_rgb("#450A0A"),
            "toolbar": hex_to_rgb("#991B1B"),
            "tab_text": hex_to_rgb("#FFFFFF"),
            "tab_background_text": hex_to_rgb("#FCA5A5"),
            "bookmark_text": hex_to_rgb("#FFFFFF"),
            "ntp_background": hex_to_rgb("#18181B"),
            "ntp_text": hex_to_rgb("#FFFFFF")
        }
    }
}
with open(os.path.join(theme_dir, "manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)

# --- B. Настройка профиля Chrome (Bunker) ---
chrome_pref = os.path.join(home, ".chrome-bunker", "Default", "Preferences")
os.makedirs(os.path.dirname(chrome_pref), exist_ok=True)
try:
    with open(chrome_pref, "r", encoding="utf-8") as f:
        c_data = json.load(f)
except Exception:
    c_data = {}
c_data.setdefault("profile", {})["name"] = "🛡️ BUNKER"
with open(chrome_pref, "w", encoding="utf-8") as f:
    json.dump(c_data, f, indent=2, ensure_ascii=False)

# --- C. Настройка профиля VS Code (Bunker) + Ruby LSP (mise) + перехват ссылок ---
vscode_settings = os.path.join(home, ".vscode-bunker", "User", "settings.json")
os.makedirs(os.path.dirname(vscode_settings), exist_ok=True)
try:
    with open(vscode_settings, "r", encoding="utf-8") as f:
        clean = re.sub(r"//.*", "", f.read())
        clean = re.sub(r",\s*([}\]])", r"\1", clean)
        v_data = json.loads(clean)
except Exception:
    v_data = {}

v_data["window.title"] = "🛡️ [BUNKER] \${dirty}\${activeEditorShort}\${separator}\${rootName}"
colors = v_data.get("workbench.colorCustomizations", {})
colors.update({
    "titleBar.activeBackground": "#7f1d1d",
    "titleBar.activeForeground": "#ffffff",
    "titleBar.inactiveBackground": "#450a0a",
    "titleBar.inactiveForeground": "#fca5a5",
    "statusBar.background": "#7f1d1d",
    "statusBar.foreground": "#ffffff",
    "activityBar.border": "#ef4444"
})
v_data["workbench.colorCustomizations"] = colors

# Поиск mise для Ruby LSP
mise_bin = shutil.which("mise") or os.path.join(home, ".local/bin/mise")
if not os.path.exists(mise_bin):
    for p in ["/usr/local/bin/mise", "/usr/bin/mise", os.path.join(home, ".local/share/mise/bin/mise")]:
        if os.path.exists(p):
            mise_bin = p
            break
if os.path.exists(mise_bin):
    v_data["rubyLsp.rubyVersionManager"] = {
        "identifier": "mise",
        "miseExecutablePath": mise_bin
    }

env = v_data.setdefault("terminal.integrated.env.linux", {})
env["BROWSER"] = "/usr/local/bin/bunker-browser"
mise_shims = os.path.join(home, ".local/share/mise/shims")
env["PATH"] = f"/usr/local/bunker-bin:{mise_shims}:\${{env:PATH}}"
v_data["terminal.integrated.env.linux"] = env

with open(vscode_settings, "w", encoding="utf-8") as f:
    json.dump(v_data, f, indent=4, ensure_ascii=False)

# --- D. Генерация PNG-иконок со щитом для меню Zorin OS ---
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

def make_shield_png(src_path, out_path, fallback_rgb):
    try:
        from PIL import Image, ImageDraw
        size = 128
        canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
        if src_path and os.path.exists(src_path):
            icon = Image.open(src_path).convert("RGBA").resize((104, 104), Image.LANCZOS)
            canvas.paste(icon, (12, 12), icon)
        else:
            d0 = ImageDraw.Draw(canvas)
            d0.ellipse([12, 12, 116, 116], fill=fallback_rgb + (255,))
        draw = ImageDraw.Draw(canvas)
        draw.ellipse([4, 4, 123, 123], outline=(220, 38, 38, 255), width=6)
        shield = [(98, 72), (120, 80), (120, 98), (98, 122), (76, 98), (76, 80)]
        draw.polygon(shield, fill=(153, 27, 27, 255), outline=(255, 255, 255, 255))
        draw.line([(89, 97), (96, 104), (108, 90)], fill=(255, 255, 255, 255), width=4)
        canvas.save(out_path, "PNG")
    except Exception:
        w, h = 128, 128
        raw = bytearray()
        for y in range(h):
            raw.append(0)
            for x in range(w):
                dx, dy = x - 64, y - 64
                dist = (dx*dx + dy*dy) ** 0.5
                if 56 <= dist <= 62:
                    raw.extend([220, 38, 38, 255])
                elif dist < 56:
                    raw.extend(list(fallback_rgb) + [255])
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

make_shield_png(find_icon(["google-chrome", "chrome"]), os.path.join(icons_dir, "chrome-bunker.png"), (234, 67, 53))
make_shield_png(find_icon(["visual-studio-code", "vscode", "code"]), os.path.join(icons_dir, "vscode-bunker.png"), (0, 122, 204))
PYEOF

# 11. Создание ярлыков приложений в меню Zorin OS
APPS_DIR="${REAL_HOME}/.local/share/applications"
sudo -u "$REAL_USER" mkdir -p "$APPS_DIR"

sudo -u "$REAL_USER" tee "${APPS_DIR}/chrome-bunker.desktop" >/dev/null <<EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Изолированный Chrome через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${REAL_USER} DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS google-chrome --user-data-dir=${REAL_HOME}/.chrome-bunker --load-extension=${REAL_HOME}/.chrome-bunker-theme --no-first-run"
Icon=${REAL_HOME}/.local/share/icons/hicolor/128x128/apps/chrome-bunker.png
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

sudo -u "$REAL_USER" tee "${APPS_DIR}/vscode-bunker.desktop" >/dev/null <<EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Изолированный VS Code через прокси
Exec=bash -c "ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${REAL_USER} env DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS BROWSER=/usr/local/bin/bunker-browser PATH=/usr/local/bunker-bin:${REAL_HOME}/.local/share/mise/shims:\$PATH code --user-data-dir=${REAL_HOME}/.vscode-bunker --no-sandbox"
Icon=${REAL_HOME}/.local/share/icons/hicolor/128x128/apps/vscode-bunker.png
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

sudo -u "$REAL_USER" tee "${APPS_DIR}/bunker-stop.desktop" >/dev/null <<EOF
[Desktop Entry]
Name=Stop Bunker Proxy
Comment=Остановить изолированную сеть бункера
Exec=sudo /usr/local/bin/bunker-down.sh
Icon=process-stop
Terminal=false
Type=Application
Categories=System;
EOF

sudo -u "$REAL_USER" update-desktop-database "$APPS_DIR" 2>/dev/null || true
sudo -u "$REAL_USER" gtk-update-icon-cache -f -t "${REAL_HOME}/.local/share/icons/hicolor" 2>/dev/null || true

# 12. Запуск и самопроверка
echo ""
echo "🚀 Запуск и проверка бункера..."
sudo /usr/local/bin/bunker-up.sh

EXT_IP=$(sudo ip netns exec bunker curl -s -m 8 https://api.ipify.org || echo "Ошибка")
echo "🌍 Внешний IP внутри бункера: $EXT_IP (Ожидается: $PROXY_HOST)"

for SVC in "5433:PostgreSQL" "6380:Redis" "1026:Mailcatcher-SMTP" "1081:Mailcatcher-Web"; do
    P="${SVC%%:*}"
    N="${SVC##*:}"
    if sudo ip netns exec bunker nc -zv -w 2 127.0.0.1 "$P" >/dev/null 2>&1; then
        echo "✅ Локальный сервис $N (127.0.0.1:$P) доступен из бункера"
    else
        echo "ℹ️  Порт $P ($N) сейчас не слушается на хосте (запустите Docker-контейнер)"
    fi
done

echo ""
echo "====================================================="
echo "🎉 Установка install-bunker-v26.sh полностью завершена!"
echo "====================================================="
