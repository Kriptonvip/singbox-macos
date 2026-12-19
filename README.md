# sing-box macOS kit

Локальный sing-box, loopback web-панель для статуса/проверки узлов/стран и автоматическое обновление BlancVPN VLESS Reality TCP Vision.

## Совместимость

- Intel x86_64: macOS 10.13 High Sierra и новее (используется upstream legacy-бинарник).
- Apple Silicon arm64: macOS 11 Big Sur и новее.
- Shell installer использует только системные `sh`, `curl`, `tar`, Ruby и launchd. На системах без WEBrick пытается поставить gem пользователя.
- Не включает TUN/VPN всего компьютера. Создаёт локальные SOCKS5 `127.0.0.1:1080` и HTTP `127.0.0.1:8080`; приложения подключаются к ним вручную или через отдельный профиль прокси.
- Clash-compatible control API слушает только loopback `127.0.0.1:9090`; web-панель `127.0.0.1:8765`. Для другого устройства использовать SSH-туннель, не открывать порты в LAN/Internet.

Проверенная конфигурация проекта рассчитана на VLESS + Reality + TCP + Vision. Другие протоколы/транспорты скрипт отклоняет, не подменяя конфигурацию.

## Установка

Скачай/клонируй этот каталог на Mac и выполни:

```sh
cd singbox-macos-kit
sh ./install.sh
```

Установщик спросит subscription URL без отображения ввода, проверит допустимый BlancVPN host, запишет ссылку с mode `600`, скачает официальный sing-box бинарник под архитектуру и создаст конфиг в `~/Library/Application Support/sing-box/`. Конфиг, журнал, токен панели и URL подписки не входят в репозиторий.

После установки в браузере на этом Mac: `http://127.0.0.1:8765`. Прокси: SOCKS5 `127.0.0.1:1080`, HTTP `127.0.0.1:8080`.

SSH доступ к панели с другого Mac:

```sh
ssh -N -L 18765:127.0.0.1:8765 USER@MAC
```

Затем открыть `http://127.0.0.1:18765`.

## Проверка и обслуживание

```sh
"$HOME/.local/bin/sing-box" version
"$HOME/.local/bin/sing-box" check -c "$HOME/Library/Application Support/sing-box/config.json"
launchctl list | grep com.codex.sing-box
curl -I http://127.0.0.1:8765/
tail -50 "$HOME/Library/Application Support/sing-box/sing-box.err"
```

Остановка/запуск (от пользователя-владельца, без sudo):

```sh
launchctl unload "$HOME/Library/LaunchAgents/com.codex.sing-box-monitor.plist"
launchctl unload "$HOME/Library/LaunchAgents/com.codex.sing-box.plist"
launchctl load "$HOME/Library/LaunchAgents/com.codex.sing-box.plist"
launchctl load "$HOME/Library/LaunchAgents/com.codex.sing-box-monitor.plist"
```

## Откат / удаление

Installer сохраняет конфиг и прежние plist в `~/Library/Application Support/sing-box/backups/<timestamp>/`. Чтобы остановить службы:

```sh
launchctl unload "$HOME/Library/LaunchAgents/com.codex.sing-box-monitor.plist" 2>/dev/null || true
launchctl unload "$HOME/Library/LaunchAgents/com.codex.sing-box.plist" 2>/dev/null || true
```

Для отката конфигурации скопируй `config.json` из выбранной папки резервной копии обратно в `~/Library/Application Support/sing-box/config.json`, затем загрузи два LaunchAgent. Не удаляй каталог резервных копий до проверки.

## Безопасность

- Не коммить subscription URL, UUID, token-файлы, конфиг с узлами, логи, `.env` и резервные копии.
- Ссылка подписки хранится в `~/.config/sing-box/blanc-subscription.url` с правами `600`.
- LaunchAgent обновляет BlancVPN feed при входе и затем раз в 12 часов. Перед заменой файл конфига сохраняется рядом с конфигом; проверка sing-box выполняется до замены. Поддерживаются только VLESS/Reality/TCP/Vision записи; иные варианты завершают обновление без перезаписи.
- Версию бинарника можно переопределить: `SINGBOX_VERSION=1.14.10 sh ./install.sh`.

## Репозиторий

Перед публикацией проверь `git status`, `git diff --check` и просканируй staged-файлы на `vless://`, UUID, `token`, ключи и URL подписок. Настройки устройств и данные подписок не публиковать.
