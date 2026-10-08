#!/usr/bin/env bash
# checks.sh – проверки, которых нет без systemd: юнит x-ui, его ограничения,
# автозапуск и восстановление после перезапуска. Запускается внутри контейнера.
set -Eeuo pipefail

PASS=0
pass() { printf '\033[32mPASS\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf '\033[31mFAIL\033[0m %s\n' "$*"; exit 1; }
expect() { local d=$1; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }
prop() { systemctl show x-ui -p "$1" --value; }
# eventually СЕКУНД команда... – ждёт, пока команда не пройдёт: панель поднимает Xray не сразу.
eventually() { local t=$1; shift; for _ in $(seq "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

# check_ok – vpnctl check проходит в течение 30 с; иначе печатает, что именно не так.
check_ok() { eventually 30 vpnctl check || { vpnctl check | grep -E "✗|Проблем"; return 1; }; }

phase=${1:-main}

if [[ $phase == main ]]; then
  printf '\n\033[1m--- systemd: юнит x-ui\033[0m\n'
  expect "x-ui active" systemctl is-active -q x-ui
  expect "x-ui enabled" systemctl is-enabled -q x-ui
  expect "nginx active" systemctl is-active -q nginx
  expect "nginx enabled" systemctl is-enabled -q nginx
  expect "таймер сертификата активен" systemctl is-active -q vpnkit-cert.timer
  expect "forgejo active и enabled" bash -c 'systemctl is-active -q forgejo && systemctl is-enabled -q forgejo'
  expect "forgejo: User=forgejo, ProtectSystem=strict, без capabilities" bash -c \
    '[[ $(systemctl show forgejo -p User --value) == forgejo && $(systemctl show forgejo -p ProtectSystem --value) == strict && -z $(systemctl show forgejo -p CapabilityBoundingSet --value) ]]'
  expect "forgejo не может писать в /etc/forgejo" \
    bash -c "nsenter -t $(systemctl show forgejo -p MainPID --value) -m -- runuser -u forgejo -- touch /etc/forgejo/probe 2>/dev/null; ! test -e /etc/forgejo/probe"
  expect "User=xui" test "$(prop User)" = xui
  expect "NoNewPrivileges" test "$(prop NoNewPrivileges)" = yes
  expect "ProtectSystem=strict" test "$(prop ProtectSystem)" = strict
  expect "ProtectHome" test "$(prop ProtectHome)" = yes
  expect "PrivateTmp" test "$(prop PrivateTmp)" = yes
  expect "процесс панели от xui" test "$(ps -o user= -p "$(prop MainPID)" | tr -d ' ')" = xui
  expect "панель не может писать в /opt" \
    bash -c "nsenter -t $(prop MainPID) -m -- runuser -u xui -- touch /opt/3x-ui/probe 2>/dev/null; ! test -e /opt/3x-ui/probe"
  # Исключение одно и точное: Xray пишет это как ERROR, когда закрывает слушающий сокет
  # XHTTP при перезапуске или горячей замене подключения (cert sync, harden, rotate) –
  # это не сбой. Любая другая ошибка в журнале роняет тест.
  expect "в журнале нет ошибок (кроме закрытия сокета XHTTP при перезапуске)" bash -c \
    '! journalctl -u x-ui --no-pager -p err -q | grep -v "failed to serve HTTP for XHTTP > accept tcp .*: use of closed network connection" | grep -q .'

  printf '\n\033[1m--- systemd: firewall vpnkit\033[0m\n'
  rules() { nft list table inet vpnkit_fw 2>/dev/null; }
  vpnctl firewall apply >/dev/null
  expect "таблица vpnkit_fw загружена, политика drop" bash -c "nft list table inet vpnkit_fw | grep -q 'policy drop'"
  expect "открыты SSH, 80, 443/tcp, SSH Forgejo 2222 и 443/udp" bash -c "nft list table inet vpnkit_fw | grep -q 'tcp dport { 22, 80, 443, 2222 }' && nft list table inet vpnkit_fw | grep -q 'udp dport 443'"
  expect "nftables.conf ведёт vpnkit, исходный сохранён" bash -c 'grep -q "table inet vpnkit_fw" /etc/nftables.conf && test -f /etc/nftables.conf.orig'
  vpnctl firewall open 8443/tcp >/dev/null
  expect "open 8443/tcp: порт в правилах и в настройках" bash -c "nft list table inet vpnkit_fw | grep -q 8443 && grep -qx 'EXTRA_TCP=8443' /etc/vpnkit/vpnkit.env"
  vpnctl firewall close 8443/tcp >/dev/null
  expect "close 8443/tcp: порт убран" bash -c "! nft list table inet vpnkit_fw | grep -q 8443"
  expect "неверный порт отклоняется" bash -c '! vpnctl firewall open 99999/tcp 2>/dev/null && ! vpnctl firewall open 80/sctp 2>/dev/null'
  expect "check видит firewall" bash -c 'vpnctl check | grep -q "firewall vpnkit загружен"'
  expect "повторный apply ничего не меняет" bash -c '! vpnctl firewall apply | grep -q "Firewall:"'

  printf '\n\033[1m--- systemd: перезапуск службы\033[0m\n'
  systemctl restart x-ui
  expect "check после restart x-ui" check_ok
  vpnctl user add carol --gb 1 >/dev/null
  expect "пользователь добавляется после restart" bash -c 'vpnctl user list | grep -q "^carol"'

  printf '\n\033[1m--- systemd: падение процесса\033[0m\n'
  kill -9 "$(prop MainPID)"
  sleep 2
  expect "Restart=on-failure поднял панель" eventually 30 systemctl is-active -q x-ui
  expect "check после падения" check_ok
else
  printf '\n\033[1m--- systemd: после перезагрузки контейнера\033[0m\n'
  systemctl is-system-running --wait >/dev/null 2>&1 || true
  expect "x-ui поднялась сама" eventually 30 systemctl is-active -q x-ui
  expect "nginx поднялся сам" systemctl is-active -q nginx
  expect "carol на месте" bash -c 'vpnctl user list | grep -q "^carol"'
  expect "forgejo поднялся сам" eventually 30 systemctl is-active -q forgejo
  expect "check после перезагрузки" check_ok
  expect "firewall поднялся после перезагрузки" bash -c "nft list table inet vpnkit_fw | grep -q 'policy drop'"
fi

printf '\033[32m\033[1msystemd (%s): пройдено %d\033[0m\n' "$phase" "$PASS"
