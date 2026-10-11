# vpnkit

Свой сервер VLESS + REALITY на 3X-UI: установщик в `/opt` и `vpnctl` для пользователей.
Безопасная замена `kit.sh` из 3X-UI KIT, разбор которого лежит в
[docs/kit-sh-audit.md](docs/kit-sh-audit.md).

## Установка

На чистом Debian или Ubuntu (amd64/arm64), от root:

```bash
git clone <ваш репозиторий> vpnkit && cd vpnkit
./install.sh --ip 203.0.113.10 [--sni addons.mozilla.org] [--xhttp-sni www.samsung.com] \
             [--mtproto-sni www.cloudflare.com] [--vless-enc] [--firewall] [--no-acme] \
             [--site-domain example.org --site-domain www.example.org] [--store-domain store.example.org] \
             [--git-domain git.example.org [--git-ssh-port 2222]] [--app-domain app.example.org]
```

| Что | Где |
|---|---|
| Панель 3X-UI и Xray, версия из `versions.env` | `/opt/3x-ui/<версия>/`, ссылка `current` |
| vpnctl | `/opt/vpnkit/`, ссылка `/usr/local/sbin/vpnctl` |
| База и рабочие файлы панели | `/var/lib/x-ui/` (пользователь `xui`) |
| Порт, путь, логин, токен API | `/etc/vpnkit/vpnkit.env` (root, 600) |
| nginx: 443 по SNI → REALITY или сайт | `/etc/nginx/vpnkit-stream.conf` |
| Сайт-приманка и подписка (80 и 443) | `/etc/nginx/conf.d/vpnkit.conf`, `/var/www/vpnkit/` |
| ACME-клиент lego, версия из `versions.env` | `/opt/lego/<версия>/` |
| Сертификат на IP | `/etc/vpnkit/tls/` (root, 700) |

Четыре подключения, все в одной подписке:

| Протокол | Где | Маскировка |
|---|---|---|
| VLESS + REALITY (TCP, flow vision) | `IP:443/tcp` → nginx → `127.0.0.1` | TLS-рукопожатие чужого сайта (`--sni`, по умолчанию addons.mozilla.org) |
| VLESS + XHTTP + REALITY | `IP:443/tcp` → nginx → `127.0.0.1` | второй сайт (`--xhttp-sni`, по умолчанию www.samsung.com), трафик как HTTP/2 |
| Hysteria2 | `IP:443/udp` напрямую | QUIC, обфускация salamander |
| MTProto для Telegram (`tg://proxy`) | `IP:443/tcp` → nginx → `127.0.0.1` | FakeTLS под `--mtproto-sni` |

nginx stream читает SNI, TLS не снимает и передаёт адрес клиента через proxy_protocol.
XHTTP и Hysteria2 – резерв, если блокируют основной. Hysteria2 работает от `xui` с
одной возможностью `CAP_NET_BIND_SERVICE` (занять UDP 443); с самоподписанным
сертификатом его ссылка закрепляет сертификат по SHA256 (`pinSHA256`).

Защита от DPI и зондирования на обоих подключениях REALITY: четыре shortId разной
длины (в ссылках выдаётся случайный), отказ при сдвиге времени клиента больше 90 с
(повтор записанного рукопожатия), ограничение 64 КБ/с после 1 МБ для не-клиентов,
которых REALITY пересылает на сайт маскировки. `--vless-enc` добавляет на XHTTP
постквантовое шифрование VLESS (ML-KEM-768): его понимают только клиенты на Xray
25.8+, и включается оно для всех на XHTTP сразу, поэтому оно выключено по умолчанию.

Сайт маскировки лучше брать из той же сети (ASN), что и VPS, и не из списка, на
который предупреждает сам Xray (`.ru`, `.ir`, `.cn`, apple, icloud, microsoft) –
установщик и `vpnctl check` об этом напомнят. Сменить SNI на работающем сервере –
повторный `./install.sh --sni … / --xhttp-sni …`; пользователям – обновить подписку.

MTProto обслуживает отдельный процесс `mtg` из того же архива 3X-UI, тоже от `xui`.
Он слушает только `127.0.0.1` и принимает proxy_protocol от nginx. Подключение, не
похожее на Telegram, он прозрачно отдаёт настоящему сайту `--mtproto-sni`. Ссылку
`tg://` выводит `vpnctl user link`. Если позже сменить `--mtproto-sni`, у
существующих пользователей в секрете останется прежний домен.
Запросы к 443 без SNI REALITY (по IP, сканеры, браузер) и к 80 получают обычный
сайт-приманку. Подписка – `https://IP/<секретный путь>/<subId>` через тот же nginx,
сама подписка 3X-UI слушает только `127.0.0.1`.

