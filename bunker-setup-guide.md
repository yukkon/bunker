# Полное руководство по настройке и эксплуатации изолированной среды (Bunker) в Linux

Этот документ содержит структурированную выжимку всего нашего диалога: объяснение принципов работы сетевой изоляции, пошаговые решения всех возникших проблем (DNS, IPv6, Docker-порты, Ruby LSP, перехват ссылок, визуальная маркировка) и готовые команды для управления и диагностики.

---

## 1. Как работает сетевая изоляция (Network Namespace)

Сами программы (Chrome, VS Code, Claude Code, Ruby, Node.js) не знают о существовании бункера и не выбирают сеть самостоятельно — их принудительно помещает в изолированное сетевое пространство (`network namespace`) само ядро Linux в момент запуска:

1. **Изоляция через `ip netns`:** В Linux у каждого процесса есть системная метка привязки к сетевому пространству. По умолчанию программы попадают в основное пространство хоста, где видны физические карты (`enp196s0`, `wlp195s0`) и мосты Docker.
2. **Подмена при старте:** При запуске через `ip netns exec bunker ...` ядро переключает сетевой контекст процесса на пространство `bunker` ещё до загрузки кода программы.
3. **Наследование дочерними процессами:** Любые новые окна, вкладки, встроенные терминалы VS Code, MCP-серверы и тестовые браузеры (Playwright / Puppeteer / Chrome DevTools MCP) наследуют сетевое пространство родителя.
4. **Безальтернативный маршрут:** Внутри `bunker` существует только один маршрут по умолчанию (`default dev tun0`), отправляющий весь трафик в туннель прокси (`188.126.25.157`). Реальных сетевых карт в поле зрения процессов не существует.

---

## 2. Диагностика и проверка изоляции

### Проверка из основного терминала с помощью обёртки `bunker-run`
* **Сетевые интерфейсы (должны быть только `lo`, `tun0`, `veth-bunker` без IPv6):**
  ```bash
  bunker-run ip -c a
  ```
* **Таблица маршрутизации:**
  ```bash
  bunker-run ip route
  ```
* **Открытые локальные порты (мосты внутри бункера):**
  ```bash
  bunker-run ss -tulpn
  ```
* **Проверка внешнего IP через прокси и работы DNS:**
  ```bash
  bunker-run curl -s https://api.ipify.org && echo ""
  ```
* **Сводная диагностика одной командой:**
  ```bash
  bunker-run bash -c 'echo "=== ИНТЕРФЕЙСЫ ===" && ip -br a && echo -e "\n=== МАРШРУТЫ ===" && ip route && echo -e "\n=== ПОРТЫ ===" && ss -tuln && echo -e "\n=== ВНЕШНИЙ IP ===" && curl -s https://api.ipify.org && echo ""'
  ```

### Проверка завершения фоновых процессов бункерного VS Code
```bash
ps aux | grep vscode-bunker | grep -v grep
# Принудительное завершение при необходимости:
pkill -f "vscode-bunker"
```

---

## 3. Универсальный запуск любых программ в бункере (`bunker-run`)

Скрипт `/usr/local/bin/bunker-run` позволяет запускать любую консольную команду или GUI-приложение в изолированной сети:

```bash
sudo tee /usr/local/bin/bunker-run >/dev/null <<'EOF'
#!/bin/bash
if [ $# -eq 0 ]; then
  echo "Использование: bunker-run <команда и аргументы>"
  exit 1
fi

ip netns list | grep -q "^bunker" || sudo /usr/local/bin/bunker-up.sh

exec sudo ip netns exec bunker sudo -u "$USER"   DISPLAY="$DISPLAY"   XAUTHORITY="$XAUTHORITY"   WAYLAND_DISPLAY="$WAYLAND_DISPLAY"   XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR"   PATH="/usr/local/bunker-bin:$HOME/.local/share/mise/shims:$PATH"   BROWSER="/usr/local/bin/bunker-browser"   "$@"
EOF
sudo chmod +x /usr/local/bin/bunker-run
```

### Примеры использования `bunker-run`
* Интерактивный терминал внутри бункера: `bunker-run bash`
* Клонирование репозитория или запуск скрипта через прокси: `bunker-run git clone ...`
* Запуск GUI-приложения, которое уже открыто в основной системе (нужен отдельный профиль):
  * Telegram: `bunker-run telegram-desktop -workdir ~/.telegram-bunker`
  * Firefox: `mkdir -p ~/.firefox-bunker && bunker-run firefox --no-remote --profile ~/.firefox-bunker`

> **Важно:** Snap и Flatpak приложения могут обходить `ip netns`, так как общаются с фоновым демоном снаружи. Используйте классические `.deb`-пакеты или бинарники.

---

## 4. Решённые технические проблемы при настройке стека разработки

### 4.1. Полноценный UDP+TCP DNS для Node.js, Shopify CLI и `cloudflared`
* **Проблема:** `bin/dev` падал с ошибкой `getaddrinfo EAI_AGAIN accounts.shopify.com`, так как Node.js (`c-ares`) делает DNS-запросы по UDP, игнорируя `options use-vc`.
* **Решение:** Внутри пространства `bunker` запущен `dnsproxy` на `127.0.0.1:53`, принимающий UDP/TCP запросы и отправляющий их наружу по TCP (`tcp://8.8.8.8:53`, `tcp://1.1.1.1:53`) через туннель прокси.

