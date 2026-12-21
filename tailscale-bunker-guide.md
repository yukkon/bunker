# Руководство: Изолированный сетевой бункер на базе Tailscale Exit Node (Raspberry Pi / VPS)

Данное руководство описывает настройку изолированного сетевого пространства (`network namespace` с именем `bunker`) на рабочем компьютере под управлением Linux (Zorin OS / Ubuntu) с выходом в интернет через собственный **Tailscale Exit Node**, развёрнутый на **Raspberry Pi** (или VPS).

---

## 1. Архитектура решения

Внутри изолированного сетевого пространства `bunker` запускается отдельный экземпляр демона `tailscaled` со своим каталогом состояния (`/var/lib/tailscale-bunker`) и сокетом (`/var/run/tailscale-bunker/tailscaled.sock`), чтобы не конфликтовать с основным клиентом Tailscale на хосте.

```
[ Приложения в бункере: Chrome, VS Code, Node, Ruby ]
                       │
                       ▼ (весь трафик + DNS 100.100.100.100)
          [ Интерфейс tailscale0 (WireGuard) ]
                       │
          [ Кабель veth-bunker <-> veth-host ]
                       │
                       ▼ (прямой P2P по порту 41641/UDP)
        [ Домашний роутер (Port Forwarding 41641/UDP) ]
                       │
                       ▼
        [ Raspberry Pi (Tailscale Exit Node) ] ──▶ Интернет
```

### Преимущества схемы на базе Tailscale
* **Нативный L3-туннель (WireGuard):** полноценная поддержка TCP, UDP и ICMP без инкапсуляции через SOCKS5.
* **Встроенный DNS без утечек:** внутренний резолвер Tailscale (`100.100.100.100`) автоматически обрабатывает запросы через Exit Node.
* **Локальные сервисы Docker:** доступ к контейнерам на хосте (PostgreSQL `5433`, Redis `6380`, Mailcatcher `1026`, `1081`) сохраняется через мосты `gost`.

---

## 2. Настройка Raspberry Pi в роли Exit Node

Подключайте Raspberry Pi к домашнему роутеру **по кабелю (`eth0`)**, а не по Wi-Fi, чтобы избежать скачков пинга и потерь пакетов.

### Шаг 1. Включение маршрутизации пакетов (IP Forwarding)
Выполните по SSH на Raspberry Pi:

```bash
echo 'net.ipv4.ip_forward = 1' | sudo tee -a /etc/sysctl.d/99-tailscale.conf
echo 'net.ipv6.conf.all.forwarding = 1' | sudo tee -a /etc/sysctl.d/99-tailscale.conf
sudo sysctl -p /etc/sysctl.d/99-tailscale.conf
```

### Шаг 2. Установка Tailscale и запуск Exit Node
```bash
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up --advertise-exit-node
sudo tailscale set --auto-update
```

После запуска откройте ссылку авторизации из терминала в браузере, затем перейдите в панель управления Tailscale (**Machines**):
1. Нажмите меню **`...`** у вашей Raspberry Pi → **Edit route settings...** → включите **Use as exit node** и нажмите **Save**.
2. В том же меню **`...`** выберите **Disable key expiry**, чтобы узел не требовал повторной авторизации каждые 180 дней.

Узнайте внутренний IP-адрес Raspberry Pi в сети Tailscale (`100.x.x.x`):
```bash
tailscale ip -4
```

### Шаг 3. Настройка фаервола (UFW) на Raspberry Pi
Разрешите только SSH, прямой порт WireGuard (`41641/udp`) и транзитный трафик (`FORWARD`) с `tailscale0` в интернет:

```bash
sudo apt-get update && sudo apt-get install -y ufw
sudo ufw default deny incoming
sudo ufw default allow outgoing

# Разрешаем SSH и прямой порт Tailscale
sudo ufw allow 22/tcp
sudo ufw allow 41641/udp
sudo ufw allow in on tailscale0

# Разрешаем транзит трафика с tailscale0 на кабельный интерфейс (eth0)
NETDEV=$(ip -o route get 8.8.8.8 | cut -f 5 -d " ")
sudo ufw route allow in on tailscale0 out on "$NETDEV"
sudo ufw route allow in on "$NETDEV" out on tailscale0

sudo ufw --force enable
sudo ufw status verbose
```

