#!/bin/bash
set -e

if [ "$EUID" -ne 0 ]; then
  echo "Ошибка: запустите скрипт от имени root (через sudo ./uninstall-claude-bunker.sh)"
  exit 1
fi

REAL_USER="${SUDO_USER:-$(logname 2>/dev/null || echo "")}"
if [ -z "$REAL_USER" ] || [ "$REAL_USER" == "root" ]; then
  read -p "Введите имя вашего обычного пользователя в Zorin OS: " REAL_USER
fi

REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

echo "=== Удаление изолированного окружения Claude (Tailscale NetNS) ==="

echo "[1/5] Остановка и удаление systemd-сервиса..."
if systemctl is-active --quiet claude-netns.service; then
  systemctl stop claude-netns.service
fi
if systemctl is-enabled --quiet claude-netns.service 2>/dev/null; then
  systemctl disable claude-netns.service
fi
rm -f /etc/systemd/system/claude-netns.service
systemctl daemon-reload

echo "[2/5] Очистка сетевого пространства и правил iptables..."
pkill -f "/var/run/tailscale-claude/tailscaled.sock" 2>/dev/null || true
ip netns del claude-ns 2>/dev/null || true
ip link del veth-claude-h 2>/dev/null || true

WAN_IF=$(ip route | grep default | awk '{print $5}' | head -n1)
if [ -n "$WAN_IF" ]; then
  iptables -t nat -D POSTROUTING -s 10.200.200.0/24 -o "$WAN_IF" -j MASQUERADE 2>/dev/null || true
fi

echo "[3/5] Удаление системных скриптов, DNS и sudoers..."
rm -f /usr/local/bin/claude-netns.sh
rm -f /usr/local/bin/launch-code-claude
rm -f /usr/local/bin/launch-browser-claude
rm -f /usr/local/bin/claude-open-url
rm -f /etc/sudoers.d/claude-vscode
rm -rf /etc/netns/claude-ns
rm -rf /var/run/tailscale-claude

echo "[4/5] Удаление ярлыков из меню приложений Zorin OS..."
if [ -n "$REAL_HOME" ] && [ -d "$REAL_HOME" ]; then
  rm -f "$REAL_HOME/.local/share/applications/code-claude.desktop"
  rm -f "$REAL_HOME/.local/share/applications/browser-claude.desktop"
  sudo -u "$REAL_USER" update-desktop-database "$REAL_HOME/.local/share/applications/" 2>/dev/null || true
fi

echo "[5/5] Очистка данных сессий и профилей (опционально)..."
read -p "Удалить состояние изолированного Tailscale (/var/lib/tailscale-claude)? [y/N]: " DEL_TS
if [[ "$DEL_TS" =~ ^[Yy]$ ]]; then
  rm -rf /var/lib/tailscale-claude
  echo "  -> Состояние Tailscale удалено."
fi

if [ -n "$REAL_HOME" ] && [ -d "$REAL_HOME" ]; then
  read -p "Удалить изолированные профили VS Code и браузера (~/.vscode-claude, ~/.brave-claude и др.)? [y/N]: " DEL_PROFILES
  if [[ "$DEL_PROFILES" =~ ^[Yy]$ ]]; then
    rm -rf "$REAL_HOME/.vscode-claude"
    rm -rf "$REAL_HOME/.brave-claude"
    rm -rf "$REAL_HOME/.chrome-claude"
    rm -rf "$REAL_HOME/.firefox-claude"
    echo "  -> Профили приложений удалены."
  fi
fi

echo ""
echo "=== Полное удаление завершено! Система возвращена в исходное состояние. ==="
