# Руководство: Изолированный сетевой бункер на базе Tailscale Exit Node (Raspberry Pi 5 / VPS)

## 0. Рекомендуемая аппаратная конфигурация

Оптимальный выбор под роль домашнего **Tailscale Exit Node** — **Raspberry Pi 5 (версия с 2 ГБ RAM)**:

* **Почему Raspberry Pi 5:** процессор имеет аппаратное ускорение криптографии, благодаря чему скорость шифрованного туннеля WireGuard/Tailscale достигает **700–900+ Мбит/с** (не режет гигабитный домашний интернет).
* **Почему 2 ГБ RAM:** операционная система *Raspberry Pi OS Lite* без графической оболочки и демон `tailscaled` потребляют суммарно **менее 200 МБ ОЗУ**, поэтому 2 ГБ хватает с десятикратным запасом — переплачивать за 4 ГБ или 8 ГБ не требуется.
* **Что взять в комплект для надёжной работы 24/7:**
  1. **Оригинальный блок питания Raspberry Pi 27W USB-C Power Supply (5V / 5A)** — исключает просадки напряжения и зависания сети.
  2. **microSD-карта класса A1/A2 или High Endurance на 16–32 ГБ** (например, SanDisk High Endurance, SanDisk Extreme или Samsung EVO Plus).
  3. **Охлаждение:** фирменный активный кулер (*Raspberry Pi Active Cooler*) либо массивный пассивный алюминиевый корпус-радиатор.
  4. **Патч-корд (Ethernet-кабель Cat 5e / Cat 6)** для прямого подключения платы к роутеру по проводу.

---

## 1. Подготовка новой Raspberry Pi 5 с нуля (до первого подключения по SSH)

Если вы только распаковали Raspberry Pi 5 и у вас нет монитора с клавиатурой для неё:

### Шаг 1. Запись операционной системы на microSD-карту
1. Вставьте microSD-карту в картридер вашего основного компьютера.
2. Скачайте и запустите официальную утилиту **Raspberry Pi Imager** (`sudo apt install rpi-imager` в Ubuntu/Zorin OS или с сайта `raspberrypi.com/software`).
3. Нажмите **Choose Device** → выберите **Raspberry Pi 5**.
4. Нажмите **Choose OS** → **Raspberry Pi OS (other)** → выберите **Raspberry Pi OS Lite (64-bit)** (версия без графического рабочего стола — идеальна для сервера, работает быстрее и меньше нагружает карту памяти).
5. Нажмите **Choose Storage** → выберите вашу microSD-карту.

### Шаг 2. Преднастройка SSH и пользователя до прошивки
1. Нажмите **Next** — появится окно с предложением применить настройки ОС (*OS Customisation*). Нажмите **Edit Settings**.
2. Во вкладке **General**:
   * **Set hostname:** укажите `rpi-bunker` (по этому имени к плате можно будет подключаться по сети).
   * **Set username and password:** задайте логин (например, `pi`) и надёжный пароль.
   * **Configure wireless LAN:** **не включайте**, так как плата будет подключена по кабелю (проводное соединение надёжнее и быстрее Wi-Fi).
3. Во вкладке **Services**:
   * Включите галочку **Enable SSH** и выберите **Use password authentication** (или вставьте ваш публичный SSH-ключ).
4. Нажмите **Save** → **Yes** → дождитесь окончания записи и проверки карты.

### Шаг 3. Первый запуск и подключение по SSH
1. Вставьте microSD-карту в Raspberry Pi 5, подключите **сетевой кабель (Ethernet)** от роутера и в последнюю очередь подайте питание.
2. Подождите 1–2 минуты, пока система выполнит первичную инициализацию и расширит файловую систему.
3. Подключитесь с основного компьютера по SSH:
   ```bash
   ssh pi@rpi-bunker.local
   ```
   *(Если имя `.local` не резолвится, посмотрите выданный плате IP-адрес в списке подключённых клиентов вашего роутера, например `192.168.1.50`, и подключитесь по нему: `ssh pi@192.168.1.50`.)*

