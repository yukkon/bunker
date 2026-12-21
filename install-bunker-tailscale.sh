#!/bin/bash
# ==============================================================================
# Установщик изолированного сетевого бункера (Network Namespace) на базе Tailscale
# Включает:
# - Отдельный демон tailscaled внутри пространства bunker (не конфликтует с хостом)
# - Маршрутизация всего трафика и DNS (100.100.100.100) через Exit Node (WireGuard)
# - Отключение IPv6 внутри бункера (чтобы localhost всегда резолвился в 127.0.0.1)
# - Проброс локальных портов Docker с хоста (PostgreSQL 5433, Redis 6380, Mailcatcher 1026/1081)
# - Визуальная маркировка: красная тема (#7F1D1D) и заголовок [BUNKER] в Chrome и VS Code
# - Генерация PNG-иконок со щитом для меню Zorin OS / Ubuntu
# - Перехватчик ссылок (/usr/local/bunker-bin/xdg-open) и утилита запуска bunker-run
# ==============================================================================

set -e

REAL_USER=${SUDO_USER:-$USER}
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

if [ "$REAL_USER" = "root" ] || [ -z "$REAL_HOME" ]; then
  echo "❌ Запустите скрипт от обычного пользователя (без sudo перед командой; скрипт сам запросит пароль)."
  exit 1
fi

echo "======================================================================"
echo "🛡️  Установка изолированного бункера на базе Tailscale Exit Node"
echo "======================================================================"
echo ""
read -p "Введите Tailscale IP или имя вашего Exit Node (например, 100.85.10.20 или vps-eu): " EXIT_NODE
EXIT_NODE=$(echo "$EXIT_NODE" | xargs)

if [ -z "$EXIT_NODE" ]; then
  echo "❌ Адрес Exit Node не может быть пустым."
  exit 1
fi

read -p "Введите Auth Key (tskey-auth-...) для автоматического входа или оставьте пустым для входа по ссылке: " AUTH_KEY
AUTH_KEY=$(echo "$AUTH_KEY" | xargs)

echo ""
echo "📦 Проверка и установка зависимостей (tailscale, gost, python3, curl, netcat)..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl wget ca-certificates netcat-openbsd iproute2 iptables python3

# 1. Установка Tailscale (если не установлен)
if ! command -v tailscale >/dev/null 2>&1 || ! command -v tailscaled >/dev/null 2>&1; then
  echo "⬇️  Установка официального пакета Tailscale..."
  curl -fsSL https://tailscale.com/install.sh | sh
fi

# 2. Установка gost (для проброса локальных портов Docker с хоста в бункер)
if [ ! -x /usr/local/bin/gost ]; then
  echo "⬇️  Установка gost для локальных портов Docker..."
  GOST_VER="2.12.0"
  wget -q "https://github.com/ginuerzh/gost/releases/download/v${GOST_VER}/gost_${GOST_VER}_linux_amd64.tar.gz" -O /tmp/gost.tar.gz
  tar -xzf /tmp/gost.tar.gz -C /tmp
  sudo mv /tmp/gost /usr/local/bin/gost
  sudo chmod +x /usr/local/bin/gost
  rm -f /tmp/gost.tar.gz
fi

# 3. Сохранение конфигурации бункера
sudo mkdir -p /etc/bunker /var/lib/tailscale-bunker /var/run/tailscale-bunker
sudo tee /etc/bunker/tailscale.conf >/dev/null <<EOF
EXIT_NODE="$EXIT_NODE"
AUTH_KEY="$AUTH_KEY"
EOF
sudo chmod 600 /etc/bunker/tailscale.conf

# 4. Настройка DNS специально для пространства bunker (/etc/netns/bunker/resolv.conf)
# Tailscale MagicDNS внутри пространства будет слушать 100.100.100.100
sudo mkdir -p /etc/netns/bunker
sudo tee /etc/netns/bunker/resolv.conf >/dev/null <<EOF
nameserver 100.100.100.100
EOF

# 5. Скрипт остановки бункера (/usr/local/bin/bunker-down.sh)
sudo tee /usr/local/bin/bunker-down.sh >/dev/null <<'EOF'
#!/bin/bash
NS="bunker"

# Останавливаем процессы внутри бункера и мосты gost
if ip netns list | grep -q "^${NS}"; then
  ip netns pids "$NS" 2>/dev/null | xargs -r kill -9 2>/dev/null || true
  ip netns del "$NS" 2>/dev/null || true
fi

pkill -f "gost -L tcp://10.200.1.1:" 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
rm -f /var/run/tailscale-bunker/tailscaled.sock
EOF
sudo chmod +x /usr/local/bin/bunker-down.sh

