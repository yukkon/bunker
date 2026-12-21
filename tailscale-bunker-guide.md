# Полное руководство: Изолированный сетевой бункер на базе Tailscale Exit Node (Raspberry Pi 5)

Это руководство описывает настройку изолированного сетевого пространства (`network namespace`) на рабочей станции Ubuntu/Linux с маршрутизацией всего трафика бункера через **Raspberry Pi 5** в роли **Tailscale Exit Node**, с полной изоляцией профилей и хранилищ ключей в папке **`~/.bunker-profiles`** и пробросом локальных Docker-портов (`5433`, `6380`, `1026`, `1081`).

---

## 1. Рекомендуемая конфигурация оборудования

* **Плата:** **Raspberry Pi 5 (2 ГБ RAM)** — оптимальный баланс цены и скорости (аппаратное ускорение криптографии в процессоре обеспечивает ~700–900+ Мбит/с в WireGuard/Tailscale, при этом система без рабочего стола занимает менее 200 МБ ОЗУ).
* **Блок питания:** Оригинальный **Raspberry Pi 27W USB-C Power Supply (5.1V / 5A)** — исключает просадки напряжения при нагрузке на сетевой контроллер.
* **Накопитель:** Качественная карта **microSD 16–32 ГБ класса A1/A2** или **High Endurance** (например, SanDisk Extreme, Samsung EVO Plus).
* **Охлаждение:** Оригинальный **Raspberry Pi 5 Active Cooler** или пассивный алюминиевый корпус-радиатор.
* **Подключение к сети:** Проводной Ethernet-кабель (`eth0`) напрямую в роутер.

---

## 2. Подготовка новой Raspberry Pi 5 с нуля (до первого подключения по SSH)

1. Установите на основной компьютер утилиту **Raspberry Pi Imager** (`sudo apt install rpi-imager` или с официального сайта).
2. Вставьте microSD-карту в картридер и запустите **Raspberry Pi Imager**:
   * **Choose Device:** `Raspberry Pi 5`
   * **Choose OS:** `Raspberry Pi OS (other)` → **`Raspberry Pi OS Lite (64-bit)`** (версия без графической оболочки).
   * **Choose Storage:** выберите вашу microSD-карту.
3. Нажмите **Next** → **Edit Settings (Изменить настройки)** перед записью:
   * **General:** задайте имя хоста (например, `rpi-bunker`), имя пользователя (`pi`) и надёжный пароль; укажите часовой пояс.
   * **Services:** включите галочку **Enable SSH** → выберите **Use password authentication** (или вставьте свой публичный SSH-ключ).
4. Подтвердите запись образа на карту, вставьте карту в Raspberry Pi 5, подключите Ethernet-кабель к роутеру и подайте питание.
5. Через 1–2 минуты подключитесь к плате по SSH с рабочего компьютера:
   ```bash
   ssh pi@rpi-bunker.local
   ```
   *(Если `.local` не резолвится, посмотрите IP-адрес платы в веб-интерфейсе вашего роутера в списке DHCP-клиентов.)*

---

## 3. Базовая подготовка и оптимизация Raspberry Pi 5

Выполните на Raspberry Pi 5 после первого входа по SSH:

### 3.1. Обновление системы и защита SD-карты (логи в RAM)
```bash
sudo apt-get update && sudo apt-get full-upgrade -y
sudo apt-get install -y ethtool ufw

# Перенос /var/log в оперативную память (tmpfs) для продления ресурса SD-карты
echo "tmpfs /var/log tmpfs defaults,noatime,nosuid,mode=0755,size=100m 0 0" | sudo tee -a /etc/fstab
```

### 3.2. Отключение неиспользуемых Wi-Fi и Bluetooth (снижение нагрева)
```bash
sudo tee -a /boot/firmware/config.txt >/dev/null <<'EOF'
dtoverlay=disable-wifi
dtoverlay=disable-bt
EOF
```