Сертификат на IP выпускает Let's Encrypt (профиль `shortlived`, ~6 дней) через lego;
таймер `vpnkit-cert` каждые 6 часов вызывает `vpnctl cert renew`, и lego продлевает
сертификат, когда пора. Таймер ничего не скачивает и не обновляет. С `--no-acme`
или на частном IP сертификат самоподписанный – тогда часть приложений не примет
подписку, и пригодятся отдельные ссылки `vpnctl user link имя --all`.
Панель слушает только `127.0.0.1`, вход через SSH-туннель — команду печатает установщик.

## Firewall

`./install.sh --firewall` (или `vpnctl firewall apply`) – своя таблица nftables `inet vpnkit_fw`:
входящие только на порты SSH (из `sshd -T`), 80/tcp, 443/tcp+udp и порты модулей.
`vpnctl firewall open 8443/tcp` / `close …` – добавить или убрать порт. Чужой
`/etc/nftables.conf` с правилами vpnkit не перезаписывает, исходный файл – в `.orig`.

## Сайт-приманка (например, веб-игра)

Вместо заглушки «Coming soon» на IP отдаётся любой статический сайт – например, веб-сборка
игры Godot. Выкладка с вашей машины (rsync по SSH, новая версия включается атомарно):

```bash
VPNKIT_HOST=root@203.0.113.10 VPNKIT_SSH="-i ~/.ssh/key -o IdentitiesOnly=yes" \
  tools/site-push.sh ./web
```

