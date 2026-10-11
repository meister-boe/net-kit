#!/usr/bin/env bash
# live.sh – интеграционный тест настоящего сервера снаружи, глазами клиента: настоящий
# трафик через каждую ссылку пользователя (REALITY, XHTTP, Hysteria2) локальным Xray,
# выход через IP сервера, подписка, сайты на доменах и vpnctl check на сервере.
# Ничего на сервере не меняет: ссылки берутся у существующего пользователя.
#
#   tests/live.sh ПОЛЬЗОВАТЕЛЬ [root@СЕРВЕР]
#
# Сервер и параметры ssh – как у tools/site-push.sh: VPNKIT_HOST, VPNKIT_SSH.
# VPNKIT_LIVE_SPEED=0 – без замера скорости.
#
# Если протокол не прошёл отсюда, тот же конфиг клиента запускается на самом сервере
# (через stdin, без файлов): так видно, сломан сервер или трафик режет сеть по пути.
# Клиент привязан к интерфейсу маршрута по умолчанию (VPNKIT_LIVE_IFACE – другой, пустой –
# без привязки): клиенты с TUN (Happ и др.) иначе пропускают проверку через свой туннель.
# Секреты (ссылки, конфиги) не печатаются и лежат во временном каталоге 700.
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
USER_NAME=${1:?укажите пользователя: tests/live.sh ИМЯ [root@СЕРВЕР]}
HOST=${2:-${VPNKIT_HOST:?укажите сервер: root@IP вторым аргументом или в VPNKIT_HOST}}
read -ra SSH_OPTS <<<"${VPNKIT_SSH:-}"
rsh() { ssh "${SSH_OPTS[@]}" "$HOST" "$@"; }

G=$'\033[32m' R=$'\033[31m' Y=$'\033[33m' B=$'\033[1m' N=$'\033[0m'
BAD=0 WARN=0
step() { printf '\n%s\n' "${B}--- $*${N}"; }
ok()   { printf '%s\n' "${G}✓${N} $*"; }
bad()  { printf '%s\n' "${R}✗${N} $*"; BAD=$((BAD + 1)); }
warn() { printf '%s\n' "${Y}!${N} $*"; WARN=$((WARN + 1)); }
note() { printf '%s\n' "  $*"; }

T=$(mktemp -d); chmod 700 "$T"
PIDS=()
cleanup() { local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; rm -rf "$T"; }
trap cleanup EXIT