### 3.3. Сетевые оптимизации (TCP BBR + аппаратный UDP GRO для RP1)
```bash
# Включаем TCP BBR и увеличиваем буферы для минимального джиттера VPN
sudo tee /etc/sysctl.d/99-tailscale-opt.conf >/dev/null <<'EOF'
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 26214400
net.core.wmem_max = 26214400
EOF
sudo sysctl --system

# Автоматическое включение UDP GRO forwarding на сетевом интерфейсе RP1 при загрузке
sudo tee /etc/systemd/system/tailscale-udp-opt.service >/dev/null <<'EOF'
[Unit]
Description=Tailscale UDP GRO optimization
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'NETDEV=$(ip -o route get 8.8.8.8 | cut -f 5 -d " "); ethtool -K "$NETDEV" rx-udp-gro-forwarding on rx-gro-list off || true'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload && sudo systemctl enable --now tailscale-udp-opt.service
```

Перезагрузите Raspberry Pi 5 (`sudo reboot`), чтобы применить новые настройки ядра и `config.txt`.

---

## 4. Настройка Tailscale Exit Node и фаервола на Raspberry Pi 5

1. Установите Tailscale и запустите узел в режиме Exit Node:
   ```bash
   curl -fsSL https://tailscale.com/install.sh | sh
   sudo tailscale up --advertise-exit-node
   ```
2. Откройте ссылку авторизации из терминала в браузере, войдите в свой аккаунт Tailscale, затем в панели управления Tailscale (**Machines → три точки напротив `rpi-bunker` → Edit route settings**) включите переключатель **Use as exit node**.
3. Узнайте внутренний Tailscale IP платы (формата `100.x.y.z`):
   ```bash
   tailscale ip -4
   ```
4. Настройте фаервол UFW и пробросьте порт **`41641/UDP`** на домашнем роутере на локальный IP Raspberry Pi 5 для прямого P2P-соединения без ретрансляторов DERP:
   ```bash
   sudo ufw allow in on tailscale0
   sudo ufw allow 41641/udp
   sudo ufw allow ssh
   sudo ufw enable
   ```

---

## 5. Развёртывание изолированного бункера на рабочей станции

1. Запустите актуальный установщик **`install-bunker-tailscale-v4.sh`** на рабочей станции Ubuntu:
   ```bash
   sudo bash install-bunker-tailscale-v4.sh
   ```
   Когда скрипт запросит адрес, введите Tailscale IP (`100.x.y.z`) вашей Raspberry Pi 5.
2. При первом запуске откройте ссылку авторизации Tailscale для изолированного узла бункера (`tailscale-bunker`) в браузере.

### Что настраивает установщик автоматически:
* **Сетевой Kill Switch (`bunker`):** весь внешний трафик программ внутри бункера идёт строго через виртуальный интерфейс `tailscale-bunker` на Exit Node; IPv6 полностью отключён, DNS жёстко привязан к `1.1.1.1` и `8.8.8.8` внутри `/etc/netns/bunker/resolv.conf`.
* **Полная изоляция профилей и ключей в папке `~/.bunker-profiles`:**
  * Настройки и сессии **VS Code (Bunker)** хранятся в **`~/.bunker-profiles/vscode`** (`--user-data-dir=~/.bunker-profiles/vscode --password-store="basic"`).
  * Профиль, куки и пароли **Chrome (Bunker)** хранятся в **`~/.bunker-profiles/chrome`** (`--user-data-dir=~/.bunker-profiles/chrome --password-store="basic"`).
  * Системные переменные окружения внутри `in-bunker` переопределены на **`~/.bunker-profiles/secrets/data`** (`XDG_DATA_HOME`) и **`~/.bunker-profiles/secrets/config`** (`XDG_CONFIG_HOME`), а переменные `GNOME_KEYRING_CONTROL`, `SSH_AUTH_SOCK` и `DBUS_SESSION_BUS_ADDRESS` обнулены — приложения в бункере не обращаются к системной связке ключей Ubuntu и не пересекаются с обычными программами.
* **Мосты к локальным Docker-контейнерам (`10.200.1.1`):** порты PostgreSQL (`5433`), Redis (`6380`) и Mailcatcher (`1026`, `1081`) проброшены через виртуальный шлюз `10.200.1.1`, что исключает конфликт с `127.0.0.1` на хосте при запуске `bin/dev-infra up -d`.

---

## 6. Проверка и повседневное использование

* **Проверка состояния бункера:**
  ```bash
  check-bunker
  ```
* **Запуск графических приложений:** используйте ярлыки **VS Code (Bunker)** и **Chrome (Bunker)** из меню приложений.
* **Запуск произвольной команды в бункере из терминала:**
  ```bash
  in-bunker curl -4 -s https://api.ipify.org
  ```