### Шаг 4. Автоперезапуск и бережное автообновление (для SD-карты)
Настройте автоматическое восстановление `tailscaled` при сбоях и ночную перезагрузку в **04:00** при обновлении ядра:

```bash
# Автоперезапуск службы при сбое
sudo mkdir -p /etc/systemd/system/tailscaled.service.d
sudo tee /etc/systemd/system/tailscaled.service.d/restart.conf >/dev/null <<'EOF'
[Service]
Restart=always
RestartSec=5s
EOF
sudo systemctl daemon-reload && sudo systemctl enable --now tailscaled

# Автообновления безопасности с ночной перезагрузкой при необходимости
sudo apt-get install -y unattended-upgrades
sudo tee /etc/apt/apt.conf.d/51auto-reboot >/dev/null <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
sudo systemctl enable --now unattended-upgrades
```

*(Примечание: на Raspberry Pi у сетевого чипа `eth0` обычно отсутствует аппаратный UDP GRO, поэтому настройка `ethtool` не требуется.)*

---

## 3. Проброс порта на домашнем роутере (Direct P2P)

Чтобы трафик между бункером и Raspberry Pi шёл напрямую по WireGuard без медленных серверов-ретрансляторов DERP:

1. **Закрепите постоянный локальный IP за Raspberry Pi:**
   * Узнайте локальный IP и MAC-адрес `eth0` на Raspberry Pi:
     ```bash
     ip -br addr show eth0 && ip -br link show eth0
     ```
   * В настройках роутера (**DHCP → Статическая аренда / Address Reservation**) привяжите MAC-адрес `eth0` к её IP-адресу (например, `192.168.1.50`).

2. **Добавьте правило Port Forwarding (Переадресация портов):**
   * **Имя правила:** `Tailscale Exit Node`
   * **Внешний порт:** `41641`
   * **Внутренний IP-адрес:** локальный IP Raspberry Pi (`192.168.1.50`)
   * **Внутренний порт:** `41641`
   * **Протокол:** строго **`UDP`**

---

## 4. Развёртывание бункера на рабочем компьютере

Запустите скрипт `install-bunker-tailscale.sh` на рабочем ПК и введите Tailscale-IP вашей Raspberry Pi (`100.x.x.x`):

```bash
chmod +x ~/Downloads/install-bunker-tailscale.sh && ~/Downloads/install-bunker-tailscale.sh
```

### Что настраивает установщик
* Поднимает изолированный `tailscaled` внутри `ip netns exec bunker` с подключением `--exit-node=<100.x.x.x> --exit-node-allow-lan-access=false`.
* Отключает IPv6 внутри бункера, чтобы `localhost` всегда резолвился в `127.0.0.1`.
* Пробрасывает порты локальных Docker-контейнеров через `gost`: **PostgreSQL (`5433`)**, **Redis (`6380`)**, **Mailcatcher (`1026`, `1081`)**.
* Настраивает бордовую тему (`#7F1D1D`), PNG-иконки со щитом, интеграцию `mise` для `Ruby LSP`, перехватчик ссылок `/usr/local/bunker-bin/xdg-open` и универсальную команду запуска `bunker-run`.

---

## 5. Проверка соединения (Direct P2P vs Relay)

После подключения бункера проверьте статус канала до Raspberry Pi:

```bash
sudo tailscale --socket=/var/run/tailscale-bunker/tailscaled.sock status
```

* **`direct <IP_роутера>:41641`** — проброс порта сработал, соединение идёт напрямую по WireGuard на максимальной скорости.
* **`relay "..."`** — соединение идёт через ретранслятор DERP (проверьте правило `41641/UDP` на роутере или убедитесь, что у домашнего провайдера не включён CGNAT — «серый» IPv4 за общим NAT).

Проверка внешнего IP изнутри бункера:
```bash
bunker-run curl -s https://api.ipify.org && echo ""
```