# 6. Скрипт запуска бункера (/usr/local/bin/bunker-up.sh)
sudo tee /usr/local/bin/bunker-up.sh >/dev/null <<'EOF'
#!/bin/bash
set -e
NS="bunker"
source /etc/bunker/tailscale.conf

# Очищаем предыдущее состояние, если было
/usr/local/bin/bunker-down.sh

# Создаем изолированное сетевое пространство имен
ip netns add "$NS"

# Поднимаем loopback и отключаем IPv6 внутри бункера (чтобы localhost -> 127.0.0.1)
ip netns exec "$NS" ip link set lo up
ip netns exec "$NS" sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
ip netns exec "$NS" sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1

# Создаем виртуальную пару кабелей veth-host <-> veth-bunker
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns "$NS"

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec "$NS" ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec "$NS" ip link set veth-bunker up
ip netns exec "$NS" ip route add default via 10.200.1.1

# Включаем NAT на хосте только для трафика из 10.200.1.0/24 (чтобы tailscaled мог связаться с координатором и Exit Node)
sysctl -w net.ipv4.ip_forward=1 >/dev/null
DEFAULT_IF=$(ip route show default | awk '/default/ {print $5; exit}')
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 -o "$DEFAULT_IF" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -s 10.200.1.0/24 -o "$DEFAULT_IF" -j MASQUERADE
iptables -C FORWARD -i veth-host -o "$DEFAULT_IF" -j ACCEPT 2>/dev/null || \
  iptables -A FORWARD -i veth-host -o "$DEFAULT_IF" -j ACCEPT
iptables -C FORWARD -i "$DEFAULT_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
  iptables -A FORWARD -i "$DEFAULT_IF" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT

# Разрешаем маршрутизацию для veth-host в UFW (если UFW активен)
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow in on veth-host >/dev/null 2>&1 || true
  ufw route allow in on veth-host out on "$DEFAULT_IF" >/dev/null 2>&1 || true
fi

# Проброс локальных портов Docker с хоста внутрь бункера (PostgreSQL 5433, Redis 6380, Mailcatcher 1026/1081)
for PORT in 5433 6380 1026 1081; do
  /usr/local/bin/gost -L "tcp://10.200.1.1:${PORT}/127.0.0.1:${PORT}" >/dev/null 2>&1 &
  ip netns exec "$NS" /usr/local/bin/gost -L "tcp://127.0.0.1:${PORT}/10.200.1.1:${PORT}" >/dev/null 2>&1 &
done

# Запускаем изолированный демон tailscaled внутри пространства bunker
mkdir -p /var/lib/tailscale-bunker /var/run/tailscale-bunker
ip netns exec "$NS" tailscaled \
  --state=/var/lib/tailscale-bunker/tailscaled.state \
  --socket=/var/run/tailscale-bunker/tailscaled.sock \
  --tun=tailscale0 >/var/log/tailscale-bunker.log 2>&1 &

# Ждем появления сокета tailscaled
for i in $(seq 1 20); do
  [ -S /var/run/tailscale-bunker/tailscaled.sock ] && break
  sleep 0.3
done

# Подключаемся к сети Tailscale через Exit Node
TS_ARGS=(
  --socket=/var/run/tailscale-bunker/tailscaled.sock
  up
  --exit-node="$EXIT_NODE"
  --exit-node-allow-lan-access=false
  --accept-dns=true
  --hostname="$(hostname)-bunker"
)

if [ -n "$AUTH_KEY" ]; then
  TS_ARGS+=(--auth-key="$AUTH_KEY")
fi

ip netns exec "$NS" tailscale "${TS_ARGS[@]}"
EOF
sudo chmod +x /usr/local/bin/bunker-up.sh

# 7. Права sudo без пароля для запуска/остановки бункера и выполнения команд в нем
sudo tee /etc/sudoers.d/bunker-nopasswd >/dev/null <<EOF
$REAL_USER ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/sbin/ip netns exec bunker *, /bin/ip netns exec bunker *
EOF
sudo chmod 440 /etc/sudoers.d/bunker-nopasswd

