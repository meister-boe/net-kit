# shellcheck shell=bash
# Переменные библиотеки (цвета, VPNKIT_KEYS, REALITY_HARDEN…) используют подключающие её
# install.sh и vpnctl – при отдельной проверке файла shellcheck считает их неиспользуемыми.
# shellcheck disable=SC2034
# Общие функции vpnkit: вывод, разбор KEY=VALUE без исполнения, вызов API панели.
# Подключается из install.sh и vpnctl; сам ничего не делает.

if [[ -t 1 ]]; then
  G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; B=$'\e[1m'; D=$'\e[2m'; N=$'\e[0m'
else
  G=; Y=; R=; B=; D=; N=
fi
say()  { printf '%s\n' "${G}==>${N} $*"; }
warn() { printf '%s\n' "${Y}!${N}  $*" >&2; }
die()  { printf '%s\n' "${R}✗${N}  $*" >&2; exit 1; }

# Данные из панели и сети печатаются только через clean: управляющие символы
# (ESC и прочие) вырезаются, чтобы чужая строка не управляла терминалом.
clean() { LC_ALL=C tr -d '\000-\010\013-\037\177'; }

# read_env ФАЙЛ КЛЮЧ... – читает только перечисленные ключи формата KEY=VALUE.
# Файл не исполняется: подстановки, кавычки и команды в нём – просто текст.
read_env() {
  local file=$1 line key val k; shift
  [[ -r $file ]] || die "Нет файла $file"
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
    for k in "$@"; do
      if [[ $k == "$key" ]]; then printf -v "$key" '%s' "$val"; fi
    done
  done <"$file"
  return 0
}

# write_env ФАЙЛ КЛЮЧ... – записывает значения переменных атомарно, права 600.
write_env() {
  local file=$1 k tmp; shift
  tmp=$(mktemp "${file}.XXXXXX")
  chmod 600 "$tmp"
  for k in "$@"; do
    [[ ${!k-} != *$'\n'* ]] || die "Значение $k содержит перевод строки"
    printf '%s=%s\n' "$k" "${!k-}" >>"$tmp"
  done
  mv -f "$tmp" "$file"
}

# api МЕТОД ПУТЬ [JSON] – запрос к панели на 127.0.0.1. Токен уходит в curl через
# stdin (-K -), а не аргументом: так его не видно в ps и /proc/*/cmdline.
# Схема http, потому что панель слушает только loopback; снаружи к ней ходят через SSH.
api() {
  local method=$1 path=$2 body=${3-} out
  local url="http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}/panel/api/${path}"
  [[ $API_TOKEN =~ ^[A-Za-z0-9._~+/=-]+$ ]] || die "API_TOKEN в $VPNKIT_ENV повреждён"
  local args=(-sS -m 20 -K - -X "$method")
  [[ -n $body ]] && args+=(-H 'Content-Type: application/json' --data-binary "$body")
  out=$(printf 'header = "Authorization: Bearer %s"\n' "$API_TOKEN" | curl "${args[@]}" "$url") \
    || die "Панель не отвечает на 127.0.0.1:${PANEL_PORT} (systemctl status x-ui)"
  if [[ $(jq -r '.success' <<<"$out" 2>/dev/null) != true ]]; then
    die "Панель ответила ошибкой: $(jq -r '.msg // .' <<<"$out" 2>/dev/null | head -c 300 | clean)"
  fi
  jq -c '.obj' <<<"$out"
}

# json_eq A B – равны ли два JSON по значению. Текст сравнивать нельзя: jq 1.7 сохраняет
# запись чисел, пришедших от панели, и одинаковые данные дают разную строку.
json_eq() { jq -n -e --argjson a "$1" --argjson b "$2" '$a == $b' >/dev/null; }

# short_ids – JSON-массив из четырёх shortId REALITY разной длины (hex, 4–16 знаков):
# панель выдаёт в ссылках случайный из них, и у клиентов нет одного общего значения.
short_ids() {
  jq -nc --arg a "$(openssl rand -hex 2)" --arg b "$(openssl rand -hex 4)" \
    --arg c "$(openssl rand -hex 6)" --arg d "$(openssl rand -hex 8)" '[$a, $b, $c, $d]'
}

# risky_sni ДОМЕН – цель REALITY из тех, на которые Xray 26.9.9 сам предупреждает как на
# повышающие риск блокировки (infra/conf/transport_security.go:163-168): самые частые выборы.
risky_sni() {
  local d=${1,,}
  [[ $d == *.ru || $d == *.ir || $d == *.cn || $d == *apple* || $d == *icloud* || $d == *microsoft* ]]
}