### 4.2. Отключение IPv6 внутри бункера (исправление зависания RSpec и `localhost`)
* **Проблема:** В Linux `localhost` по умолчанию резолвится в IPv6 (`::1`), а мосты `gost` слушали только IPv4 (`127.0.0.1`), из-за чего тесты и клиенты зависали в ожидании таймаута.
* **Решение:** Отключение IPv6 внутри пространства `bunker` при старте:
  ```bash
  ip netns exec bunker sysctl -w net.ipv6.conf.all.disable_ipv6=1
  ip netns exec bunker sysctl -w net.ipv6.conf.default.disable_ipv6=1
  ```
* **Примечание по Mailcatcher:** Снаружи бункера веб-интерфейс доступен по `http://[::1]:1081/`, а внутри **Chrome (Bunker)** — по IPv4: `http://localhost:1081/` или `http://127.0.0.1:1081/`.

### 4.3. Проброс локальных Docker-контейнеров (`dev-infra`) внутрь бункера
Поскольку демон `dockerd` работает на основном хосте, порты контейнеров пробрасываются внутрь бункера через связку `gost` (`10.200.1.1` ↔ `127.0.0.1`) с разрешением в `ufw` на интерфейсе `veth-host`:
* **PostgreSQL:** порт `5433` (`DB_HOST=localhost`, `DB_PORT=5433`)
* **Redis:** порт `6380` (`REDIS_URL=redis://localhost:6380/1`)
* **Mailcatcher:** порты `1026` (SMTP) и `1081` (Web UI)

> **Совет:** Если при прерывании `bin/rspec` через `Ctrl + C` в PostgreSQL зависла транзакция и следующий прогон останавливается на `create(:shop)`, перезапустите контейнер БД: `docker restart popup_app_dev-postgres-1`.

### 4.4. Настройка Ruby LSP с менеджером версий `mise`
* **Проблема:** При запуске VS Code из графического меню Zorin OS расширение `Ruby LSP` не видело `mise` в системном `PATH` и не находило `Gemfile` в подпапке `web/`.
* **Решение в `~/.vscode-bunker/User/settings.json`:**
  ```json
  {
    "rubyLsp.rubyVersionManager": {
      "identifier": "mise",
      "miseExecutablePath": "/home/alex/.local/bin/mise"
    },
    "rubyLsp.bundleGemfile": "${workspaceFolder}/web/Gemfile"
  }
  ```

### 4.5. Авторизация в MCP-серверах и тестовые браузеры Claude
* **MCP-серверы:** Настройки `~/.claude.json` и `~/.claude/` общие, но проходить OAuth-авторизацию нужно **внутри бункера**, чтобы токен привязался к IP прокси и ссылка открылась в бункерном браузере.
* **Playwright / Puppeteer / Chrome DevTools MCP:** При запуске из бункерного VS Code тестовый браузер автоматически наследует сеть бункера и использует временный профиль в `/tmp`, не затрагивая основную сеть.

---

## 5. Перехват ссылок из бункерного терминала в Chrome (Bunker)

Чтобы ссылки при клике в терминале VS Code (Bunker) и OAuth-авторизации открывались **строго в Chrome (Bunker)**, не меняя браузер по умолчанию в остальной системе:

1. **Перехватчик `/usr/local/bunker-bin/xdg-open` (с сбросом D-Bus, чтобы не цепляться к обычному Chrome):**
   ```bash
   sudo mkdir -p /usr/local/bunker-bin && sudo tee /usr/local/bunker-bin/xdg-open >/dev/null <<'EOF'
   #!/bin/bash
   unset DBUS_SESSION_BUS_ADDRESS
   exec google-chrome --user-data-dir="/home/alex/.chrome-bunker" --load-extension="/home/alex/.chrome-bunker-theme" --no-first-run "$@" >/dev/null 2>&1 &
   EOF
   sudo chmod +x /usr/local/bunker-bin/xdg-open
   ```
2. **Подключение в `~/.vscode-bunker/User/settings.json`:**
   В `terminal.integrated.env.linux` добавлен путь `/usr/local/bunker-bin` в начало `PATH` и переменная `"BROWSER": "/usr/local/bin/bunker-browser"`.

---

## 6. Визуальная маркировка окон и ярлыков

Чтобы никогда не путать изолированные окна с обычными:
1. **VS Code (Bunker) (`~/.vscode-bunker/User/settings.json`):**
   * Заголовок окна: `"window.title": "🛡️ [BUNKER] ${dirty}${activeEditorShort}${separator}${rootName}"`
   * Бордово-красная тема верхней и нижней панелей (`#7F1D1D` / `#450A0A`).
2. **Chrome (Bunker) (`~/.chrome-bunker-theme/manifest.json`):**
   * Распакованная локальная тема расширения с точным бордово-красным цветом `#7F1D1D` для рамки и `#991B1B` для панели инструментов (подключается флагом `--load-extension=/home/alex/.chrome-bunker-theme`).
3. **Иконки меню Zorin OS (`~/.local/share/icons/hicolor/128x128/apps/`):**
   * Сгенерированы отдельные PNG-иконки `chrome-bunker.png` и `vscode-bunker.png` с красным кольцом и значком щита, прописанные в `~/.local/share/applications/chrome-bunker.desktop` и `vscode-bunker.desktop`.

---

## 7. Резервные установочные скрипты

* **`install-bunker-v26.sh`** — полный автономный установщик всего окружения с нуля (интерактивный ввод прокси `HOST:PORT:USER:PASS`, `tun2socks`, `gost`, `dnsproxy`, отключение IPv6, проброс портов Docker `5433/6380/1026/1081`, настройка `mise` для Ruby LSP, перехватчик ссылок `xdg-open`, бордовая тема Chrome и PNG-иконки со щитом).