# 8. Утилита запуска любых программ в бункере (/usr/local/bin/bunker-run)
sudo tee /usr/local/bin/bunker-run >/dev/null <<'EOF'
#!/bin/bash
if [ $# -eq 0 ]; then
  echo "Использование: bunker-run <команда и аргументы>"
  exit 1
fi

ip netns list | grep -q "^bunker" || sudo /usr/local/bin/bunker-up.sh

exec sudo ip netns exec bunker sudo -u "$USER" \
  DISPLAY="$DISPLAY" \
  XAUTHORITY="$XAUTHORITY" \
  WAYLAND_DISPLAY="$WAYLAND_DISPLAY" \
  XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" \
  PATH="/usr/local/bunker-bin:$HOME/.local/share/mise/shims:$PATH" \
  BROWSER="/usr/local/bin/bunker-browser" \
  "$@"
EOF
sudo chmod +x /usr/local/bin/bunker-run

# 9. Визуальная маркировка (темы Chrome и VS Code, перехватчик ссылок, PNG-иконки)
echo "🎨 Настройка тем, перехватчика ссылок и иконок для Chrome (Bunker) и VS Code (Bunker)..."

# Перехватчики браузера и xdg-open
sudo mkdir -p /usr/local/bunker-bin
sudo tee /usr/local/bin/bunker-browser >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="$REAL_HOME/.chrome-bunker" --load-extension="$REAL_HOME/.chrome-bunker-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bin/bunker-browser

sudo tee /usr/local/bunker-bin/xdg-open >/dev/null <<EOF
#!/bin/bash
unset DBUS_SESSION_BUS_ADDRESS
exec google-chrome --user-data-dir="$REAL_HOME/.chrome-bunker" --load-extension="$REAL_HOME/.chrome-bunker-theme" --no-first-run "\$@" >/dev/null 2>&1 &
EOF
sudo chmod +x /usr/local/bunker-bin/xdg-open

# Настройка профилей, темы #7F1D1D, mise для Ruby LSP и генерация PNG-иконок со щитом
sudo -u "$REAL_USER" python3 - <<'PY'
import json, os, re, shutil, zlib, struct, glob

home = os.path.expanduser("~")

def hex_to_rgb(h):
    h = h.lstrip("#")
    return [int(h[i:i+2], 16) for i in (0, 2, 4)]

# 1. Тема Chrome (#7F1D1D)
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

# 2. Профиль Chrome
chrome_prefs = os.path.join(home, ".chrome-bunker", "Default", "Preferences")
os.makedirs(os.path.dirname(chrome_prefs), exist_ok=True)
try:
    with open(chrome_prefs, "r", encoding="utf-8") as f:
        cdata = json.load(f)
except Exception:
    cdata = {}
cdata.setdefault("profile", {})["name"] = "🛡️ BUNKER"
with open(chrome_prefs, "w", encoding="utf-8") as f:
    json.dump(cdata, f, indent=2, ensure_ascii=False)

# 3. Профиль VS Code (красная тема, заголовок, PATH, mise)
vscode_settings = os.path.join(home, ".vscode-bunker", "User", "settings.json")
os.makedirs(os.path.dirname(vscode_settings), exist_ok=True)
try:
    with open(vscode_settings, "r", encoding="utf-8") as f:
        clean = re.sub(r"//.*", "", f.read())
        clean = re.sub(r",\s*([}\]])", r"\1", clean)
        vdata = json.loads(clean)
except Exception:
    vdata = {}

vdata["window.title"] = "🛡️ [BUNKER] ${dirty}${activeEditorShort}${separator}${rootName}"
colors = vdata.get("workbench.colorCustomizations", {})
colors.update({
    "titleBar.activeBackground": "#7f1d1d",
    "titleBar.activeForeground": "#ffffff",
    "titleBar.inactiveBackground": "#450a0a",
    "titleBar.inactiveForeground": "#fca5a5",
    "statusBar.background": "#7f1d1d",
    "statusBar.foreground": "#ffffff",
    "activityBar.border": "#ef4444"
})
vdata["workbench.colorCustomizations"] = colors

env = vdata.setdefault("terminal.integrated.env.linux", {})
env["BROWSER"] = "/usr/local/bin/bunker-browser"
env["PATH"] = f"/usr/local/bunker-bin:{home}/.local/share/mise/shims:" + "${env:PATH}"

mise_bin = shutil.which("mise") or os.path.join(home, ".local/bin/mise")
if os.path.exists(mise_bin):
    vdata["rubyLsp.rubyVersionManager"] = {
        "identifier": "mise",
        "miseExecutablePath": mise_bin
    }

with open(vscode_settings, "w", encoding="utf-8") as f:
    json.dump(vdata, f, indent=4, ensure_ascii=False)

# 4. Генерация PNG-иконок со щитом (128x128)
icons_dir = os.path.join(home, ".local/share/icons/hicolor/128x128/apps")
os.makedirs(icons_dir, exist_ok=True)

def find_icon(names):
    for name in names:
        for base in ["/usr/share/icons", "/usr/share/pixmaps"]:
            matches = glob.glob(f"{base}/**/{name}*.png", recursive=True)
            matches.sort(key=lambda x: ("128" in x, "256" in x, len(x)), reverse=True)
            if matches:
                return matches[0]
    return None

def write_fallback_png(out_path, bg_rgb):
    w, h = 128, 128
    rows = []
    for y in range(h):
        row = bytearray([0])
        for x in range(w):
            dx, dy = x - 64, y - 64
            dist = (dx*dx + dy*dy) ** 0.5
            if dist > 62:
                row.extend([0, 0, 0, 0])
            elif dist >= 55:
                row.extend([220, 38, 38, 255])
            elif x >= 76 and y >= 72 and x <= 122 and y <= 122:
                row.extend([153, 27, 27, 255])
            else:
                row.extend([bg_rgb[0], bg_rgb[1], bg_rgb[2], 255])
        rows.append(bytes(row))
    raw = b"".join(rows)
    def chunk(tag, data):
        return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", zlib.crc32(tag + data) & 0xffffffff)
    png_sig = bytes([137, 80, 78, 71, 13, 10, 26, 10])
    ihdr = struct.pack("!IIBBBBB", w, h, 8, 6, 0, 0, 0)
    with open(out_path, "wb") as f:
        f.write(png_sig + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))