# REALITY_HARDEN – jq-функция защиты REALITY от зондирования для realitySettings:
#  maxTimediff (мс) – отказ при сдвиге времени клиента больше 90 с (повтор записанного
#    рукопожатия); с запасом на телефоны с неточными часами;
#  limitFallback* – не-клиентов REALITY пересылает на сайт маскировки: после 1 МБ
#    скорость режется до 64 КБ/с, сервер не годится как бесплатный прокси к сайту.
REALITY_HARDEN='def harden: .maxTimediff = 90000
  | .limitFallbackUpload = {afterBytes: 1048576, bytesPerSec: 65536, burstBytesPerSec: 131072}
  | .limitFallbackDownload = {afterBytes: 1048576, bytesPerSec: 65536, burstBytesPerSec: 131072};'

VPNKIT_ENV=${VPNKIT_ENV:-/etc/vpnkit/vpnkit.env}
VPNKIT_KEYS=(PANEL_PORT PANEL_PATH PANEL_USER PANEL_PASS API_TOKEN PUBLIC_IP REALITY_SNI XRAY_PORT INBOUND_ID
  SUB_PORT SUB_PATH SITE_PORT ACME NGINX_DEFAULT_OFF XHTTP_ID XHTTP_PORT XHTTP_SNI XHTTP_PATH HY2_ID HY2_OBFS
  MTP_ID MTP_PORT MTP_SNI VLESS_ENC FIREWALL EXTRA_TCP EXTRA_UDP SITE_DOMAINS STORE_DOMAIN
  GIT_DOMAIN GIT_PORT GIT_SSH_PORT)
VPNKIT_TLS=/etc/vpnkit/tls
VPNKIT_LEGO=/etc/vpnkit/lego
SITE_TLS=/etc/vpnkit/tls/site
# Магазин (страница скачивания APK) – свои релизы в $STORE_DIR/releases, $STORE_DIR/current –
# ссылка на текущий. Отдаётся на STORE_DOMAIN тем же nginx с сертификатом доменов сайта.
STORE_DIR=/var/www/vpnkit-store

# Forgejo (модуль git): код – /opt/forgejo/<версия>, данные и репозитории – $FORGEJO_HOME
# (пользователь forgejo), настройки – $FORGEJO_CONF (root:forgejo, только чтение для службы).
OPT_FORGEJO=/opt/forgejo
FORGEJO_HOME=/var/lib/forgejo
FORGEJO_CONF=/etc/forgejo/app.ini
forgejo_cli() { (cd "$FORGEJO_HOME" && runuser -u forgejo -- "$OPT_FORGEJO/current/forgejo" --config "$FORGEJO_CONF" --work-path "$FORGEJO_HOME" "$@"); }

cert_domains() { # домены общего сертификата: сайт, магазин, git
  local d; for d in ${SITE_DOMAINS-} ${STORE_DOMAIN-} ${GIT_DOMAIN-}; do echo "$d"; done
}

# store_page КАТАЛОГ – index.html со ссылками на сборки каталога: *.apk (Android) и *.exe
# (Windows) – имя, размер, SHA256. Без сборок – страница «скоро». Имена файлов – только
# [A-Za-z0-9._-], в HTML они идут как есть.
store_page() {
  local dir=$1 f n os size sum items=""
  for f in "$dir"/*.apk "$dir"/*.exe; do
    [[ -f $f ]] || continue
    n=${f##*/}
    if [[ $n == *.apk ]]; then os=Android; else os=Windows; fi
    [[ $n =~ ^[A-Za-z0-9._-]+$ ]] || die "Имя $n: допустимы только латиница, цифры, . _ -"
    size=$(numfmt --to=iec --suffix=B --format=%.1f "$(stat -c %s "$f")")
    sum=$(sha256sum "$f" | cut -d' ' -f1)
    items+="<div class=\"apk\"><a class=\"btn\" href=\"$n\" download>Download for $os</a>
<p class=\"name\">$n · $size</p><p class=\"sum\">SHA-256: $sum</p></div>
"
  done
  [[ -n $items ]] || items='<p>Builds for Android and Windows are coming soon.</p>'
  cat >"$dir/index.html" <<HTML
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Download</title>
<style>
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;
font:16px/1.5 system-ui,sans-serif;background:#111;color:#eee}
main{max-width:36rem;padding:2rem 1rem;text-align:center}
.btn{display:inline-block;padding:.8rem 2.4rem;border-radius:.5rem;background:#2e7d32;color:#fff;
text-decoration:none;font-weight:600}
.apk{margin:2rem 0}.name{margin:.6rem 0 0}.sum{font:12px monospace;color:#999;word-break:break-all}
</style></head>
<body><main><h1>Download</h1>
$items</main></body></html>
HTML
}
