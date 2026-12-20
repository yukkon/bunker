#!/bin/bash
set -e

echo "====================================================="
echo "🛡️  Установщик изолированного прокси-бункера (v17)"
echo "   Zorin OS / Ubuntu • Chrome + VS Code + Docker DB"
echo "====================================================="
echo ""

# 1. Запрос данных прокси одной строкой
read -p "Введите прокси в формате HOST:PORT:USER:PASS (или HOST:PORT): " PROXY_INPUT
PROXY_INPUT=$(echo "$PROXY_INPUT" | xargs)

if [ -z "$PROXY_INPUT" ]; then
    echo "❌ Ошибка: строка прокси не может быть пустой."
    exit 1
fi

IFS=':' read -r PROXY_HOST PROXY_PORT PROXY_USER PROXY_PASS <<< "$PROXY_INPUT"

if [ -z "$PROXY_HOST" ] || [ -z "$PROXY_PORT" ]; then
    echo "❌ Ошибка: неверный формат. Укажите минимум HOST:PORT."
    exit 1
fi

if [ -n "$PROXY_USER" ] && [ -n "$PROXY_PASS" ]; then
    PROXY_AUTH="${PROXY_USER}:${PROXY_PASS}@"
else
    PROXY_AUTH=""
fi

TARGET_USER="${SUDO_USER:-$USER}"
TARGET_HOME=$(eval echo "~$TARGET_USER")

echo ""
echo "⚙️  Настраиваем бункер для пользователя: $TARGET_USER"

# 2. Проверка и установка утилит tun2socks и gost
if [ ! -x /usr/local/bin/tun2socks ] || [ ! -x /usr/local/bin/gost ]; then
    echo "📥 Устанавливаем недостающие утилиты (tun2socks / gost)..."
    TMP_DIR=$(mktemp -d)
    cd "$TMP_DIR"

    if [ ! -x /usr/local/bin/tun2socks ]; then
        HOST="https://github.com"
        REPO="xjasonlyu/tun2socks"
        FILE="tun2socks-linux-amd64.zip"
        wget -q "${HOST}/${REPO}/releases/latest/download/${FILE}"
        unzip -q "$FILE"
        sudo mv tun2socks-linux-amd64 /usr/local/bin/tun2socks
        sudo chmod +x /usr/local/bin/tun2socks
    fi

    if [ ! -x /usr/local/bin/gost ]; then
        HOST="https://github.com"
        REPO="ginuerzh/gost"
        FILE="gost-linux-amd64-2.11.5.gz"
        wget -q "${HOST}/${REPO}/releases/download/v2.11.5/${FILE}"
        gunzip "$FILE"
        sudo mv gost-linux-amd64-2.11.5 /usr/local/bin/gost
        sudo chmod +x /usr/local/bin/gost
    fi

    cd - >/dev/null
    rm -rf "$TMP_DIR"
else
    echo "✔️  Утилиты tun2socks и gost уже установлены."
fi

# 3. Создание системного скрипта запуска бункера (/usr/local/bin/bunker-up.sh)
sudo tee /usr/local/bin/bunker-up.sh > /dev/null << EOF
#!/bin/bash
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

NS="bunker"
PROXY_HOST="${PROXY_HOST}"
PROXY_PORT="${PROXY_PORT}"
PROXY_URL="http://${PROXY_AUTH}\${PROXY_HOST}:\${PROXY_PORT}"

# Разрешаем домен прокси в IP до включения изоляции
RESOLVED_IP=\$(getent ahostsv4 "\$PROXY_HOST" | awk '{print \$1; exit}')
if [ -z "\$RESOLVED_IP" ]; then
    RESOLVED_IP="\$PROXY_HOST"
fi

# Очистка старого состояния
ip netns del \$NS 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
pkill -f "gost -L" 2>/dev/null || true

# Включаем форвардинг и NAT
sysctl -w net.ipv4.ip_forward=1 >/dev/null

# Создаем изолированное сетевое пространство
ip netns add \$NS
ip netns exec \$NS ip link set lo up

# Создаем пару veth-интерфейсов
ip link add veth-host type veth peer name veth-bunker
ip link set veth-bunker netns \$NS

ip addr add 10.200.1.1/24 dev veth-host
ip link set veth-host up

ip netns exec \$NS ip addr add 10.200.1.2/24 dev veth-bunker
ip netns exec \$NS ip link set veth-bunker up

# Правила фаервола (UFW + iptables) для выхода прокси и доступа к локальной БД (5433)
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
    ufw route allow in on veth-host >/dev/null 2>&1 || true
    ufw allow in on veth-host to any port 5433 proto tcp >/dev/null 2>&1 || true
