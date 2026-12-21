# Changelog

История версий `install-bunker.sh`. Каждая версия — отдельный коммит `vN`,
файл в корне репо всегда соответствует последней версии.

Версий v21, v24, v31, v34, v37–v40 не существовало.

| Версия | Главные изменения |
|---|---|
| v16 | Прокси `HOST:PORT:USER:PASS` на входе; установка `tun2socks`+`gost`; `bunker-up/down.sh`, sudoers NOPASSWD; мост только для Postgres `5433`; DNS через gost `tcp://127.0.0.1:53` |
| v17 | Резолв IP прокси до изоляции; правила UFW/iptables для IP прокси и порта БД; `|| true`-гарды при очистке |
| v18 | Визуал: темы VS Code/Chrome, генерация PNG-иконок, `.desktop` ярлыки Chrome/VS Code/bunker-stop |
| v19 | Фикс генератора PNG (sig-байты), иконка «щит» |
| v20 | + мост Redis `6379`, firewall-правила под него |
| v22 | + `dnsproxy` (полноценный UDP+TCP DNS для Node/Shopify CLI), явное IPv4, чистка pkill tun2socks/dnsproxy |
| v23 | Отключение IPv6 внутри ns (фикс `localhost`), пины версий бинарников, Docker-мосты `5433 6380 1026 1081` (Mailcatcher), `resolv.conf` через `/etc/netns` |
| v25 | Запрет запуска от root/sudo, `sudo -v`, `GOST_UPSTREAM` переменная, улучшенные промпты |
| v26 | Прокси строго `HOST:PORT:USER:PASS` (креды обязательны), +`jq`,`python3-pil` |
| v27 | Детект архитектуры, **mise для Ruby LSP**, `xdg-open` перехватчик, `check-bunker`, `bunker-run`, системные desktop-ярлыки, тема Chrome `#7F1D1D` |
| v28 | Косметическая реструктуризация, amd64 хардкод, `python3-pil` в пакетах |
| v29 | **Переход на SOCKS5-прокси**, сохранение `/etc/bunker/proxy.conf`, появился `in-bunker` |
| v30 | + изоляция XDG (`~/.bunker-profiles/secrets/{data,config}` — вывод секретов из системного keyring), `dbus-x11`, desktop-файлы в `/usr/share/applications` |
| v32 | Переписывание: SOCKS5 через `/etc/bunker/config.env`, **проброс портов через iptables DNAT** (без занятия сокетов на хосте), sudoers → `bunker-nopasswd`, `in-bunker` с XDG-изоляцией |
| v33 | + универсальный `check-bunker` (работает и внутри ns, и с хоста), мелкие фиксы |
| v35 | Креды SOCKS5 захардкожены вверху файла, `/etc/bunker/socks.conf`, **миграция `~/.claude` в бункер**, `CLAUDE_CONFIG_DIR` |
| v36 | Убран перенос `~/.claude` |
| v41 | Возврат на **HTTP-прокси** `HOST:PORT:USER:PASS`, интерактивный ввод или reuse `proxy.conf`, `route_localnet`, pkill-гарды, DNAT-мосты включая `6379`, консолидированный sudoers, `in-bunker` с `MISE_*`/`GEM_*` env + `XAUTHORITY`, `bunker-run` → симлинк, `check-bunker` с fallback IP-сервисами, python-блок: chrome-тема, VS Code settings (`rubyLSP` mise, `bundleGemfile`), иконки-щиты, системные desktop-файлы |
| v42 | `bunker-up.sh` — проверенные gost-мосты вместо DNAT; `in-bunker` без `XAUTHORITY`, динамический `GEM_PATH`; `check-bunker` +порт 6379; фикс детекта mise под sudo |

## Ключевые вехи

- **v18** — визуальное оформление (темы, иконки, desktop-ярлыки)
- **v22** — `dnsproxy` для полноценного DNS
- **v27** — mise/Ruby LSP, `check-bunker`, `bunker-run`
- **v29** — переход на SOCKS5
- **v30** — XDG-изоляция секретов и keyring
- **v32** — iptables DNAT вместо gost-сокетов для портов
- **v35/v36** — изоляция Claude
- **v41** — возврат к HTTP-прокси + rubyLSP-интеграция
- **v42** — возврат к проверенной gost-схеме мостов портов

## Ветка `install-bunker-tailscale.sh`

Альтернативный установщик: вместо HTTP-прокси трафик бункера идёт через
Tailscale exit node (свой `tailscaled` внутри netns). Коммиты `tailscale-vN`,
файл в HEAD = последняя версия (v10). v1 — базовая версия из файла
`install-bunker-tailscale.sh` без номера; версий v5, v8 не существовало.

| Версия | Главные изменения |
|---|---|
| tailscale-v1 | Базовая версия: tailscaled внутри ns, exit node, IPv6 off, DNAT-мосты портов, красная тема/иконки, `xdg-open`, `bunker-run` |
| tailscale-v2 | Ранний вариант: запрос IP exit node и timezone, gost для портов |
| tailscale-v3 | Крупная переработка: запуск через sudo, интерактивные промпты, изолированный профиль VS Code |
| tailscale-v4 | + `dbus-x11`, изоляция keyring на уровне папки |
| tailscale-v6 | Переписывание: **выделенный `tailscaled` внутри netns bunker**, iptables DNAT-мосты портов Docker, sudoers `bunker-nopasswd`, exit node на Raspberry Pi 5 |
| tailscale-v7 | Универсальный `check-bunker` (работает и внутри ns, и с хоста) |
| tailscale-v9 | Крупная переработка: блок настроек `EXIT_NODE_NAME`/`TAILSCALE_AUTHKEY` вверху файла, автологин tailscaled без браузера |
| tailscale-v10 | Убран перенос `~/.claude`, изоляция профилей и keyring через `~/.bunker-profiles`, правки сообщений |
