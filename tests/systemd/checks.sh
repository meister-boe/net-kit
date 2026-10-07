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

phase=${1:-main}

if [[ $phase == main ]]; then
  printf '\n\033[1m--- systemd: юнит x-ui\033[0m\n'
  expect "x-ui active" systemctl is-active -q x-ui
  expect "x-ui enabled" systemctl is-enabled -q x-ui
  expect "nginx active" systemctl is-active -q nginx
  expect "nginx enabled" systemctl is-enabled -q nginx
  expect "таймер сертификата активен" systemctl is-active -q vpnkit-cert.timer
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

  printf '\n\033[1m--- systemd: перезапуск службы\033[0m\n'
  systemctl restart x-ui
  expect "check после restart x-ui" eventually 30 vpnctl check
  vpnctl user add carol --gb 1 >/dev/null
  expect "пользователь добавляется после restart" bash -c 'vpnctl user list | grep -q "^carol"'

  printf '\n\033[1m--- systemd: падение процесса\033[0m\n'
  kill -9 "$(prop MainPID)"
  sleep 2
  expect "Restart=on-failure поднял панель" eventually 30 systemctl is-active -q x-ui
  expect "check после падения" eventually 30 vpnctl check
else
  printf '\n\033[1m--- systemd: после перезагрузки контейнера\033[0m\n'
  systemctl is-system-running --wait >/dev/null 2>&1 || true
  expect "x-ui поднялась сама" eventually 30 systemctl is-active -q x-ui
  expect "nginx поднялся сам" systemctl is-active -q nginx
  expect "carol на месте" bash -c 'vpnctl user list | grep -q "^carol"'
  expect "check после перезагрузки" eventually 30 vpnctl check
fi

printf '\033[32m\033[1msystemd (%s): пройдено %d\033[0m\n' "$phase" "$PASS"