fi
iptables -C FORWARD -s 10.200.1.0/24 -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -s 10.200.1.0/24 -j ACCEPT
iptables -C FORWARD -d 10.200.1.0/24 -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -d 10.200.1.0/24 -j ACCEPT
iptables -t nat -C POSTROUTING -s 10.200.1.0/24 ! -d 10.200.1.0/24 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s 10.200.1.0/24 ! -d 10.200.1.0/24 -j MASQUERADE

# Точечный маршрут только до IP прокси-сервера
ip netns exec \$NS ip route add "\${RESOLVED_IP}/32" via 10.200.1.1 dev veth-bunker

# Поднимаем TUN-интерфейс внутри бункера
ip netns exec \$NS ip tuntap add mode tun dev tun0
ip netns exec \$NS ip addr add 198.18.0.1/15 dev tun0
ip netns exec \$NS ip link set dev tun0 up
ip netns exec \$NS ip route add default dev tun0

# Настройка DNS внутри бункера (принудительный TCP-режим без утечек)
mkdir -p /etc/netns/\$NS
cat << DNS_EOF > /etc/netns/\$NS/resolv.conf
nameserver 127.0.0.1
options use-vc
DNS_EOF

# 1. Запускаем локальный мост SOCKS5 внутри бункера -> внешний HTTP прокси
ip netns exec \$NS /usr/local/bin/gost -L "socks5://127.0.0.1:1080" -F "\${PROXY_URL}" >/dev/null 2>&1 &
sleep 0.5

# 2. Проброс TCP-DNS (127.0.0.1:53 -> 8.8.8.8:53 через SOCKS5)
ip netns exec \$NS /usr/local/bin/gost -L "tcp://127.0.0.1:53/8.8.8.8:53" -F "socks5://127.0.0.1:1080" >/dev/null 2>&1 &

# Проброс локального Docker PostgreSQL (5433) с хоста внутрь бункера
/usr/local/bin/gost -L "tcp://10.200.1.1:5433/127.0.0.1:5433" >/dev/null 2>&1 &
ip netns exec \$NS /usr/local/bin/gost -L "tcp://127.0.0.1:5433/10.200.1.1:5433" >/dev/null 2>&1 &

# 3. Запускаем tun2socks внутри бункера
ip netns exec \$NS /usr/local/bin/tun2socks --device tun0 --proxy socks5://127.0.0.1:1080 --interface veth-bunker >/dev/null 2>&1 &
sleep 1
EOF

sudo chmod 755 /usr/local/bin/bunker-up.sh

# 4. Создание скрипта остановки бункера (/usr/local/bin/bunker-down.sh)
sudo tee /usr/local/bin/bunker-down.sh > /dev/null << 'EOF'
#!/bin/bash
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ip netns del bunker 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
pkill -f "gost -L" 2>/dev/null || true
EOF

sudo chmod 755 /usr/local/bin/bunker-down.sh

# 5. Настройка sudoers для запуска без пароля
echo "${TARGET_USER} ALL=(ALL) NOPASSWD: /usr/local/bin/bunker-up.sh, /usr/local/bin/bunker-down.sh, /usr/sbin/ip netns exec bunker *, /sbin/ip netns exec bunker *" | sudo tee /etc/sudoers.d/bunker > /dev/null
sudo chmod 440 /etc/sudoers.d/bunker

# 6. Визуальная маркировка профилей VS Code и Chrome + генерация иконок со щитом
sudo -u "$TARGET_USER" python3 - << 'PY_EOF'
import json, os, glob, base64

home = os.path.expanduser("~")

# --- Настройка VS Code (Bunker) ---
vscode_settings = os.path.join(home, ".vscode-bunker", "User", "settings.json")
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

# --- Настройка Chrome (Bunker) ---
chrome_prefs = os.path.join(home, ".chrome-bunker", "Default", "Preferences")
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

# --- Генерация иконок со щитом ---
icons_dir = os.path.join(home, ".local", "share", "icons", "bunker")
os.makedirs(icons_dir, exist_ok=True)

def find_icon(names):
    for name in names:
        for base in ["/usr/share/icons", "/usr/share/pixmaps"]:
            matches = glob.glob(f"{base}/**/{name}*.png", recursive=True)
            matches.sort(key=lambda x: ("256" in x, "128" in x, len(x)), reverse=True)
            if matches:
                return matches[0]
    return ""

