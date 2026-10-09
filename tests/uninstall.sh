#!/usr/bin/env bash
# uninstall.sh – тест удаления: --uninstall сохраняет клиентов и ключи, повторная
# установка их подхватывает, --purge стирает всё, после чего ставится начисто.
# Запускается внутри контейнера после e2e.sh (с systemd и без).
set -Eeuo pipefail

PASS=0
inst() { /src/install.sh ${VPNKIT_OFFLINE:+--offline-dir "$VPNKIT_OFFLINE"} "$@"; }
step() { printf '\n\033[1m--- %s\033[0m\n' "$*"; }
pass() { printf '\033[32mPASS\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf '\033[31mFAIL\033[0m %s\n' "$*"; exit 1; }
expect() { local d=$1; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }
has_systemd() { [[ -d /run/systemd/system ]]; }
uuid_of() {
  bash -c '. /opt/vpnkit/lib/common.sh; read_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"; api GET clients/list' |
    jq -r --arg e "$1" '(if type == "array" then . else .clients end) | map(select(.email == $e))[0].uuid'
}

step "Удаление без -y и без терминала отклоняется"
expect "отказ без подтверждения" bash -c '! /src/install.sh --uninstall </dev/null >/dev/null 2>&1'
expect "ничего не удалено" test -x /opt/3x-ui/current/x-ui

step "--uninstall: код удалён, данные оставлены"
vpnctl user add dave >/dev/null
dave=$(uuid_of dave)
inst --uninstall -y
expect "нет /opt/3x-ui" test ! -e /opt/3x-ui
expect "нет /opt/vpnkit" test ! -e /opt/vpnkit
expect "нет vpnctl" test ! -e /usr/local/sbin/vpnctl
expect "панель остановлена" bash -c '! pgrep -u xui >/dev/null'
expect "443 свободен" bash -c '! ss -Hltn "sport = :443" | grep -q .'
expect "include убран из nginx.conf" bash -c '! grep -q vpnkit-stream /etc/nginx/nginx.conf'
expect "nginx -t проходит" nginx -t -q
expect "нет сайта vpnkit в nginx" test ! -e /etc/nginx/conf.d/vpnkit.conf
expect "нет приманки" test ! -e /var/www/vpnkit
expect "нет магазина" test ! -e /var/www/vpnkit-store
expect "нет галереи приложений" bash -c 'test ! -e /var/www/vpnkit-apps && test ! -e /var/www/vpnkit-apps-releases && test ! -e /var/www/vpnkit-apps-gallery'
expect "Forgejo остановлен, /opt/forgejo удалён" bash -c '! pgrep -u forgejo >/dev/null && test ! -e /opt/forgejo'
expect "репозитории Forgejo на месте" test -d /var/lib/forgejo/repos/boe/probe.git
expect "стандартный сайт nginx возвращён" test -L /etc/nginx/sites-enabled/default
expect "нет /opt/lego" test ! -e /opt/lego
expect "база клиентов на месте" test -f /var/lib/x-ui/x-ui.db
expect "vpnkit.env на месте" test -f /etc/vpnkit/vpnkit.env
expect "пользователь xui на месте" id xui
expect "проверенные архивы в кэше" bash -c "ls /var/cache/vpnkit/x-ui-*.tar.gz /var/cache/vpnkit/lego_*.tar.gz >/dev/null"
if has_systemd; then
  expect "юнита x-ui нет" bash -c '! systemctl cat x-ui >/dev/null 2>&1'
fi

step "Повторная установка подхватывает данные"
inst --ip 127.0.0.1 >/dev/null
expect "dave вернулся с тем же UUID – ссылка жива" test "$(uuid_of dave)" = "$dave"
expect "check после возврата" bash -c 'vpnctl check >/tmp/check.out 2>&1 || { grep -E "✗|Проблем" /tmp/check.out; false; }'

step "Смена SNI REALITY повторной установкой"
inst --ip 127.0.0.1 --sni dl.google.com >/dev/null
expect "SNI сохранён в настройках" grep -qx REALITY_SNI=dl.google.com /etc/vpnkit/vpnkit.env
expect "nginx ведёт dl.google.com в REALITY" grep -q 'dl.google.com vpnkit_reality;' /etc/nginx/vpnkit-stream.conf
sl=$(vpnctl user link dave --all | grep -m1 '^vless://.*type=tcp' || true)
expect "в ссылке новый SNI" bash -c '[[ $0 == *sni=dl.google.com* ]]' "$sl"
/src/tests/link2xray.py "$sl" 10812 >/tmp/client-sni.json
"$(find /opt/3x-ui/current/bin -name 'xray-linux-*' | head -1)" run -c /tmp/client-sni.json >/tmp/client-sni.log 2>&1 &
sni_pid=$!
expect "трафик через REALITY с новым SNI" bash -c 'for _ in $(seq 20); do
  [[ $(curl -s -m 10 -o /dev/null -w %{http_code} -x socks5h://127.0.0.1:10812 https://www.google.com/generate_204) == 204 ]] && exit 0; sleep 1; done; exit 1'
kill "$sni_pid" 2>/dev/null || true
expect "без флага SNI не откатывается" bash -c \
  '/src/install.sh ${VPNKIT_OFFLINE:+--offline-dir "$VPNKIT_OFFLINE"} --ip 127.0.0.1 >/dev/null && grep -qx REALITY_SNI=dl.google.com /etc/vpnkit/vpnkit.env'

step "--uninstall --purge: стирается всё"
inst --uninstall --purge -y
expect "нет /var/lib/x-ui" test ! -e /var/lib/x-ui
expect "нет /etc/vpnkit" test ! -e /etc/vpnkit
expect "нет /var/log/x-ui" test ! -e /var/log/x-ui
expect "нет пользователя xui" bash -c '! id xui >/dev/null 2>&1'
expect "нет /opt/3x-ui" test ! -e /opt/3x-ui
expect "нет кэша архива" test ! -e /var/cache/vpnkit
expect "нет данных Forgejo и /etc/forgejo" bash -c 'test ! -e /var/lib/forgejo && test ! -e /etc/forgejo'
expect "нет пользователя forgejo" bash -c '! id forgejo >/dev/null 2>&1'
if has_systemd; then
  expect "purge снял firewall vpnkit" bash -c '! nft list table inet vpnkit_fw >/dev/null 2>&1 && ! grep -qs vpnkit_fw /etc/nftables.conf'
fi

step "Установка начисто после purge – с --vless-enc"
inst --ip 127.0.0.1 --vless-enc >/dev/null
expect "check после чистой установки" bash -c 'vpnctl check >/tmp/check.out 2>&1 || { grep -E "✗|Проблем" /tmp/check.out; false; }'
expect "клиентов нет" test "$(vpnctl user list | tail -n +2 | wc -l)" = 0
expect "dave не вернулся" test "$(uuid_of dave)" = null
vpnctl user add erin >/dev/null
xl=$(vpnctl user link erin --all | grep -m1 '^vless://.*type=xhttp' || true)
expect "XHTTP-ссылка с ML-KEM-768" bash -c '[[ $0 == *encryption=mlkem768x25519plus.* ]]' "$xl"
/src/tests/link2xray.py "$xl" 10811 >/tmp/client-enc.json
"$(find /opt/3x-ui/current/bin -name 'xray-linux-*' | head -1)" run -c /tmp/client-enc.json >/tmp/client-enc.log 2>&1 &
enc_pid=$!
expect "трафик через XHTTP + ML-KEM" bash -c 'for _ in $(seq 20); do
  [[ $(curl -s -m 10 -o /dev/null -w %{http_code} -x socks5h://127.0.0.1:10811 https://www.google.com/generate_204) == 204 ]] && exit 0; sleep 1; done; exit 1'
kill "$enc_pid" 2>/dev/null || true
expect "ML-KEM остаётся при повторной установке без флага" bash -c \
  '/src/install.sh ${VPNKIT_OFFLINE:+--offline-dir "$VPNKIT_OFFLINE"} --ip 127.0.0.1 >/dev/null && grep -qx VLESS_ENC=yes /etc/vpnkit/vpnkit.env'

printf '\n\033[32m\033[1mУдаление: пройдено %d\033[0m\n' "$PASS"
