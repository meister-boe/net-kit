# vpnkit

Свой сервер VLESS + REALITY на 3X-UI: установщик в `/opt` и `vpnctl` для пользователей.
Безопасная замена `kit.sh` из 3X-UI KIT, разбор которого лежит в
[docs/kit-sh-audit.md](docs/kit-sh-audit.md).

## Установка

На чистом Debian или Ubuntu (amd64/arm64), от root:

```bash
git clone <ваш репозиторий> vpnkit && cd vpnkit
./install.sh --ip 203.0.113.10 [--sni www.microsoft.com]
```

| Что | Где |
|---|---|
| Панель 3X-UI и Xray, версия из `versions.env` | `/opt/3x-ui/<версия>/`, ссылка `current` |
| vpnctl | `/opt/vpnkit/`, ссылка `/usr/local/sbin/vpnctl` |
| База и рабочие файлы панели | `/var/lib/x-ui/` (пользователь `xui`) |
| Порт, путь, логин, токен API | `/etc/vpnkit/vpnkit.env` (root, 600) |
| nginx: 443 → REALITY | `/etc/nginx/vpnkit-stream.conf` |

Схема: клиент → `IP:443` (nginx stream, читает SNI, TLS не снимает, передаёт адрес
клиента через proxy_protocol) → Xray VLESS+REALITY на `127.0.0.1` → интернет.
Панель слушает только `127.0.0.1`, вход через SSH-туннель — команду печатает установщик.

## Удаление

```bash
./install.sh --uninstall          # код и служба; клиенты, ключи и xui остаются
./install.sh --uninstall --purge  # всё, включая базу клиентов и пользователя xui
```

Без `-y` спрашивает подтверждение. Повторный `./install.sh` после `--uninstall`
подхватывает клиентов: их ссылки продолжают работать. Пакеты apt и копии в
`/root/vpnkit-backups` не удаляются.

## Пользователи

```bash
vpnctl user add alice --gb 50 --days 30 --devices 3   # ссылка vless:// и QR
vpnctl user list
vpnctl user link alice
vpnctl user limit alice --gb 100 --days 0             # 0 – без ограничения
vpnctl user off alice / vpnctl user on alice
vpnctl user del alice
vpnctl check                                          # службы, порты, права, маскировка
vpnctl backup --recipient age1...                     # копия, зашифрованная age
```

Ключ для копий создаётся на своём компьютере: `age-keygen -o vpnkit.key`, в
`--recipient` идёт открытая часть. Расшифровка: `age -d -i vpnkit.key файл | tar -xz`.

## Обновление 3X-UI

Самообновления нет. Новая версия: поменять `XUI_VERSION` и суммы в `versions.env`
(сверив с `.sha256` на странице релиза), прогнать `make test`, затем на сервере
`git pull && ./install.sh`. Старая версия остаётся в `/opt/3x-ui/<версия>/`, откат —
вернуть `versions.env` и запустить установщик снова.

## Тест

```bash
make test
```

Чистый Debian в Docker: установка, пользователь, настоящий HTTPS-трафик через
`nginx:443 → REALITY` клиентом Xray по выданной ссылке, лимиты, выключение,
`check`, зашифрованная копия с расшифровкой, удаление, повторная установка,
`--uninstall` с сохранением клиентов и `--purge` с чистой переустановкой.

```bash
make test-systemd
```

То же в контейнере с systemd в роли PID 1 (как на VPS), плюс: юнит `x-ui` от
`xui` с `ProtectSystem=strict` и другими ограничениями, запрет записи в `/opt`
из службы, `restart`, восстановление после `kill -9`, автозапуск после перезагрузки
контейнера. Контейнеру нужен `--privileged` для systemd и пространств имён юнита;
он удаляется после теста (`KEEP=1` – оставить для разбора).

## Чем отличается от kit.sh

| Угроза в kit.sh | Здесь |
|---|---|
| Автообновление: код автора ночью от root | Нет таймеров и самообновления; версии закреплены в репозитории |
| Токен API в argv `curl` | Токен идёт в curl через stdin (`-K -`) |
| Неподписанный changelog в терминал root | В сеть не ходит; вывод из панели чистится от управляющих символов |
| Неподписанный VERSION с main | Версия и SHA256 архива — в `versions.env` под вашим git |
| Незашифрованная копия, без ротации | Только `age` на открытый ключ, хранится 5 последних |
| Панель может слушать наружу | Панель на 127.0.0.1; `check` проверяет панель и Xray всегда |
| Маяк на GitHub при каждой команде | Сетевых обращений нет, кроме `check` к сайту маскировки |
| `source` env-файлов от root | env читается как KEY=VALUE, не исполняется |
| Тихий откат https → http | Одна схема: http на loopback, снаружи — только SSH |
| Права без владельца | `check` сверяет режим и владельца |
| Панель от root | Панель и Xray работают от `xui` с ограничениями systemd |

Ограничение: при установке пароль панели на мгновение виден в `ps` — `x-ui setting`
принимает его только аргументом.