### Шаг 4. Базовое обновление и защита SD-карты от износа
После входа по SSH обновите систему и перенесите временные логи в оперативную память (`tmpfs`), чтобы продлить срок службы карты памяти:

```bash
sudo apt-get update && sudo apt-get full-upgrade -y
echo 'tmpfs /var/log tmpfs defaults,noatime,nosuid,mode=0755,size=100m 0 0' | sudo tee -a /etc/fstab
```

---

## 2. Настройка Raspberry Pi 5 (или VPS) в роли Tailscale Exit Node

### Шаг 1. Включение маршрутизации пакетов (IP Forwarding)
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
1. Откройте ссылку авторизации из терминала в браузере.
2. В веб-консоли Tailscale (**Machines**) нажмите `...` напротив вашей Raspberry Pi 5 → **Edit route settings...** → включите **Use as exit node** и нажмите **Save**.
3. Там же в меню `...` выберите **Disable key expiry**, чтобы ключ не истекал каждые 180 дней.

### Шаг 3. Настройка фаервола (UFW) на Raspberry Pi 5
```bash
sudo apt-get install -y ufw
sudo ufw default deny incoming
sudo ufw default allow outgoing

# Разрешаем SSH и порт WireGuard
sudo ufw allow 22/tcp
sudo ufw allow 41641/udp
sudo ufw allow in on tailscale0

# Разрешаем транзитный трафик из бункера в интернет через кабель (eth0)
NETDEV=$(ip -o route get 8.8.8.8 | cut -f 5 -d " ")
sudo ufw route allow in on tailscale0 out on "$NETDEV"
sudo ufw route allow in on "$NETDEV" out on tailscale0

sudo ufw --force enable
```

### Шаг 4. Автоперезапуск и ночные автообновления
```bash
# Гарантированный перезапуск tailscaled при сбое
sudo mkdir -p /etc/systemd/system/tailscaled.service.d
sudo tee /etc/systemd/system/tailscaled.service.d/restart.conf >/dev/null <<'EOF'
[Service]
Restart=always
RestartSec=5s
EOF
sudo systemctl daemon-reload && sudo systemctl enable --now tailscaled

# Автоматические обновления безопасности и ночная перезагрузка в 04:00 при обновлении ядра
sudo apt-get install -y unattended-upgrades
sudo tee /etc/apt/apt.conf.d/51auto-reboot >/dev/null <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
sudo systemctl enable --now unattended-upgrades
```

---

## 3. Проброс порта `41641/UDP` на домашнем роутере (для прямого P2P-канала)

Чтобы бункер соединялся с Raspberry Pi 5 напрямую по WireGuard без серверов-ретрансляторов (DERP):

1. Узнайте локальный IP и MAC-адрес кабельного интерфейса на Raspberry Pi 5:
   ```bash
   ip -br addr show eth0 && ip -br link show eth0
   ```
2. В панели роутера в разделе **DHCP Reservation / Статическая аренда** закрепите этот IP (например, `192.168.1.50`) за MAC-адресом Raspberry Pi 5.
3. В разделе **Port Forwarding / Переадресация портов** создайте правило:
   * **Внешний порт:** `41641`
   * **Внутренний IP:** IP вашей Raspberry Pi 5 (`192.168.1.50`)
   * **Внутренний порт:** `41641`
   * **Протокол:** строго **`UDP`**

---

## 4. Развёртывание бункера на рабочем компьютере и диагностика

1. Узнайте Tailscale IP вашей Raspberry Pi 5 (`100.x.x.x`):
   ```bash
   tailscale ip -4
   ```
2. На рабочем компьютере запустите скрипт установки `install-bunker-tailscale-v2.sh` и введите этот IP (`100.x.x.x`).
3. Проверить статус прямого соединения (`direct` вместо `relay`), внешний IP и мосты Docker можно в любой момент командой:
   ```bash
   check-bunker
   ```