def build_icon(names, out_path, fallback_rgb):
    src = find_icon(names)
    try:
        from PIL import Image, ImageDraw
        if src:
            base = Image.open(src).convert("RGBA").resize((112, 112), Image.Resampling.LANCZOS)
        else:
            base = Image.new("RGBA", (112, 112), (*fallback_rgb, 255))
        canvas = Image.new("RGBA", (128, 128), (0, 0, 0, 0))
        canvas.paste(base, (8, 8), base)
        draw = ImageDraw.Draw(canvas)
        draw.ellipse((3, 3, 124, 124), outline=(220, 38, 38, 255), width=6)
        shield = [(98, 72), (120, 80), (120, 98), (110, 112), (98, 118), (86, 112), (76, 98), (76, 80)]
        draw.polygon(shield, fill=(153, 27, 27, 255), outline=(255, 255, 255, 255))
        draw.line([(90, 96), (96, 102), (108, 88)], fill=(255, 255, 255, 255), width=4)
        canvas.save(out_path, "PNG")
    except Exception:
        write_fallback_png(out_path, fallback_rgb)

build_icon(["google-chrome", "chrome"], os.path.join(icons_dir, "chrome-bunker.png"), (234, 67, 53))
build_icon(["visual-studio-code", "vscode", "code"], os.path.join(icons_dir, "vscode-bunker.png"), (0, 122, 204))
PY

# 10. Создание ярлыков в меню приложений
APPS_DIR="$REAL_HOME/.local/share/applications"
sudo -u "$REAL_USER" mkdir -p "$APPS_DIR"

sudo -u "$REAL_USER" tee "$APPS_DIR/chrome-bunker.desktop" >/dev/null <<EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Изолированный Chrome через Tailscale Exit Node
Exec=bash -c "ip netns list | grep -q '^bunker' || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u $REAL_USER DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS google-chrome --user-data-dir=$REAL_HOME/.chrome-bunker --load-extension=$REAL_HOME/.chrome-bunker-theme --no-first-run"
Icon=$REAL_HOME/.local/share/icons/hicolor/128x128/apps/chrome-bunker.png
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

sudo -u "$REAL_USER" tee "$APPS_DIR/vscode-bunker.desktop" >/dev/null <<EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Изолированный VS Code через Tailscale Exit Node
Exec=bash -c "ip netns list | grep -q '^bunker' || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u $REAL_USER env DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS PATH=/usr/local/bunker-bin:$REAL_HOME/.local/share/mise/shims:\$PATH BROWSER=/usr/local/bin/bunker-browser code --user-data-dir=$REAL_HOME/.vscode-bunker --new-window"
Icon=$REAL_HOME/.local/share/icons/hicolor/128x128/apps/vscode-bunker.png
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

sudo -u "$REAL_USER" gtk-update-icon-cache -f -t "$REAL_HOME/.local/share/icons/hicolor" 2>/dev/null || true
sudo -u "$REAL_USER" update-desktop-database "$APPS_DIR" 2>/dev/null || true

echo ""
echo "🚀 Первый запуск бункера и авторизация в Tailscale..."
echo "   (Если Auth Key не задан, в терминале появится ссылка авторизации Tailscale — откройте её в обычном браузере)"
sudo /usr/local/bin/bunker-up.sh

echo ""
echo "======================================================================"
echo "✅ Бункер на базе Tailscale успешно установлен и запущен!"
echo "   Проверка внешнего IP: bunker-run curl -s https://api.ipify.org"
echo "   Статус Tailscale в бункере: sudo tailscale --socket=/var/run/tailscale-bunker/tailscaled.sock status"
echo "======================================================================"
