#!/bin/bash
# Скрипт комплексной диагностики изолированного сетевого пространства (Bunker)

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

echo -e "${YELLOW}=== ДИАГНОСТИКА СЕТЕВОГО БУНКЕРА ===${NC}\n"

# 1. Проверка наличия network namespace
if ! ip netns list | grep -q "^bunker"; then
    echo -e "${RED}❌ Пространство имён 'bunker' не найдено!${NC}"
    echo -e "   Попробуйте запустить: sudo /usr/local/bin/bunker-up.sh"
    exit 1
else
    echo -e "${GREEN}✅ Пространство имён 'bunker' активно${NC}"
fi

# 2. Проверка отсутствия утечек (физических интерфейсов и IPv6)
INTERFACES=$(sudo ip netns exec bunker ip -br a)
if echo "$INTERFACES" | grep -qE "enp|wlp|eth|wlan|docker|br-"; then
    echo -e "${RED}❌ ОБНАРУЖЕНА УТЕЧКА: видны физические или Docker интерфейсы!${NC}"
    echo "$INTERFACES"
else
    echo -e "${GREEN}✅ Сетевой периметр чист (только lo, veth-bunker и туннель)${NC}"
fi

if sudo ip netns exec bunker ip a | grep -q "inet6"; then
    echo -e "${RED}❌ ВНИМАНИЕ: внутри бункера активен IPv6 (возможны зависания localhost)${NC}"
else
    echo -e "${GREEN}✅ IPv6 внутри бункера отключён${NC}"
fi

# 3. Проверка туннельного интерфейса
if echo "$INTERFACES" | grep -qE "tun0|tailscale0"; then
    TUN_DEV=$(echo "$INTERFACES" | grep -oE "tun0|tailscale0" | head -n1)
    echo -e "${GREEN}✅ Активен туннельный интерфейс: ${TUN_DEV}${NC}"
else
    echo -e "${RED}❌ Туннельный интерфейс (tun0 / tailscale0) не найден!${NC}"
fi

# 4. Проверка внешнего IP-адреса
EXT_IP=$(sudo ip netns exec bunker curl -s -m 6 https://api.ipify.org)
if [ -n "$EXT_IP" ]; then
    echo -e "${GREEN}✅ Внешний IP бункера: ${EXT_IP}${NC}"
else
    echo -e "${RED}❌ Не удалось получить внешний IP (проверьте прокси или интернет)${NC}"
fi

# 5. Проверка DNS для Node.js
DNS_CHECK=$(sudo ip netns exec bunker sudo -u "${SUDO_USER:-$USER}" PATH="$HOME/.local/share/mise/shims:$PATH" node -e 'require("dns").lookup("shopify.com", (e, a) => { if (e) process.exit(1); console.log(a); })' 2>/dev/null)
if [ $? -eq 0 ] && [ -n "$DNS_CHECK" ]; then
    echo -e "${GREEN}✅ DNS для Node.js работает (shopify.com -> ${DNS_CHECK})${NC}"
else
    echo -e "${RED}❌ ОШИБКА DNS для Node.js (проверьте dnsproxy / MagicDNS)${NC}"
fi

# 6. Проверка локальных мостов Docker
echo -e "\n${YELLOW}--- Локальные сервисы Docker ---${NC}"
SERVICES=("5433:PostgreSQL" "6380:Redis" "1026:Mailcatcher SMTP" "1081:Mailcatcher Web")
for item in "${SERVICES[@]}"; do
    PORT="${item%%:*}"
    NAME="${item#*:}"
    if sudo ip netns exec bunker nc -zv -w 2 127.0.0.1 "$PORT" >/dev/null 2>&1; then
        echo -e "${GREEN}✅ ${NAME} (127.0.0.1:${PORT}) доступен${NC}"
    else
        echo -e "${RED}❌ ${NAME} (127.0.0.1:${PORT}) НЕДОСТУПЕН${NC}"
    fi
done

# 7. Проверка окружения разработки и визуальной защиты
echo -e "\n${YELLOW}--- Окружение и перехватчики ---${NC}"
if [ -x /usr/local/bunker-bin/xdg-open ]; then
    echo -e "${GREEN}✅ Перехватчик ссылок xdg-open установлен${NC}"
else
    echo -e "${RED}❌ Перехватчик /usr/local/bunker-bin/xdg-open не найден${NC}"
fi

if [ -x /usr/local/bin/bunker-run ]; then
    echo -e "${GREEN}✅ Утилита bunker-run установлена${NC}"
else
    echo -e "${RED}❌ Утилита /usr/local/bin/bunker-run не найдена${NC}"
fi

if [ -f "$HOME/.chrome-bunker-theme/manifest.json" ]; then
    echo -e "${GREEN}✅ Бордовая тема Chrome (#7F1D1D) на месте${NC}"
else
    echo -e "${YELLOW}⚠️  Папка темы ~/.chrome-bunker-theme не найдена${NC}"
fi

if command -v mise >/dev/null 2>&1 || [ -x "$HOME/.local/bin/mise" ]; then
    echo -e "${GREEN}✅ Менеджер версий mise найден${NC}"
else
    echo -e "${YELLOW}⚠️  mise не найден в стандартных путях${NC}"
fi

echo -e "\n${YELLOW}=== ПРОВЕРКА ЗАВЕРШЕНА ===${NC}"