На сервере: `vpnctl site` – текущая версия, `vpnctl site rollback` – откат,
`vpnctl site default` – вернуть заглушку; хранятся три последние версии. Для Godot nginx
отдаёт заголовки COOP/COEP (многопоточность), сжимает `.wasm`, не кэширует `index.html`
и service worker; порт 80 переводит на HTTPS (путь проверки Let's Encrypt открыт).

## Домены и магазин APK

`--site-domain` (можно несколько) – тот же сайт на своих доменах, `--store-domain` – отдельный
поддомен со страницей скачивания сборок для Android (`.apk`) и Windows (`.exe`). У доменов один общий сертификат Let's Encrypt
(90 дней, продлевает тот же таймер). Запрашивается он только для доменов, уже указывающих на
сервер, а добавленный позже домен перевыпускает сертификат сам. До выпуска сертификат
самоподписанный. Подписка на доменах не отдаётся – только по IP. Повторный `./install.sh`
без флагов сохраняет домены.

Магазин – раздел на каждое приложение (`store.example.org/#ИМЯ`), у раздела свои релизы и
откат, выкладка одного не трогает другие. ИМЯ лучше брать как у приложения галереи: тогда у
раздела его название, а в карточке галереи – ссылки «Android» и «Windows».

```bash
VPNKIT_HOST=root@203.0.113.10 VPNKIT_SSH="-i ~/.ssh/key -o IdentitiesOnly=yes" \
  tools/site-push.sh --store vocalist ./build/apk     # game-1.2.apk и/или Game.exe
```

Страницу сервер пишет сам: кнопка «Download for Android» или «… Windows», имя, размер и
SHA-256 каждого `.apk` и `.exe` (имена – только латиница, цифры, `. _ -`); сборки с `debug` в
имени помечены как тестовые – релизная с другим ключом потребует переустановки. Оба типа
отдаются как вложение. Windows-сборка без подписи кода – SmartScreen при первом запуске
предупредит о неизвестном издателе. На сервере: `vpnctl store` – разделы,
`vpnctl store rollback ИМЯ`, `vpnctl store del ИМЯ`. Магазин в прежней раскладке (один релиз
на всё) установщик переносит в `/var/www/vpnkit-store/legacy`, ничего не удаляя.

Сборки игры одной командой – `web/` на сайт и в приложение галереи, `android/*.apk` и
`windows/*.exe` в раздел магазина (имя – по каталогу игры или `GAME_NAME`); часть, у которой
SHA-256 файлов совпадают с текущим релизом на сервере, пропускается:

```bash
VPNKIT_HOST=root@203.0.113.10 VPNKIT_SSH="-i ~/.ssh/key -o IdentitiesOnly=yes" \
  tools/game-push.sh ~/games/brick-racing
```

## Галерея веб-приложений

`--app-domain app.example.org` – галерея: на `app.example.org` карточки приложений, а каждое
приложение живёт на своём поддомене `ИМЯ.example.org`. Так у него свои разрешения браузера
(микрофон, камера), хранилище, cookie и service worker – приложения друг друга не видят.
Нужна DNS-запись `*` на сервер; домен нового приложения при первой выкладке сам попадает в
общий сертификат. Имена, занятые сайтом, магазином, git и галереей, не принимаются.

Название и иконка карточки – из манифеста (`manifest.webmanifest` у PWA,
`index.manifest.json` у Godot), иначе из `<title>`. Заголовки и кэш – как у сайта:
многопоточные сборки Godot работают, service worker и манифест не кэшируются.

```bash
VPNKIT_HOST=root@203.0.113.10 VPNKIT_SSH="-i ~/.ssh/key -o IdentitiesOnly=yes" \
  tools/site-push.sh --app vocalist ./build/web     # → https://vocalist.example.org/
```

На сервере: `vpnctl app` – список с адресами, `vpnctl app rollback ИМЯ`, `vpnctl app del ИМЯ`.

## Forgejo (свой git)

`--git-domain git.example.org` ставит Forgejo версии из `versions.env` (бинарник по
SHA256, как 3X-UI и lego):

| Что | Где |
|---|---|
| Бинарник | `/opt/forgejo/<версия>/`, ссылка `current` |
| Репозитории, база SQLite, ключи SSH-сервера | `/var/lib/forgejo/` (пользователь `forgejo`) |
| Настройки | `/etc/forgejo/app.ini` (root:forgejo 640, служба не меняет), секреты – `secrets.env` |

HTTP слушает только `127.0.0.1`, снаружи – через nginx по SNI домена с общим
сертификатом сайта. Git по SSH – встроенный сервер Forgejo на `--git-ssh-port` (2222;
firewall vpnkit открывает его сам): `ssh://forgejo@git.example.org:2222/владелец/репо.git`.
Служба – от `forgejo` без capabilities, `ProtectSystem=strict`, пишет только в
`/var/lib/forgejo`.

Без входа ничего не видно (`REQUIRE_SIGNIN_VIEW`), регистрация закрыта. Почта, проверка
обновлений, федерация, Gravatar и миграции из локальной сети выключены: сама служба
наружу не ходит. Версии нет в подвале страниц.

```bash
vpnctl git admin boe     # администратор, случайный пароль показывается один раз
vpnctl git               # версия, адрес, пользователи
```

`vpnctl check` проверяет службу, адреса и права `app.ini`; `vpnctl backup` кладёт в копию
репозитории и снимок базы Forgejo. `--uninstall` останавливает Forgejo и убирает
`/opt/forgejo`, но оставляет репозитории. `--purge` удаляет и их.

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
vpnctl user add alice --gb 50 --days 30 --devices 3   # подписка одной ссылкой и QR
vpnctl user list
vpnctl user link alice [--all]                        # --all – ещё и ссылки vless://
vpnctl user limit alice --gb 100 --days 0             # 0 – без ограничения
vpnctl user off alice / vpnctl user on alice
vpnctl user del alice
vpnctl check                                          # службы, порты, права, сертификат, маскировка
vpnctl cert [renew --now]                             # статус или продление сертификата
vpnctl cert sync                                      # передать сертификат Xray (делается сам)
vpnctl rotate                                         # новые ключи и shortId REALITY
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

Чистый Debian в Docker: установка, пользователь, настоящий HTTPS-трафик по каждой
из трёх ссылок (REALITY, XHTTP, Hysteria2) клиентом Xray, лимиты, выключение,
`check`, зашифрованная копия с расшифровкой, удаление, повторная установка,
`--uninstall` с сохранением клиентов и `--purge` с чистой переустановкой.

```bash
make test-systemd
```

То же в контейнере с systemd в роли PID 1 (как на VPS), плюс: юнит `x-ui` от
`xui` с `ProtectSystem=strict` и другими ограничениями, запрет записи в `/opt`
из службы, `restart`, восстановление после `kill -9`, автозапуск после перезагрузки
контейнера. Пакеты Debian из `install.sh` стоят в тестовых образах заранее, поэтому
шаг apt тестами не проверяется. Контейнеру нужен `--privileged` для systemd и пространств имён юнита;
он удаляется после теста (`KEEP=1` – оставить для разбора).

```bash
make live VPN_USER=имя VPNKIT_HOST=root@IP VPNKIT_SSH="-i ~/.ssh/ключ -o IdentitiesOnly=yes"
```

Настоящий сервер глазами клиента, ничего на нём не меняя: `vpnctl check`, ссылки и
подписка существующего пользователя, трафик по каждому протоколу локальным Xray (серия из
8 соединений, выход через IP сервера, чей DNS видят сайты, скорость; `VPNKIT_LIVE_SPEED=0` –
без замера), сайты на всех доменах сертификата. Протокол, который не прошёл, проверяется ещё
и с самого сервера: работает там – это предупреждение «режет сеть по пути», нет – ошибка
сервера. Серия, а не один запрос: REALITY по пути режут не сразу, а после нескольких соединений.
Клиент привязан к интерфейсу маршрута по умолчанию (`VPNKIT_LIVE_IFACE` – другой, пустой –
без привязки): Happ и другие клиенты с TUN иначе пропускают проверку через свой туннель.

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