def make_bunker_svg(src_png, out_svg, fallback_color, label):
    if src_png and os.path.exists(src_png):
        with open(src_png, "rb") as f:
            b64 = base64.b64encode(f.read()).decode("ascii")
        img_tag = f'<image href="data:image/png;base64,{b64}" x="8" y="8" width="112" height="112"/>'
    else:
        img_tag = f'<circle cx="64" cy="64" r="56" fill="{fallback_color}"/><text x="64" y="76" font-size="42" font-family="sans-serif" font-weight="bold" fill="white" text-anchor="middle">{label}</text>'

    svg = f"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128">
  {img_tag}
  <circle cx="64" cy="64" r="60" fill="none" stroke="#dc2626" stroke-width="6"/>
  <g transform="translate(72, 70)">
    <path d="M26 2 L48 10 V28 C48 42 38 52 26 56 C14 52 4 42 4 28 V10 Z" fill="#991b1b" stroke="#ffffff" stroke-width="3"/>
    <path d="M18 28 L24 34 L35 21" fill="none" stroke="#ffffff" stroke-width="4" stroke-linecap="round" stroke-linejoin="round"/>
  </g>
</svg>"""
    with open(out_svg, "w", encoding="utf-8") as f:
        f.write(svg)

make_bunker_svg(find_icon(["google-chrome", "chrome"]), os.path.join(icons_dir, "chrome-bunker.svg"), "#ea4335", "C")
make_bunker_svg(find_icon(["visual-studio-code", "vscode", "code"]), os.path.join(icons_dir, "vscode-bunker.svg"), "#007acc", "VS")
PY_EOF

# 7. Создание ярлыков в меню приложений Zorin OS
APPS_DIR="${TARGET_HOME}/.local/share/applications"
ICONS_DIR="${TARGET_HOME}/.local/share/icons/bunker"
sudo -u "$TARGET_USER" mkdir -p "$APPS_DIR"

sudo -u "$TARGET_USER" tee "${APPS_DIR}/chrome-bunker.desktop" > /dev/null << EOF
[Desktop Entry]
Name=Chrome (Bunker)
Comment=Изолированный Chrome через прокси
Exec=bash -c 'ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${TARGET_USER} DISPLAY=\$DISPLAY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY XDG_RUNTIME_DIR=\$XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS google-chrome --user-data-dir="${TARGET_HOME}/.chrome-bunker" --no-first-run'
Icon=${ICONS_DIR}/chrome-bunker.svg
Terminal=false
Type=Application
Categories=Network;WebBrowser;
EOF

sudo -u "$TARGET_USER" tee "${APPS_DIR}/vscode-bunker.desktop" > /dev/null << EOF
[Desktop Entry]
Name=VS Code (Bunker)
Comment=Изолированный VS Code через прокси
Exec=bash -c 'ip netns list | grep -q bunker || sudo /usr/local/bin/bunker-up.sh; sudo ip netns exec bunker sudo -u ${TARGET_USER} DISPLAY=\$DISPLAY WAYLAND_DISPLAY=\$WAYLAND_DISPLAY XDG_RUNTIME_DIR=\$XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS code --user-data-dir="${TARGET_HOME}/.vscode-bunker"'
Icon=${ICONS_DIR}/vscode-bunker.svg
Terminal=false
Type=Application
Categories=Development;IDE;
EOF

sudo -u "$TARGET_USER" tee "${APPS_DIR}/bunker-stop.desktop" > /dev/null << EOF
[Desktop Entry]
Name=Stop Bunker Proxy
Comment=Выключить изолированную сеть прокси
Exec=sudo /usr/local/bin/bunker-down.sh
Icon=network-offline
Terminal=false
Type=Application
Categories=System;Network;
EOF

sudo -u "$TARGET_USER" update-desktop-database "$APPS_DIR" 2>/dev/null || true

# 8. Запуск бункера и автоматическая проверка
echo "🔄 Запускаем бункер и проверяем связь через прокси..."
sudo /usr/local/bin/bunker-up.sh

EXT_IP=$(sudo ip netns exec bunker curl -s --max-time 8 https://api.ipify.org || true)

if [ -n "$EXT_IP" ]; then
    echo "✅ Успех! Бункер работает. Внешний IP внутри бункера: $EXT_IP"
else
    echo "⚠️  Внимание: внешний IP не ответил за 8 секунд. Проверьте данные прокси."
fi

if sudo ip netns exec bunker nc -z -w 2 127.0.0.1 5433 2>/dev/null; then
    echo "✅ Локальный PostgreSQL (порт 5433) доступен внутри бункера."
else
    echo "ℹ️  Локальный порт 5433 сейчас не слушается на хосте (запустите Docker с БД при необходимости)."
fi

echo ""
echo "🎉 Готово! Ярлыки Chrome (Bunker) и VS Code (Bunker) со щитом и красной темой настроены."
