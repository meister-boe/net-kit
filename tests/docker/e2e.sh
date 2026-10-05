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
field() { api_list | jq -r --arg e "$1" "map(select(.email == \$e))[0].$2"; }

step "Установка"
inst --ip 127.0.0.1 --sni www.microsoft.com
expect "vpnctl в PATH" command -v vpnctl
expect "3X-UI в /opt" test -x /opt/3x-ui/current/x-ui
expect "панель работает от xui" pgrep -u xui -f '^/opt/3x-ui/current/x-ui'
expect "ни панель, ни Xray не работают от root" bash -c '! pgrep -u root -f "^(/opt/3x-ui/|/var/lib/x-ui/bin/)"'
expect "vpnkit.env: 600 root" bash -c '[[ $(stat -c "%a %U" /etc/vpnkit/vpnkit.env) == "600 root" ]]'
expect "подписка 3X-UI слушает только loopback" bash -c '! ss -Hltn | awk "{print \$4}" | grep -Eq "^(\*|0\.0\.0\.0|\[::\]):"$(sed -n "s/^SUB_PORT=//p" /etc/vpnkit/vpnkit.env)"$"'
expect "lego в /opt" test -x /opt/lego/current/lego
expect "порт 80 – приманка, не страница nginx" bash -c 'b=$(curl -s http://127.0.0.1/); [[ $b == *"Coming soon"* && $b != *nginx* ]]'
expect "443 по IP – приманка" bash -c 'curl -sk https://127.0.0.1/ | grep -q "Coming soon"'
expect "сертификат самоподписанный на IP (частный адрес)" bash -c 'vpnctl cert | grep -q "issuer=CN *= *127.0.0.1"'
expect "cert renew без ACME ничего не ломает" vpnctl cert renew

step "Пользователь"
vpnctl user add alice --gb 5 --days 30 --devices 2 | tee /tmp/add.out
sub=$(grep -m1 '^https://127.0.0.1/' /tmp/add.out || true)
expect "выдана подписка https://127.0.0.1/…" test -n "$sub"
expect "подписка отвечает через 443 и содержит vless" bash -c 'curl -sk "$0" | base64 -d 2>/dev/null | grep -q "^vless://"' "$sub"
expect "чужой путь подписки – 404" bash -c '[[ $(curl -sk -o /dev/null -w "%{http_code}" "${0%/*}x/${0##*/}") == 404 ]]' "$sub"
expect "чужой subId – не 200" bash -c '[[ $(curl -sk -o /dev/null -w "%{http_code}" "${0%/*}/nosuchid") != 200 ]]' "$sub"
link=$(vpnctl user link alice --all | grep -m1 '^vless://' || true)
expect "отдельная ссылка выдана" test -n "$link"
expect "ссылка ведёт на 127.0.0.1:443" grep -q '@127.0.0.1:443?' <<<"$link"
expect "в ссылке REALITY и ключ" bash -c '[[ $0 == *security=reality* && $0 == *pbk=* && $0 == *sni=www.microsoft.com* ]]' "$link"
expect "в ссылке flow vision" grep -q 'flow=xtls-rprx-vision' <<<"$link"
expect "лимит 5 ГБ" test "$(field alice totalGB)" = 5368709120
expect "2 устройства" test "$(field alice limitIp)" = 2
expect "список показывает alice" bash -c 'vpnctl user list | grep -q "^alice"'
expect "повтор add отклоняется" bash -c '! vpnctl user add alice 2>/dev/null'
expect "плохое имя отклоняется" bash -c '! vpnctl user add "a;b" 2>/dev/null'

step "Трафик через nginx:443 → REALITY"
python3 - "$link" >/tmp/client.json <<'PY'
import json, sys, urllib.parse as u
p = u.urlparse(sys.argv[1]); q = dict(u.parse_qsl(p.query))
print(json.dumps({
  "log": {"loglevel": "warning"},
  "inbounds": [{"listen": "127.0.0.1", "port": 10808, "protocol": "socks", "settings": {"udp": False}}],
  "outbounds": [{"protocol": "vless", "settings": {"vnext": [{"address": p.hostname, "port": p.port,
      "users": [{"id": p.username, "encryption": "none", "flow": q.get("flow", "")}]}]},
    "streamSettings": {"network": "tcp", "security": "reality", "realitySettings": {
      "serverName": q["sni"], "publicKey": q["pbk"], "shortId": q.get("sid", ""),
      "fingerprint": q.get("fp", "chrome"), "spiderX": q.get("spx", "/")}}}]}))
PY
/opt/3x-ui/current/bin/xray-linux-* run -c /tmp/client.json >/tmp/client.log 2>&1 &
client_pid=$!
sleep 2
code=$(curl -s -m 20 -o /dev/null -w '%{http_code}' -x socks5h://127.0.0.1:10808 https://www.google.com/generate_204 || true)
expect "HTTPS через туннель (ответ $code)" test "$code" = 204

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
expect "ключ запомнен – второй backup без параметров" vpnctl backup

step "Удаление"
vpnctl user del alice -y
expect "alice удалена" test "$(field alice email)" = null

step "Повторная установка"
inb=$(grep '^INBOUND_ID=' /etc/vpnkit/vpnkit.env)
inst --ip 127.0.0.1 >/dev/null
expect "подключение не задвоилось" test "$(grep '^INBOUND_ID=' /etc/vpnkit/vpnkit.env)" = "$inb"
expect "check после повтора" bash -c 'vpnctl check >/tmp/check.out 2>&1 || { grep -E "✗|Проблем" /tmp/check.out; false; }'

printf '\n\033[32m\033[1mВсе проверки пройдены: %d\033[0m\n' "$PASS"
