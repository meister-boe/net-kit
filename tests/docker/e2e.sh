#!/usr/bin/env bash
# e2e.sh – сквозной тест vpnkit в контейнере: установка, пользователи, настоящий
# трафик через nginx:443 → REALITY, проверка, резервная копия, повторная установка.
set -Eeuo pipefail

PASS=0
inst() { /src/install.sh ${VPNKIT_OFFLINE:+--offline-dir "$VPNKIT_OFFLINE"} "$@"; }
step() { printf '\n\033[1m--- %s\033[0m\n' "$*"; }
pass() { printf '\033[32mPASS\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf '\033[31mFAIL\033[0m %s\n' "$*"; exit 1; }
expect() { # описание команда...
  local d=$1; shift
  if "$@"; then pass "$d"; else fail "$d"; fi
}
api_list() { # сырой список клиентов через vpnctl-библиотеку
  bash -c '. /opt/vpnkit/lib/common.sh; read_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"; api GET clients/list' |
    jq -c 'if type == "array" then . else .clients end'
}
# eventually СЕКУНД команда... – ждёт, пока команда не пройдёт (nginx -s reload асинхронный и т. п.).
eventually() { local t=$1; shift; for _ in $(seq "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
field() { api_list | jq -r --arg e "$1" "map(select(.email == \$e))[0].$2"; }

step "Установка"
# Домены сайта для теста: в контейнере их «DNS» – /etc/hosts.
grep -q game.test /etc/hosts || echo "127.0.0.1 game.test www.game.test store.game.test git.game.test app.game.test brick-racing.game.test notes.game.test updates.game.test" >>/etc/hosts
inst --ip 127.0.0.1 --site-domain game.test --site-domain www.game.test --git-domain git.game.test --app-domain app.game.test --mask-domain updates.game.test
expect "vpnctl в PATH" command -v vpnctl
expect "3X-UI в /opt" test -x /opt/3x-ui/current/x-ui
expect "панель работает от xui" pgrep -u xui -f '^/opt/3x-ui/current/x-ui'
expect "ни панель, ни Xray не работают от root" bash -c '! pgrep -u root -f "^(/opt/3x-ui/|/var/lib/x-ui/bin/)"'
expect "vpnkit.env: 600 root" bash -c '[[ $(stat -c "%a %U" /etc/vpnkit/vpnkit.env) == "600 root" ]]'
expect "подписка 3X-UI слушает только loopback" bash -c '! ss -Hltn | awk "{print \$4}" | grep -Eq "^(\*|0\.0\.0\.0|\[::\]):"$(sed -n "s/^SUB_PORT=//p" /etc/vpnkit/vpnkit.env)"$"'
expect "lego в /opt" test -x /opt/lego/current/lego
expect "Xray не предупреждает о рискованной цели REALITY" bash -c \
  '! { cat /var/log/x-ui/*.log 2>/dev/null; journalctl -u x-ui -q --no-pager 2>/dev/null; } | grep -q "as the target will increase"'
expect "порт 80 переводит на HTTPS" bash -c '[[ $(curl -s -o /dev/null -w "%{http_code} %{redirect_url}" http://127.0.0.1/x) == "301 https://127.0.0.1/x" ]]'
expect "путь ACME на 80 – напрямую, без редиректа" bash -c '[[ $(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/.well-known/acme-challenge/nope) == 404 ]]'

expect "443 по IP – приманка" bash -c 'curl -sk https://127.0.0.1/ | grep -q "Coming soon"'
expect "сертификат самоподписанный на IP (частный адрес)" bash -c 'vpnctl cert | grep -q "issuer=CN *= *127.0.0.1"'
expect "cert renew без ACME ничего не ломает" vpnctl cert renew
inb() { bash -c '. /opt/vpnkit/lib/common.sh; read_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"; api GET "inbounds/get/${!1}"' _ "$1"; }
for k in INBOUND_ID XHTTP_ID; do
  expect "$k: защита REALITY (maxTimediff, limitFallback) и 4 shortId" bash -c 'jq -e "(.streamSettings | if type == \"string\" then fromjson else . end).realitySettings
    | .maxTimediff == 90000 and .limitFallbackDownload.bytesPerSec == 65536 and (.shortIds | length) == 4" >/dev/null' <<<"$(inb $k)"
done
expect "без --vless-enc на XHTTP нет ML-KEM" bash -c 'vpnctl user add probe >/dev/null && ! vpnctl user link probe --all | grep -q "encryption=mlkem"; vpnctl user del probe -y >/dev/null'

step "Пользователь"
vpnctl user add alice --gb 5 --days 30 --devices 2 | tee /tmp/add.out
sub=$(grep -m1 '^https://127.0.0.1/' /tmp/add.out || true)
expect "выдана подписка https://127.0.0.1/…" test -n "$sub"
expect "подписка отвечает через 443 и содержит vless" bash -c 'curl -sk "$0" | base64 -d 2>/dev/null | grep -q "^vless://"' "$sub"
expect "чужой путь подписки – 404" bash -c '[[ $(curl -sk -o /dev/null -w "%{http_code}" "${0%/*}x/${0##*/}") == 404 ]]' "$sub"
expect "чужой subId – не 200" bash -c '[[ $(curl -sk -o /dev/null -w "%{http_code}" "${0%/*}/nosuchid") != 200 ]]' "$sub"
vpnctl user link alice --all >/tmp/links.out
expect "--qr png: PNG с правами 600" bash -c 'vpnctl user link alice --qr png /tmp/q.png >/dev/null &&
  [[ $(head -c 4 /tmp/q.png | od -An -tx1 | tr -d " \n") == 89504e47 && $(stat -c %a /tmp/q.png) == 600 ]]'
expect "--all --qr png: отдельный QR для Telegram" bash -c 'vpnctl user link alice --all --qr=png /tmp/q2.png >/dev/null && test -s /tmp/q2-telegram.png'
expect "--qr dark рисует блоками" bash -c 'vpnctl user link alice --qr dark | LC_ALL=C.UTF-8 grep -q "[█▀▄]"'
expect "--qr none без QR" bash -c '! vpnctl user link alice --qr none | LC_ALL=C.UTF-8 grep -q "[█▀▄]"'
expect "неверный вид QR отклоняется" bash -c '! vpnctl user link alice --qr neon 2>/dev/null'
expect "VPNKIT_QR=none для user add" bash -c '! VPNKIT_QR=none vpnctl user add qrtest | LC_ALL=C.UTF-8 grep -q "[█▀▄]"; vpnctl user del qrtest -y >/dev/null'
link=$(grep -m1 '^vless://.*type=tcp' /tmp/links.out || true)
xlink=$(grep -m1 '^vless://.*type=xhttp' /tmp/links.out || true)
hlink=$(grep -m1 '^hysteria2://' /tmp/links.out || true)
expect "ссылка REALITY выдана" test -n "$link"
expect "ссылка XHTTP выдана" test -n "$xlink"
expect "ссылка Hysteria2 выдана" test -n "$hlink"
expect "подписка содержит все три" bash -c 'curl -sk "$0" | base64 -d 2>/dev/null | grep -cE "^(vless|hysteria2)://" | grep -qx 3' "$sub"
expect "REALITY ведёт на 127.0.0.1:443" grep -q '@127.0.0.1:443?' <<<"$link"
tglink=$(grep -m1 '^tg://' /tmp/links.out || true)
mtp_hex=$(printf '%s' www.cloudflare.com | od -An -tx1 | tr -d ' \n')
expect "ссылка Telegram выдана" test -n "$tglink"
expect "Telegram: 127.0.0.1:443 и FakeTLS-секрет на www.cloudflare.com" \
  bash -c '[[ $0 == *server=127.0.0.1* && $0 == *port=443* && $0 == *secret=ee*$1* ]]' "$tglink" "$mtp_hex"
expect "в подписке первым идёт XHTTP, затем Hysteria2, затем REALITY" bash -c 'curl -sk "$0" | base64 -d 2>/dev/null | grep -E "^(vless|hysteria2)://" | sed -E "s/^hysteria2:.*/hy2/; s/^vless:.*type=xhttp.*/xhttp/; s/^vless:.*type=tcp.*/tcp/" | head -3 | paste -sd, | grep -qx "xhttp,hy2,tcp"' "$sub"
expect "подписка содержит и tg://" bash -c 'curl -sk "$0" | base64 -d 2>/dev/null | grep -q "^tg://"' "$sub"
expect "в REALITY ключ, SNI и flow vision" bash -c '[[ $0 == *security=reality* && $0 == *pbk=* && $0 == *sni=updates.game.test* && $0 == *fp=firefox* && $0 == *flow=xtls-rprx-vision* ]]' "$link"
expect "XHTTP: свой SNI, без flow" bash -c '[[ $0 == *sni=www.samsung.com* && $0 == *fp=firefox* && $0 != *flow=xtls* && $0 == *@127.0.0.1:443?* ]]' "$xlink"
expect "Hysteria2: salamander и закреплённый сертификат" bash -c '[[ $0 == *obfs=salamander* && $0 == *pinSHA256=* && $0 == *@127.0.0.1:443?* ]]' "$hlink"
expect "лимит 5 ГБ" test "$(field alice totalGB)" = 5368709120
expect "2 устройства" test "$(field alice limitIp)" = 2
expect "список показывает alice" bash -c 'vpnctl user list | grep -q "^alice"'
expect "повтор add отклоняется" bash -c '! vpnctl user add alice 2>/dev/null'
expect "плохое имя отклоняется" bash -c '! vpnctl user add "a;b" 2>/dev/null'

step "Домены сайта"
expect "game.test: сайт по SNI домена" bash -c 'curl -sk --resolve game.test:443:127.0.0.1 https://game.test/ | grep -q "Coming soon"'
expect "game.test: сертификат на домен" bash -c 'echo | openssl s_client -connect 127.0.0.1:443 -servername game.test 2>/dev/null | openssl x509 -noout -ext subjectAltName | grep -q "DNS:game.test"'
expect "www.game.test в том же сертификате" bash -c 'echo | openssl s_client -connect 127.0.0.1:443 -servername www.game.test 2>/dev/null | openssl x509 -noout -ext subjectAltName | grep -q "DNS:www.game.test"'
expect "по IP – по-прежнему сертификат на IP" bash -c 'echo | openssl s_client -connect 127.0.0.1:443 2>/dev/null | openssl x509 -noout -ext subjectAltName | grep -q "IP Address:127.0.0.1"'
expect "подписка на домене не отдаётся (только по IP)" bash -c '[[ $(curl -sk -o /dev/null -w "%{http_code}" --resolve game.test:443:127.0.0.1 "https://game.test/${0#https://127.0.0.1/}") == 404 ]]' "$sub"
expect "check видит домены сайта" bash -c 'vpnctl check | grep -q "game.test указывает на 127.0.0.1"'

step "Сайт-игра: выкладка, заголовки, откат"
mkdir -p /tmp/site1 /tmp/site2
printf '<html><title>BRICK-1</title></html>' >/tmp/site1/index.html
head -c 200000 /dev/zero >/tmp/site1/index.wasm
printf 'self.addEventListener("fetch",()=>{});' >/tmp/site1/index.service.worker.js
printf '<html><title>BRICK-2</title></html>' >/tmp/site2/index.html
vpnctl site deploy /tmp/site1 >/dev/null
expect "игра отдаётся по HTTPS" bash -c 'curl -sk https://127.0.0.1/ | grep -q BRICK-1'
expect "заголовки COOP/COEP для многопоточного Godot" bash -c 'h=$(curl -sk -D - -o /dev/null https://127.0.0.1/); grep -qi "^cross-origin-opener-policy: same-origin" <<<"$h" && grep -qi "^cross-origin-embedder-policy: require-corp" <<<"$h"'
expect ".wasm: тип application/wasm и сжатие" bash -c 'h=$(curl -sk -H "Accept-Encoding: gzip" -D - -o /dev/null https://127.0.0.1/index.wasm); grep -qi "^content-type: application/wasm" <<<"$h" && grep -qi "^content-encoding: gzip" <<<"$h"'
expect "index.html и service worker без кэша" bash -c 'curl -sk -D - -o /dev/null https://127.0.0.1/index.service.worker.js | grep -qi "^cache-control: no-cache"'
expect "подписка работает рядом с игрой" bash -c 'curl -sk "$0" | base64 -d 2>/dev/null | grep -q "^vless://"' "$sub"
sleep 1; vpnctl site deploy /tmp/site2 >/dev/null
expect "новая версия игры" bash -c 'curl -sk https://127.0.0.1/ | grep -q BRICK-2'
vpnctl site rollback >/dev/null
expect "откат на прежнюю" bash -c 'curl -sk https://127.0.0.1/ | grep -q BRICK-1'
for _ in 1 2 3; do sleep 1; vpnctl site deploy /tmp/site2 >/dev/null; done
expect "хранится не больше трёх своих релизов" bash -c '[[ $(find /var/www/vpnkit-site/releases -mindepth 1 -maxdepth 1 -type d ! -name default | wc -l) -le 3 ]]'
expect "без index.html выкладка отклоняется" bash -c '! vpnctl site deploy /tmp 2>/dev/null'
vpnctl site default >/dev/null
expect "заглушка возвращается" bash -c 'curl -sk https://127.0.0.1/ | grep -q "Coming soon"'

step "Магазин: разделы со сборками"
st() { curl -sk --resolve store.game.test:443:127.0.0.1 "$@"; }
expect "без --store-domain магазин не настроен" bash -c '! vpnctl store 2>/dev/null'
# Прежняя раскладка магазина (один релиз на всё) – установщик переносит её в legacy/.
mkdir -p /var/www/vpnkit-store/releases/old && ln -sfn /var/www/vpnkit-store/releases/old /var/www/vpnkit-store/current
inst --ip 127.0.0.1 --store-domain store.game.test >/dev/null
expect "старая раскладка магазина перенесена в legacy, не удалена" bash -c 'test -d /var/www/vpnkit-store/legacy/releases/old && test -L /var/www/vpnkit-store/legacy/current && test ! -e /var/www/vpnkit-store/current'
expect "STORE_DOMAIN сохранён, домены сайта остались" bash -c 'grep -qx STORE_DOMAIN=store.game.test /etc/vpnkit/vpnkit.env && grep -qx "SITE_DOMAINS=game.test www.game.test" /etc/vpnkit/vpnkit.env'
expect "самоподписанный перевыпущен и покрывает store.game.test" eventually 10 bash -c 'echo | openssl s_client -connect 127.0.0.1:443 -servername store.game.test 2>/dev/null | openssl x509 -noout -ext subjectAltName | grep -q "DNS:store.game.test"'
expect "до выкладки – страница «скоро»" bash -c "$(declare -f st); st https://store.game.test/ | grep -q 'coming soon'"
rm -rf /tmp/store1 /tmp/store2 /tmp/store-bad; mkdir -p /tmp/store1 /tmp/store2 /tmp/store-bad
head -c 300000 /dev/urandom >/tmp/store1/brick-racing-1.0.apk
apk_sum=$(sha256sum /tmp/store1/brick-racing-1.0.apk | cut -d' ' -f1)
head -c 100000 /dev/urandom >/tmp/store1/BrickRacing.exe
head -c 50000 /dev/urandom >/tmp/store2/vocalist-debug.apk
vpnctl store deploy brick-racing /tmp/store1 >/dev/null
vpnctl store deploy vocalist /tmp/store2 >/dev/null
expect "раздел: имя, размер и SHA256 APK, ссылка внутри раздела" bash -c "$(declare -f st); p=\$(st https://store.game.test/); grep -q 'id=\"brick-racing\"' <<<\"\$p\" && grep -q 'href=\"brick-racing/brick-racing-1.0.apk\"' <<<\"\$p\" && grep -q '293.0KB' <<<\"\$p\" && grep -q $apk_sum <<<\"\$p\""
expect "APK: тип Android и вложение" bash -c "$(declare -f st); h=\$(st -D - -o /dev/null https://store.game.test/brick-racing/brick-racing-1.0.apk); grep -qi '^content-type: application/vnd.android.package-archive' <<<\"\$h\" && grep -qi '^content-disposition: attachment' <<<\"\$h\""
expect "Windows: кнопка, тип EXE и вложение" bash -c "$(declare -f st); grep -q 'Download for Windows' <<<\"\$(st https://store.game.test/)\" && h=\$(st -D - -o /dev/null https://store.game.test/brick-racing/BrickRacing.exe); grep -qi '^content-type: application/vnd.microsoft.portable-executable' <<<\"\$h\" && grep -qi '^content-disposition: attachment' <<<\"\$h\""
expect "APK скачивается без искажений" bash -c "$(declare -f st); [[ \$(st https://store.game.test/brick-racing/brick-racing-1.0.apk | sha256sum | cut -d' ' -f1) == $apk_sum ]]"
expect "второй раздел рядом, тестовая сборка помечена" bash -c "$(declare -f st); p=\$(st https://store.game.test/); grep -q 'id=\"vocalist\"' <<<\"\$p\" && grep -q 'Test build' <<<\"\$p\" && grep -q 'id=\"brick-racing\"' <<<\"\$p\""
sleep 1; head -c 1000 /dev/urandom >/tmp/store2/vocalist-debug.apk; vpnctl store deploy vocalist /tmp/store2 >/dev/null
expect "выкладка одного раздела не трогает другой" bash -c "$(declare -f st); [[ \$(st https://store.game.test/brick-racing/brick-racing-1.0.apk | sha256sum | cut -d' ' -f1) == $apk_sum ]]"
vpnctl store rollback vocalist >/dev/null
expect "откат раздела" bash -c "$(declare -f st); [[ \$(st https://store.game.test/vocalist/vocalist-debug.apk | wc -c) == 50000 ]]"
expect "список разделов" bash -c 'vpnctl store | grep -q "^brick-racing .*BrickRacing.exe"'
expect "игра на game.test не задета" bash -c 'curl -sk --resolve game.test:443:127.0.0.1 https://game.test/ | grep -q "Coming soon"'
expect "check видит домен магазина" bash -c 'vpnctl check | grep -q "store.game.test указывает на 127.0.0.1"'
cp /tmp/store1/brick-racing-1.0.apk "/tmp/store-bad/x y.apk"
n=$(find /var/www/vpnkit-store/products -mindepth 3 -maxdepth 3 | wc -l)
expect "имя APK с пробелом отклоняется, релиз не остаётся" bash -c "! vpnctl store deploy bad /tmp/store-bad 2>/dev/null && [[ \$(find /var/www/vpnkit-store/products -mindepth 3 -maxdepth 3 | wc -l) == $n ]]"
expect "каталог без сборок и плохое имя раздела отклоняются" bash -c 'mkdir -p /tmp/empty && ! vpnctl store deploy x /tmp/empty 2>/dev/null && ! vpnctl store deploy "Bad/x" /tmp/store1 2>/dev/null'
vpnctl store del vocalist -y >/dev/null
expect "удалённый раздел ушёл со страницы и с диска" bash -c "$(declare -f st); ! st https://store.game.test/ | grep -q 'id=\"vocalist\"' && test ! -e /var/www/vpnkit-store/site/vocalist && test ! -e /var/www/vpnkit-store/products/vocalist"

# через PORT – запрос через SOCKS на 127.0.0.1:PORT, печатает HTTP-код.
via() { curl -s -m 20 -o /dev/null -w '%{http_code}' -x "socks5h://127.0.0.1:$1" https://www.google.com/generate_204 || true; }
# Панель применяет конфиг асинхронно (после add Xray может перезапуститься) – ждём до 20 с.
passes() { [[ $(via "$1") == 204 ]]; }
# Бинарник клиента – тот же Xray из установленного 3X-UI (amd64 или arm64).
XRAY=$(find /opt/3x-ui/current/bin -name 'xray-linux-*' | head -1)
client() { # ссылка порт – поднимает клиента Xray, печатает pid
  /src/tests/link2xray.py "$1" "$2" >"/tmp/client-$2.json"
  "$XRAY" run -c "/tmp/client-$2.json" >"/tmp/client-$2.log" 2>&1 &
  echo $!
}

step "Галерея приложений"
ga() { curl -sk --resolve app.game.test:443:127.0.0.1 --resolve brick-racing.game.test:443:127.0.0.1 --resolve notes.game.test:443:127.0.0.1 "$@"; }
expect "пустая галерея" bash -c "$(declare -f ga); ga https://app.game.test/ | grep -q 'Nothing here yet'"
rm -rf /tmp/app1 /tmp/app2; mkdir -p /tmp/app1 /tmp/app2
printf '<html><title>ignored</title>APP-ONE</html>' >/tmp/app1/index.html
printf '{"name":"Brick Racing","icons":[{"src":"index.144x144.png"},{"src":"index.512x512.png"}]}' >/tmp/app1/index.manifest.json
head -c 500 /dev/urandom >/tmp/app1/index.512x512.png
printf '<html><title>Notes &amp; Co</title>APP-TWO</html>' >/tmp/app2/index.html
printf '{"name":"<script>x</script>","icons":[{"src":"/pwa-512.png","purpose":"any"},{"src":"pwa-512-m.png","purpose":"maskable"}]}' >/tmp/app2/manifest.webmanifest
head -c 300 /dev/urandom >/tmp/app2/pwa-512.png
vpnctl app deploy brick-racing /tmp/app1 >/dev/null
vpnctl app deploy notes /tmp/app2 >/dev/null
expect "приложение на своём поддомене с заголовками Godot" bash -c "$(declare -f ga); h=\$(ga -D - https://brick-racing.game.test/); grep -q APP-ONE <<<\"\$h\" && grep -qi '^cross-origin-embedder-policy: require-corp' <<<\"\$h\""
expect "второе приложение – на своём поддомене" bash -c "$(declare -f ga); ga https://notes.game.test/ | grep -q APP-TWO"
expect "сертификат перевыпущен и покрывает поддомены приложений" eventually 10 bash -c 'c=$(echo | openssl s_client -connect 127.0.0.1:443 -servername notes.game.test 2>/dev/null | openssl x509 -noout -ext subjectAltName); grep -q "DNS:notes.game.test" <<<"$c" && grep -q "DNS:brick-racing.game.test" <<<"$c" && grep -q "DNS:app.game.test" <<<"$c"'
expect "карточка: ссылка на поддомен, название и иконка из манифеста Godot" bash -c "$(declare -f ga); p=\$(ga https://app.game.test/); grep -q 'href=\"https://brick-racing.game.test/\"' <<<\"\$p\" && grep -q 'Brick Racing' <<<\"\$p\" && grep -q 'src=\"icons/brick-racing.png\"' <<<\"\$p\" && [[ \$(ga -o /dev/null -w '%{http_code}' https://app.game.test/icons/brick-racing.png) == 200 ]]"
expect "манифест PWA: название экранировано, иконка не maskable" bash -c "$(declare -f ga); p=\$(ga https://app.game.test/); grep -q '&lt;script&gt;x&lt;/script&gt;' <<<\"\$p\" && ! grep -q '<script>x' <<<\"\$p\" && cmp -s <(ga https://app.game.test/icons/notes.png) /tmp/app2/pwa-512.png"
rm -f /tmp/app2/manifest.webmanifest; vpnctl app deploy notes /tmp/app2 >/dev/null
expect "без манифеста: название из <title>, сущности не удваиваются" bash -c "$(declare -f ga); ga https://app.game.test/ | grep -q '<span>Notes &amp; Co</span>'"
expect "занятые и плохие имена отклоняются" bash -c '! vpnctl app deploy www /tmp/app1 2>/dev/null && ! vpnctl app deploy git /tmp/app1 2>/dev/null && ! vpnctl app deploy "Bad/Name" /tmp/app1 2>/dev/null && ! vpnctl app deploy x /tmp/empty-nothing 2>/dev/null'
expect "сайт и магазин не задеты регуляркой приложений" bash -c 'curl -sk --resolve game.test:443:127.0.0.1 https://game.test/ | grep -q "Coming soon" && curl -sk --resolve store.game.test:443:127.0.0.1 https://store.game.test/ | grep -q "Download for Android"'
expect "карточка галереи ведёт в раздел магазина" bash -c "$(declare -f ga); p=\$(ga https://app.game.test/); grep -q 'href=\"https://store.game.test/#brick-racing\">Android' <<<\"\$p\" && grep -q '#brick-racing\">Windows' <<<\"\$p\""
expect "раздел магазина назван как приложение галереи" bash -c 'curl -sk --resolve store.game.test:443:127.0.0.1 https://store.game.test/ | grep -q "<h2>Brick Racing</h2>"'
sleep 1; printf '<html>APP-ONE-v2</html>' >/tmp/app1/index.html; vpnctl app deploy brick-racing /tmp/app1 >/dev/null
expect "новая версия приложения" bash -c "$(declare -f ga); ga https://brick-racing.game.test/ | grep -q APP-ONE-v2"
vpnctl app rollback brick-racing >/dev/null
expect "откат приложения" bash -c "$(declare -f ga); ga https://brick-racing.game.test/ | grep -q 'APP-ONE<'"
expect "список приложений с адресами" bash -c 'vpnctl app | grep -q "^notes .*https://notes.game.test/"'
vpnctl app del notes -y >/dev/null
expect "удалённое приложение ушло из галереи и с диска" bash -c "$(declare -f ga); ! ga https://app.game.test/ | grep -q notes.game.test && test ! -e /var/www/vpnkit-apps/notes && test ! -e /var/www/vpnkit-apps-releases/notes && test ! -e /var/www/vpnkit-apps-gallery/icons/notes.png"
expect "check без проблем с галереей" bash -c 'vpnctl check >/tmp/check-apps.out 2>&1 || { grep -E "✗|Проблем" /tmp/check-apps.out; false; }'

step "Forgejo"
gc() { curl -sk --resolve git.game.test:443:127.0.0.1 "$@"; }
expect "Forgejo работает от forgejo" pgrep -u forgejo -f '^/opt/forgejo/current/forgejo web'
expect "HTTP Forgejo слушает только loopback" bash -c 'p=$(sed -n "s/^GIT_PORT=//p" /etc/vpnkit/vpnkit.env); a=$(ss -Hltn "sport = :$p" | awk "{print \$4}"); [[ -n $a ]] && ! grep -vq "^127\.0\.0\.1:" <<<"$a"'
expect "app.ini: 640 root:forgejo, служба его не меняет" bash -c '[[ $(stat -c "%a %U:%G" /etc/forgejo/app.ini) == "640 root:forgejo" ]]'
expect "наружу не ходит: проверка обновлений и федерация выключены" bash -c 'grep -A1 "^\[cron.update_checker\]" /etc/forgejo/app.ini | grep -q "ENABLED = false" && grep -A1 "^\[federation\]" /etc/forgejo/app.ini | grep -q "ENABLED = false"'
expect "SSH Forgejo на 2222" eventually 20 bash -c 'ssh-keyscan -p 2222 127.0.0.1 2>/dev/null | grep -q ssh-'
expect "страница входа через nginx по SNI git.game.test" bash -c "$(declare -f gc); gc https://git.game.test/user/login | grep -q 'name=\"password\"'"
expect "без входа список репозиториев закрыт" bash -c "$(declare -f gc); [[ \$(gc -o /dev/null -w '%{http_code}' https://git.game.test/explore/repos) == 303 ]]"
expect "регистрация закрыта" bash -c "$(declare -f gc); ! gc https://git.game.test/user/sign_up | grep -q 'name=\"retype\"'"
expect "без --git-domain у игры нет Forgejo" bash -c '! curl -sk --resolve game.test:443:127.0.0.1 https://game.test/user/login | grep -q "name=\"password\""'
gout=$(vpnctl git admin boe)
gpass=$(sed -n 's/^Пароль (показывается один раз): //p' <<<"$gout")
expect "vpnctl git admin выдаёт пароль" test -n "$gpass"
expect "повторный admin с тем же именем отклоняется" bash -c '! vpnctl git admin boe 2>/dev/null'
expect "API: boe – администратор" bash -c "$(declare -f gc); gc -u \"boe:\$0\" https://git.game.test/api/v1/user | jq -e '.login == \"boe\" and .is_admin' >/dev/null" "$gpass"
expect "репозиторий создаётся через API" bash -c "$(declare -f gc); gc -u \"boe:\$0\" -H 'Content-Type: application/json' -d '{\"name\":\"probe\"}' https://git.game.test/api/v1/user/repos | jq -e '.name == \"probe\"' >/dev/null" "$gpass"
expect "аноним не видит репозиторий через API (REQUIRE_SIGNIN_VIEW)" bash -c "$(declare -f gc); [[ \$(gc -o /dev/null -w '%{http_code}' https://git.game.test/api/v1/repos/boe/probe) =~ ^(401|403|404)$ ]]"
rm -rf /tmp/gitw /tmp/gitc /tmp/gits; mkdir -p /tmp/gitw
git -C /tmp/gitw init -q -b main && echo "brick" >/tmp/gitw/README && git -C /tmp/gitw add README &&
  git -C /tmp/gitw -c user.name=t -c user.email=t@t commit -qm init
expect "git push по HTTPS через nginx" bash -c 'git -C /tmp/gitw -c http.sslVerify=false push -q "https://boe:$0@git.game.test/boe/probe.git" main' "$gpass"
expect "аноним не клонирует" bash -c '! GIT_TERMINAL_PROMPT=0 git -c http.sslVerify=false ls-remote https://git.game.test/boe/probe.git >/dev/null 2>&1'
expect "git clone по HTTPS" bash -c 'git -c http.sslVerify=false clone -q "https://boe:$0@git.game.test/boe/probe.git" /tmp/gitc && grep -qx brick /tmp/gitc/README' "$gpass"
ssh-keygen -q -t ed25519 -N "" -f /tmp/fj_key
expect "ключ SSH добавляется через API" bash -c "$(declare -f gc); gc -u \"boe:\$0\" -H 'Content-Type: application/json' -d \"\$(jq -nc --arg k \"\$(cat /tmp/fj_key.pub)\" '{title: \"t\", key: \$k}')\" https://git.game.test/api/v1/user/keys | jq -e '.id' >/dev/null" "$gpass"
expect "git clone по SSH на 2222" bash -c 'GIT_SSH_COMMAND="ssh -i /tmp/fj_key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" git clone -q ssh://forgejo@git.game.test:2222/boe/probe.git /tmp/gits && grep -qx brick /tmp/gits/README'
expect "check видит Forgejo" bash -c 'vpnctl check | grep -q "Forgejo отвечает через nginx"'

step "Маскировка REALITY под свой поддомен"
reality_inb() { bash -c '. /opt/vpnkit/lib/common.sh; read_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"; api GET "inbounds/get/$INBOUND_ID"' |
  jq -c '.streamSettings | if type == "string" then fromjson else . end | .realitySettings'; }
site_port=$(sed -n 's/^SITE_PORT=//p' /etc/vpnkit/vpnkit.env)
expect "MASK_DOMAIN и SNI REALITY сохранены" bash -c 'grep -qx MASK_DOMAIN=updates.game.test /etc/vpnkit/vpnkit.env && grep -qx REALITY_SNI=updates.game.test /etc/vpnkit/vpnkit.env'
expect "stream: SNI поддомена – в Xray" grep -q 'updates.game.test vpnkit_reality;' /etc/nginx/vpnkit-stream.conf
expect "цель REALITY – свой nginx на loopback с PROXY protocol" bash -c '[[ $(jq -r "[.target, .xver, .serverNames[0]] | map(tostring) | join(\" \")" <<<"$0") == "127.0.0.1:$1 1 updates.game.test" ]]' "$(reality_inb)" "$site_port"
expect "не-клиент REALITY видит наш сертификат поддомена" eventually 10 bash -c 'echo | openssl s_client -connect 127.0.0.1:443 -servername updates.game.test 2>/dev/null | openssl x509 -noout -ext subjectAltName | grep -q "DNS:updates.game.test"'
expect "и HTTP/2 с TLS 1.3, как у настоящего сайта" bash -c 'echo | openssl s_client -connect 127.0.0.1:443 -servername updates.game.test -tls1_3 -alpn h2 2>/dev/null | grep -q "ALPN protocol: h2"'
expect "latest.json: сборка магазина со ссылкой и суммой" bash -c 'curl -sk --resolve updates.game.test:443:127.0.0.1 https://updates.game.test/latest.json |
  jq -e ".builds[] | select(.product == \"brick-racing\" and .platform == \"android\") | select(.url | startswith(\"https://store.game.test/brick-racing/\")) | select(.sha256 | length == 64)" >/dev/null'
expect "check видит маскировку" bash -c 'vpnctl check | grep -q "маскировка REALITY под свой updates.game.test"'
expect "неизвестный отпечаток отклоняется" bash -c '! /src/install.sh --fingerprint netscape 2>/dev/null'
expect "--sni вместе с --mask-domain отклоняется" bash -c '! /src/install.sh --sni a.example --mask-domain b.example 2>/dev/null'
expect "поддомен маскировки не может быть доменом магазина" bash -c '! /src/install.sh ${VPNKIT_OFFLINE:+--offline-dir "$VPNKIT_OFFLINE"} --ip 127.0.0.1 --mask-domain store.game.test >/dev/null 2>&1 && grep -qx MASK_DOMAIN=updates.game.test /etc/vpnkit/vpnkit.env'

step "Трафик по всем трём протоколам"
client_pid=$(client "$link" 10808)
x_pid=$(client "$xlink" 10809)
h_pid=$(client "$hlink" 10810)
sleep 2
expect "REALITY: nginx:443 → Xray" eventually 20 passes 10808
expect "XHTTP: nginx:443 по второму SNI → Xray" eventually 20 passes 10809
expect "Hysteria2: UDP 443, salamander" eventually 20 passes 10810
kill "$x_pid" "$h_pid" 2>/dev/null || true

step "Ротация ключей REALITY"
uuid_before=$(field alice uuid)
pbk_before=$(sed -n 's/.*[?&]pbk=\([^&#]*\).*/\1/p' <<<"$link")
vpnctl rotate -y
vpnctl user link alice --all >/tmp/links2.out
link2=$(grep -m1 '^vless://.*type=tcp' /tmp/links2.out)
expect "в ссылке новый pbk" bash -c '[[ $0 != *"pbk=$1"* ]]' "$link2" "$pbk_before"
expect "UUID пользователя прежний" test "$(field alice uuid)" = "$uuid_before"
expect "старый ключ больше не пускает" eventually 20 bash -c '[[ $(curl -s -m 5 -o /dev/null -w %{http_code} -x socks5h://127.0.0.1:10808 https://www.google.com/generate_204) != 204 ]]'
kill "$client_pid" 2>/dev/null || true
client_pid=$(client "$link2" 10808)
expect "новый ключ пускает" eventually 20 passes 10808
link=$link2

# Без клиента Telegram проверяем цепочку так: обычный TLS с SNI FakeTLS-домена через
# nginx:443 попадает в mtg, тот не узнаёт клиента и прозрачно ведёт на настоящий сайт –
# curl получает его сертификат (с проверкой) и ответ.
expect "mtg запущен от xui" eventually 20 pgrep -u xui -f '^/var/lib/x-ui/bin/mtg-linux-'
expect "mtg не от root" bash -c '! pgrep -u root -f "^/var/lib/x-ui/bin/mtg-linux-"'
expect "nginx:443 по SNI MTProto → mtg → настоящий www.cloudflare.com" eventually 20 bash -c \
  '[[ $(curl -s -m 10 -o /dev/null -w "%{http_code}" --resolve www.cloudflare.com:443:127.0.0.1 https://www.cloudflare.com/) =~ ^[23] ]]'

step "Изменение лимитов и выключение"
id_before=$(field alice uuid)
vpnctl user limit alice --gb=10 --days 0
expect "лимит стал 10 ГБ" test "$(field alice totalGB)" = 10737418240
expect "срок снят" test "$(field alice expiryTime)" = 0
expect "UUID не изменился – ссылка жива" test "$(field alice uuid)" = "$id_before"
vpnctl user off alice
expect "выключен" test "$(field alice enable)" = false
sleep 2
code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -x socks5h://127.0.0.1:10808 https://www.google.com/generate_204 || true)
expect "выключенный не проходит (ответ $code)" test "$code" != 204
vpnctl user on alice
expect "включён" test "$(field alice enable)" = true
kill "$client_pid" 2>/dev/null || true

step "Проверка сервера"
vpnctl check | tee /tmp/check.out || true
expect "check без проблем" grep -q 'Всё в порядке' /tmp/check.out

step "Резервная копия"
age-keygen -o /tmp/age.key 2>/dev/null
rcpt=$(age-keygen -y /tmp/age.key)
expect "без ключа копия не делается" bash -c '! vpnctl backup 2>/dev/null'
vpnctl backup --recipient "$rcpt"
f=$(ls -t /root/vpnkit-backups/*.age | head -1)
expect "копия зашифрована (нет открытого SQLite)" bash -c '! grep -q "SQLite format" "$0"' "$f"
mkdir -p /tmp/restore && age -d -i /tmp/age.key "$f" | tar -xz -C /tmp/restore
expect "в копии есть alice" bash -c 'sqlite3 /tmp/restore/var/lib/x-ui/x-ui.db .dump | grep -q alice'
expect "в копии – репозиторий и база Forgejo" bash -c 'test -d /tmp/restore/var/lib/forgejo/repos/boe/probe.git && sqlite3 /tmp/restore/var/lib/forgejo/data/forgejo.db "select name from user" | grep -qx boe'
expect "ключ запомнен – второй backup без параметров" vpnctl backup

step "Удаление"
vpnctl user del alice -y
expect "alice удалена" test "$(field alice email)" = null

step "Повторная установка"
inb=$(grep '^INBOUND_ID=' /etc/vpnkit/vpnkit.env)
xray_pid() { pgrep -u xui -f '^/var/lib/x-ui/bin/xray-linux' | head -1; }
# Панель сама перезапускает Xray по отложенному флагу после прошлых шагов: после удаления
# пользователя – «hot apply: clients left the config», бывает и через 30+ с. Ждём, пока PID
# 45 с не меняется, чтобы мерить только установщик.
pid_before=$(xray_pid); stable=0
fg_before=$(pgrep -u forgejo -f '^/opt/forgejo/current/forgejo web' | head -1)
ng_before=$(pgrep -o -x nginx)
for _ in $(seq 120); do
  sleep 1; p=$(xray_pid)
  if [[ $p == "$pid_before" ]]; then stable=$((stable + 1)); [[ $stable -ge 45 ]] && break; else pid_before=$p; stable=0; fi
done
inst --ip 127.0.0.1 >/tmp/reinstall.out
expect "повторная установка не перезапускает Xray (PID $pid_before)" bash -c \
  '[[ $(pgrep -u xui -f "^/var/lib/x-ui/bin/xray-linux" | head -1) == "$0" ]] || { grep -E "^(==>|!)" /tmp/reinstall.out; journalctl -u x-ui --no-pager -n 300 2>/dev/null | grep -iE "restart|stop|start" | tail -15; false; }' "$pid_before"
expect "повторная установка не перезапускает nginx (VPN через 443 не рвётся)" bash -c '[[ $(pgrep -o -x nginx) == "$0" ]]' "$ng_before"
expect "повторная установка не перезапускает Forgejo" bash -c '[[ $(pgrep -u forgejo -f "^/opt/forgejo/current/forgejo web" | head -1) == "$0" ]]' "$fg_before"
expect "повторная установка не переписывает подключения" bash -c '! grep -q "защита REALITY" /tmp/reinstall.out'
expect "подключение не задвоилось" test "$(grep '^INBOUND_ID=' /etc/vpnkit/vpnkit.env)" = "$inb"
expect "check после повтора" bash -c 'vpnctl check >/tmp/check.out 2>&1 || { grep -E "✗|Проблем" /tmp/check.out; false; }'

printf '\n\033[32m\033[1mВсе проверки пройдены: %d\033[0m\n' "$PASS"
