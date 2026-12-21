# AGENTS.md

Репозиторий установщика изолированного сетевого «бункера» (network namespace + tun2socks + gost).

## Структура

- `install-bunker.sh` — единый источник правды. Генерирует все системные скрипты
  через heredoc'и: `/usr/local/bin/{bunker-up,bunker-down,in-bunker,bunker-browser,check-bunker}`,
  `/usr/local/bunker-bin/xdg-open`, `/etc/bunker/proxy.conf`, `/etc/sudoers.d/bunker-nopasswd`,
  `.desktop`-ярлыки. Запуск: `bash install-bunker.sh` от обычного пользователя.
- `check-bunker.sh`, `update-bunker-icons.sh` — вспомогательные скрипты (стоят в системе отдельно).
- `install-bunker-tailscale.sh` — параллельная ветка установщика: бункер через
  Tailscale exit node вместо HTTP-прокси. Версионируется так же
  (коммиты `tailscale-vN`, HEAD = последняя версия).
- `snapshots/` — слепки живой системы (`bunker-snapshot*.txt`), креды замаскированы.
- `CHANGELOG.md` — что менялось в каждой версии и зачем.

## Версионирование

- Одна версия = один коммит `vN`. Файл `install-bunker.sh` в HEAD всегда равен
  содержимому последней версии.
- Исторические версии живут только в git-истории (`git show vN:install-bunker.sh`),
  файлов `install-bunker-v*.sh` в репо нет.
- При конфликте в `install-bunker.sh` смотри `CHANGELOG.md` и `git log -p` —
  выбирай сторону осознанно, не механически.

## Правила изменений

- Не ломай формат ввода прокси `HOST:PORT:USER:PASS` без явного запроса.
- `bunker-up.sh` должен `source /etc/bunker/proxy.conf` — не хардкодить прокси.
- Порты Docker-мостов: `6379 5433 6380 1026 1081` (Redis, Postgres, Mailcatcher).
- В `in-bunker` обязательны `MISE_*`, `XDG_DATA_HOME/XDG_CONFIG_HOME` →
  `~/.bunker-profiles/secrets`, `GEM_HOME`/`GEM_PATH` — это связка mise + Ruby LSP.
- Heredoc'и для скриптов с переменными — `<<'EOF'` (без экспансии),
  для файлов с подстановкой `${REAL_HOME}` и т.п. — `<<EOF`.

## Проверка после правок

```bash
bash -n install-bunker.sh
```

И сверить, что heredoc-блоки генерируют ожидаемые файлы (можно извлечь и сравнить
с `/home/alex/bunker-snapshot.txt`, если он актуален).
