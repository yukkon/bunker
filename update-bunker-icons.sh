#!/bin/bash
set -e

echo "====================================================="
echo "🎨 Обновление оформления и иконок существующего бункера"
echo "   (Без изменения настроек прокси и перезапуска сети)"
echo "====================================================="

TARGET_USER="${SUDO_USER:-$USER}"
TARGET_HOME=$(eval echo "~$TARGET_USER")

sudo -u "$TARGET_USER" python3 - << 'PY_EOF'
import json, os, glob, struct, zlib

home = os.path.expanduser("~")

# 1. Настройка VS Code (Bunker)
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
print("✔️  Профиль VS Code (Bunker) окрашен.")

# 2. Настройка Chrome (Bunker)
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
print("✔️  Профиль Chrome (Bunker) окрашен.")

# 3. Генерация чистых PNG-иконок со щитом
icons_dir = os.path.join(home, ".local", "share", "icons", "hicolor", "128x128", "apps")
os.makedirs(icons_dir, exist_ok=True)

def find_icon(names):
    for name in names:
        for base in ["/usr/share/icons", "/usr/share/pixmaps", "/opt"]:
            matches = glob.glob(f"{base}/**/*{name}*.png", recursive=True)
            matches.sort(key=lambda x: ("256" in x, "128" in x, "64" in x, len(x)), reverse=True)
            if matches:
                return matches[0]
    return ""

def write_fallback_png(path, r_bg, g_bg, b_bg):
    w, h = 128, 128
    rows = []
    for y in range(h):
        row = bytearray([0])
        for x in range(w):
            dx, dy = x - 64, y - 64
            dist = (dx*dx + dy*dy) ** 0.5
            if dist <= 56:
                row.extend([r_bg, g_bg, b_bg, 255])
            elif dist <= 62:
                row.extend([220, 38, 38, 255])
            else:
                row.extend([0, 0, 0, 0])
        rows.append(bytes(row))
    raw = b"".join(rows)
    def chunk(tag, data):
        return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", zlib.crc32(tag + data) & 0xffffffff)
    ihdr = struct.pack("!IIBBBBB", w, h, 8, 6, 0, 0, 0)
    sig = bytes([137, 80, 78, 71, 13, 10, 26, 10])
    png = sig + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)

def make_bunker_png(src_png, out_png, fallback_rgb):
    try:
        from PIL import Image, ImageDraw
        if src_png and os.path.exists(src_png):
            base = Image.open(src_png).convert("RGBA").resize((112, 112), Image.LANCZOS)
        else:
            base = Image.new("RGBA", (112, 112), (*fallback_rgb, 255))
        canvas = Image.new("RGBA", (128, 128), (0, 0, 0, 0))
        canvas.paste(base, (8, 8), base)
        draw = ImageDraw.Draw(canvas)
        draw.ellipse((4, 4, 123, 123), outline=(220, 38, 38, 255), width=6)
        shield = [(98, 72), (120, 80), (120, 98), (98, 122), (76, 98), (76, 80)]
        draw.polygon(shield, fill=(153, 27, 27, 255), outline=(255, 255, 255, 255))
        draw.line([(90, 98), (96, 105), (108, 91)], fill=(255, 255, 255, 255), width=4)
        canvas.save(out_png, "PNG")
    except Exception:
        write_fallback_png(out_png, *fallback_rgb)

chrome_png = os.path.join(icons_dir, "chrome-bunker.png")
vscode_png = os.path.join(icons_dir, "vscode-bunker.png")

make_bunker_png(find_icon(["google-chrome", "chrome"]), chrome_png, (220, 38, 38))
make_bunker_png(find_icon(["visual-studio-code", "vscode", "code"]), vscode_png, (153, 27, 27))
print("✔️  PNG-иконки со щитом сгенерированы.")

# 4. Обновление путей к иконкам в существующих .desktop ярлыках
apps_dir = os.path.join(home, ".local", "share", "applications")
for desktop_name, icon_path in [("chrome-bunker.desktop", chrome_png), ("vscode-bunker.desktop", vscode_png)]:
    d_path = os.path.join(apps_dir, desktop_name)
    if os.path.exists(d_path):
        with open(d_path, "r", encoding="utf-8") as f:
            lines = f.readlines()
        with open(d_path, "w", encoding="utf-8") as f:
            for line in lines:
                if line.startswith("Icon="):
                    f.write(f"Icon={icon_path}\n")
                else:
                    f.write(line)
        print(f"✔️  Ярлык {desktop_name} обновлен.")
PY_EOF

# Удаляем старые сломанные SVG, если остались
rm -rf "${TARGET_HOME}/.local/share/icons/bunker" 2>/dev/null || true

# Обновляем кэш иконок и меню
sudo -u "$TARGET_USER" gtk-update-icon-cache -f -t "${TARGET_HOME}/.local/share/icons/hicolor" 2>/dev/null || true
sudo -u "$TARGET_USER" update-desktop-database "${TARGET_HOME}/.local/share/applications" 2>/dev/null || true

echo ""
echo "✅ Готово! Иконки и темы применены без перезапуска сети и без ввода прокси."