step "Клиент Xray"
"$ROOT/tests/fetch-deps.sh"
xv=$(sed -n 's/^XUI_VERSION=//p' "$ROOT/versions.env")
ARCH=amd64; [[ $(uname -m) == aarch64 ]] && ARCH=arm64
tar -xzf "$ROOT/tests/.cache/x-ui-$xv-linux-$ARCH.tar.gz" -C "$T" --wildcards "*/bin/xray-linux-$ARCH" '*/bin/geo*.dat'
XRAY_BIN=$(find "$T" -name "xray-linux-$ARCH" | head -1)
mv "$XRAY_BIN" "$(dirname "$XRAY_BIN")/xray"
XRAY=$(dirname "$XRAY_BIN")/xray
export XRAY_LOCATION_ASSET=${XRAY%/*}
ok "$("$XRAY" version | head -1 | cut -d' ' -f1-2)"

step "Сервер: vpnctl check"
if rsh vpnctl check >"$T/check" 2>&1; then ok "vpnctl check: всё в порядке"
else bad "vpnctl check нашёл проблемы:"; grep '✗' "$T/check" | sed 's/^/  /'; fi

step "Ссылки пользователя $USER_NAME"
(umask 077; rsh "vpnctl user link $USER_NAME --all --qr none" | sed 's/\x1b\[[0-9;]*m//g' >"$T/out")
grep -E '^(vless|hysteria2)://' "$T/out" >"$T/links" || true
SUB=$(grep -m1 -E '^https?://' "$T/out" || true)
n=$(wc -l <"$T/links")
if [[ $n -ge 1 ]]; then ok "ссылок на протоколы: $n"; else bad "у $USER_NAME нет ссылок"; exit 1; fi
if grep -q '^tg://' "$T/out"; then ok "есть прокси Telegram (MTProto)"; fi
if [[ -n $SUB ]]; then
  m=$(curl -s -m 15 "$SUB" | base64 -d 2>/dev/null | grep -cE '^(vless|hysteria2)://' || true)
  if [[ $m -eq $n ]]; then ok "подписка отдаёт все $n ссылки"; else bad "подписка отдаёт $m ссылок из $n"; fi
else bad "нет ссылки на подписку"; fi
SERVER_IP=$(python3 -I -c 'import sys,urllib.parse as u; print(u.urlparse(sys.argv[1]).hostname)' "$(head -1 "$T/links")")

# Клиент отсюда привязан к интерфейсу маршрута по умолчанию (таблица main): клиенты с TUN
# (Happ и др.) иначе пропускают и «прямые» соединения через себя, а UDP Hysteria2 – теряют.
IFACE=${VPNKIT_LIVE_IFACE-$(ip route show default table main 2>/dev/null | awk '{print $5; exit}')}
[[ -n $IFACE ]] && note "клиент идёт напрямую через интерфейс $IFACE"
# Серия из SERIES запросов, каждый – новое соединение клиента с сервером: REALITY по пути
# режут не сразу, а после нескольких соединений, одна удачная проба этого не покажет.
SERIES=8
# series ПОРТ – сколько запросов серии прошло через SOCKS локального клиента.
series() {
  local k=0
  for _ in $(seq $SERIES); do
    [[ $(curl -s -m 10 -o /dev/null -w '%{http_code}' -x "socks5h://127.0.0.1:$1" https://www.google.com/generate_204) == 204 ]] && k=$((k + 1))
  done
  echo $k
}
# on_server КОНФИГ ПОРТ – та же серия с самого сервера: Xray панели, конфиг через stdin.
on_server() {
  # shellcheck disable=SC2016
  rsh 'x=$(ls /var/lib/x-ui/bin/xray-linux-* | head -1); exec 3<&0; "$x" run -c stdin: <&3 >/dev/null 2>&1 & p=$!; sleep 2; k=0
       for i in $(seq '"$SERIES"'); do c=$(curl -s -m 10 -o /dev/null -w "%{http_code}" -x socks5h://127.0.0.1:'"$2"' https://www.google.com/generate_204); [ "$c" = 204 ] && k=$((k + 1)); done
       kill $p; echo $k' <"$1"
}

port=21080
while read -r link; do
  name=${link##*#}; name=${name%-"$USER_NAME"}; port=$((port + 1))
  step "Протокол $name"
  (umask 077; python3 -I "$ROOT/tests/link2xray.py" "$link" "$port" >"$T/c-$port.json"
   jq --arg i "$IFACE" 'if $i != "" then .outbounds[0].streamSettings.sockopt = {interface: $i} else . end' \
     "$T/c-$port.json" >"$T/l-$port.json")
  "$XRAY" run -c "$T/l-$port.json" >"$T/c-$port.log" 2>&1 &
  PIDS+=($!)
  sleep 2
  k=$(series "$port")
  if [[ $k -eq $SERIES ]]; then
    ok "трафик идёт: $k из $SERIES соединений"
  else
    sk=$(on_server "$T/c-$port.json" "$port" || true)
    if [[ $sk == "$SERIES" ]]; then warn "отсюда прошло $k из $SERIES соединений, с самого сервера – все: трафик режет сеть по пути"
    else bad "отсюда прошло $k из $SERIES соединений, с самого сервера – ${sk:-0}: неисправен сервер"; fi
    grep -m2 -E '\[(Error|Warning)\]' "$T/c-$port.log" | grep -v 'started' | cut -c1-180 | sed 's/^/  клиент: /' || true
    continue
  fi
  P=(-s -m 15 -x "socks5h://127.0.0.1:$port")
  ip=$(curl "${P[@]}" https://api.ipify.org || true)
  if [[ $ip == "$SERVER_IP" ]]; then ok "выход через $ip"; else bad "выход через ${ip:-?}, а не $SERVER_IP"; fi
  for _ in 1 2 3; do
    dns=$(curl -L "${P[@]}" https://edns.ip-api.com/json |
      python3 -I -c 'import json,sys; d=json.load(sys.stdin)["dns"]; print(d["ip"], "–", d.get("geo", ""))' 2>/dev/null || true)
    [[ -n $dns ]] && break
  done
  note "DNS сайтов разрешает: ${dns:-не определено}"
  if [[ ${VPNKIT_LIVE_SPEED:-1} != 0 ]]; then
    bps=$(curl "${P[@]}" -m 30 -o /dev/null -w '%{speed_download}' 'https://speed.cloudflare.com/__down?bytes=20000000' || true)
    note "скорость: $(awk -v b="${bps:-0}" 'BEGIN { printf "%.0f", b * 8 / 1e6 }') Мбит/с"
  fi
done <"$T/links"

step "Сайты на доменах"
# Домены – те же, что в общем сертификате: сайт, магазин, git, галерея и её приложения.
# shellcheck disable=SC2016
doms=$(rsh '. /opt/vpnkit/lib/common.sh; read_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"; cert_domains; echo "git=${GIT_DOMAIN-}"')
git=$(sed -n 's/^git=//p' <<<"$doms"); doms=$(grep -v '^git=' <<<"$doms")
for d in $doms; do
  if [[ -n $git && $d == "$git" ]]; then d+=/user/login; else d+=/; fi
  for _ in 1 2 3; do
    code=$(curl -s -m 15 -o /dev/null -w '%{http_code}' "https://$d" || true); [[ $code == 200 ]] && break
  done
  if [[ $code == 200 ]]; then ok "https://$d – 200"; else bad "https://$d – ${code:-нет ответа}"; fi
done

echo
if [[ $BAD -eq 0 && $WARN -gt 0 ]]; then printf '%s\n' "${Y}${B}Живой сервер исправен; по пути отсюда не работает протоколов: $WARN${N}"
elif [[ $BAD -eq 0 ]]; then printf '%s\n' "${G}${B}Живой сервер: всё работает${N}"
else printf '%s\n' "${R}${B}Живой сервер: проблем – $BAD${N}"; exit 1; fi
