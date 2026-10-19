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
  GIT_DOMAIN GIT_PORT GIT_SSH_PORT APP_DOMAIN MASK_DOMAIN REALITY_FP)
VPNKIT_TLS=/etc/vpnkit/tls
VPNKIT_LEGO=/etc/vpnkit/lego
SITE_TLS=/etc/vpnkit/tls/site
# Магазин (страница скачивания сборок) – раздел на каждое приложение: релизы в
# $STORE_PRODUCTS/ИМЯ/releases, $STORE_SITE/ИМЯ – ссылка на текущий; $STORE_SITE отдаётся на
# STORE_DOMAIN (страница – $STORE_SITE/index.html, файлы – /ИМЯ/файл).
STORE_DIR=/var/www/vpnkit-store
STORE_SITE=$STORE_DIR/site
STORE_PRODUCTS=$STORE_DIR/products
store_names() { local d; for d in "$STORE_SITE"/*; do [[ -L $d ]] && basename "$d"; done; return 0; }

# Forgejo (модуль git): код – /opt/forgejo/<версия>, данные и репозитории – $FORGEJO_HOME
# (пользователь forgejo), настройки – $FORGEJO_CONF (root:forgejo, только чтение для службы).
OPT_FORGEJO=/opt/forgejo
FORGEJO_HOME=/var/lib/forgejo
FORGEJO_CONF=/etc/forgejo/app.ini
forgejo_cli() { (cd "$FORGEJO_HOME" && runuser -u forgejo -- "$OPT_FORGEJO/current/forgejo" --config "$FORGEJO_CONF" --work-path "$FORGEJO_HOME" "$@"); }

# Галерея веб-приложений: страница – на APP_DOMAIN (app.example.org), каждое приложение –
# на своём поддомене ИМЯ.example.org: у него свои права (микрофон), хранилище, cookie и
# service worker. $APPS_ROOT/ИМЯ – ссылка на текущий релиз из $APPS_DATA/ИМЯ/releases,
# $APPS_GALLERY – страница галереи и копии иконок (с чужого поддомена их не пустил бы COEP).
APPS_ROOT=/var/www/vpnkit-apps
APPS_DATA=/var/www/vpnkit-apps-releases
APPS_GALLERY=/var/www/vpnkit-apps-gallery
app_zone() { echo "${APP_DOMAIN#*.}"; }
app_names() { local d; for d in "$APPS_ROOT"/*; do [[ -L $d ]] && basename "$d"; done; return 0; }

# Маскировка REALITY под свой поддомен (MASK_DOMAIN, например updates.example.org): SNI
# REALITY – он, а не чужой сайт; тем, кто не клиент, Xray показывает наш nginx с настоящим
# сертификатом и «сервером обновлений» – $UPDATES_ROOT (latest.json по сборкам магазина).
UPDATES_ROOT=/var/www/vpnkit-updates

cert_domains() { # домены общего сертификата: сайт, магазин, git, галерея и её приложения, маскировка
  local d; for d in ${SITE_DOMAINS-} ${STORE_DOMAIN-} ${GIT_DOMAIN-} ${APP_DOMAIN-} ${MASK_DOMAIN-}; do echo "$d"; done
  if [[ -n ${APP_DOMAIN-} ]]; then for d in $(app_names); do echo "$d.$(app_zone)"; done; fi
  return 0
}

html_esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g'; }
html_unesc() { sed 's/&lt;/</g; s/&gt;/>/g; s/&quot;/"/g; s/&#39;/'"'"'/g; s/&amp;/\&/g'; }

# app_title КАТАЛОГ ИМЯ – название приложения: name из манифеста (manifest.webmanifest у PWA,
# index.manifest.json у Godot), иначе <title>, иначе ИМЯ. app_icon КАТАЛОГ – путь иконки внутри
# каталога: последняя не-maskable из манифеста или index.icon.png; пусто, если нет.
app_manifest() { local m; for m in "$1/manifest.webmanifest" "$1/index.manifest.json"; do [[ -f $m ]] && { echo "$m"; return 0; }; done; return 0; }
app_title() {
  local m t=""; m=$(app_manifest "$1")
  [[ -z $m ]] || t=$(jq -r '.name // .short_name // empty' "$m" 2>/dev/null || true)
  [[ -n $t ]] || t=$(grep -o -m1 '<title>[^<]*' "$1/index.html" 2>/dev/null | sed 's/<title>//' | html_unesc || true)
  printf '%s' "${t:-$2}" | head -c 80
}
app_icon() {
  local m i=""; m=$(app_manifest "$1")
  [[ -z $m ]] || i=$(jq -r '[.icons[]? | select((.purpose // "any") | test("maskable") | not) | .src] | last // empty' "$m" 2>/dev/null || true)
  i=${i#/}
  [[ $i =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*\.(png|svg|webp|jpg)$ && -f $1/$i ]] || i=""
  [[ -n $i || ! -f $1/index.icon.png ]] || i=index.icon.png
  echo "$i"
}
# store_links ИМЯ – ссылки «Android» и «Windows» на раздел магазина, если там есть такие сборки.
store_links() {
  local l=""
  [[ -n ${STORE_DOMAIN-} && -L $STORE_SITE/$1 ]] || return 0
  if compgen -G "$STORE_SITE/$1/*.apk" >/dev/null; then l+="<a href=\"https://$STORE_DOMAIN/#$1\">Android</a>"; fi
  if compgen -G "$STORE_SITE/$1/*.exe" >/dev/null; then l+="<a href=\"https://$STORE_DOMAIN/#$1\">Windows</a>"; fi
  [[ -z $l ]] || echo "<div class=\"dl\">$l</div>"
}

# gallery_page – index.html галереи: карточка на каждое приложение со ссылкой на поддомен и,
# если есть, на его раздел магазина. Всё, что пришло из файлов приложения, экранируется.
gallery_page() {
  local n d title icon cards="" zone; zone=$(app_zone)
  install -d -m 755 "$APPS_GALLERY"
  rm -rf -- "$APPS_GALLERY/icons.new"; install -d -m 755 "$APPS_GALLERY/icons.new"
  for n in $(app_names); do
    d=$APPS_ROOT/$n
    title=$(app_title "$d" "$n" | html_esc); icon=$(app_icon "$d")
    if [[ -n $icon ]]; then
      install -m 644 "$d/$icon" "$APPS_GALLERY/icons.new/$n.${icon##*.}"; icon="icons/$n.${icon##*.}"
    fi
    cards+="<div class=\"card\"><a class=\"open\" href=\"https://$n.$zone/\">${icon:+<img src=\"$icon\" alt=\"\">}<span>$title</span></a>$(store_links "$n")</div>
"
  done
  [[ -n $cards ]] || cards='<p>Nothing here yet.</p>'
  cat >"$APPS_GALLERY/index.html.new" <<HTML
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Apps</title>
<style>
body{margin:0;min-height:100vh;font:16px/1.5 system-ui,sans-serif;background:#111;color:#eee}
main{max-width:56rem;margin:0 auto;padding:2rem 1rem}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(10rem,1fr));gap:1rem}
.card{display:flex;flex-direction:column;gap:.6rem;padding:1.2rem;border-radius:.8rem;background:#1d1d1d}
.open{display:flex;flex-direction:column;align-items:center;gap:.6rem;color:#eee;text-decoration:none;text-align:center}
.open:hover span{text-decoration:underline}.card img{width:96px;height:96px;border-radius:1.2rem;object-fit:cover}
.dl{display:flex;gap:.5rem;justify-content:center;font-size:.85rem}
.dl a{color:#8fd19e;text-decoration:none;padding:.15rem .6rem;border:1px solid #2e7d32;border-radius:1rem}
</style></head>
<body><main><h1>Apps</h1><div class="grid">
$cards</div></main></body></html>
HTML
  rm -rf -- "$APPS_GALLERY/icons.old"
  [[ ! -d $APPS_GALLERY/icons ]] || mv "$APPS_GALLERY/icons" "$APPS_GALLERY/icons.old"
  mv "$APPS_GALLERY/icons.new" "$APPS_GALLERY/icons"; rm -rf -- "$APPS_GALLERY/icons.old"
  chmod 644 "$APPS_GALLERY/index.html.new" && mv -f "$APPS_GALLERY/index.html.new" "$APPS_GALLERY/index.html"
}

# store_page – $STORE_SITE/index.html: раздел на каждое приложение (заголовок – название
# одноимённого приложения галереи или имя), в нём кнопка на каждую сборку *.apk (Android) и
# *.exe (Windows): имя, размер, SHA256; сборки с debug в имени помечены как тестовые. Имена
# файлов – только [A-Za-z0-9._-], в HTML они идут как есть.
store_page() {
  local p f n os size sum note items sections=""
  install -d -m 755 "$STORE_SITE"
  for p in $(store_names); do
    items=""
    for f in "$STORE_SITE/$p"/*.apk "$STORE_SITE/$p"/*.exe; do
      [[ -f $f ]] || continue
      n=${f##*/}
      [[ $n =~ ^[A-Za-z0-9._-]+$ ]] || die "Имя $n: допустимы только латиница, цифры, . _ -"
      if [[ $n == *.apk ]]; then os=Android; else os=Windows; fi
      note=""; [[ $n != *[Dd]ebug* ]] || note='<p class="test">Test build (debug signature): a release build will need a reinstall.</p>'
      size=$(numfmt --to=iec --suffix=B --format=%.1f "$(stat -c %s "$f")")
      sum=$(sha256sum "$f" | cut -d' ' -f1)
      items+="<div class=\"apk\"><a class=\"btn\" href=\"$p/$n\" download>Download for $os</a>
<p class=\"name\">$n · $size</p>$note<p class=\"sum\">SHA-256: $sum</p></div>
"
    done
    [[ -n $items ]] || continue
    sections+="<section id=\"$p\"><h2>$( { [[ -n ${APP_DOMAIN-} && -L $APPS_ROOT/$p ]] && app_title "$APPS_ROOT/$p" "$p" || printf '%s' "$p"; } | html_esc)</h2>
$items</section>
"
  done
  [[ -n $sections ]] || sections='<p>Builds for Android and Windows are coming soon.</p>'
  cat >"$STORE_SITE/index.html.new" <<HTML
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Download</title>
<style>
body{margin:0;min-height:100vh;font:16px/1.5 system-ui,sans-serif;background:#111;color:#eee}
main{max-width:36rem;margin:0 auto;padding:2rem 1rem;text-align:center}
section{margin:2.5rem 0;padding-top:1rem;border-top:1px solid #2a2a2a}
.btn{display:inline-block;padding:.8rem 2.4rem;border-radius:.5rem;background:#2e7d32;color:#fff;
text-decoration:none;font-weight:600}
.apk{margin:1.5rem 0}.name{margin:.6rem 0 0}.sum{font:12px monospace;color:#999;word-break:break-all}
.test{color:#e0b050;font-size:.85rem;margin:.3rem 0}
</style></head>
<body><main><h1>Download</h1>
$sections</main></body></html>
HTML
  chmod 644 "$STORE_SITE/index.html.new" && mv -f "$STORE_SITE/index.html.new" "$STORE_SITE/index.html"
  [[ -z ${MASK_DOMAIN-} ]] || updates_page
}

# updates_page – «сервер обновлений» на MASK_DOMAIN: latest.json с текущими сборками
# магазина (имя, платформа, размер, SHA256, ссылка в магазин) и короткая index.html.
# Содержимое настоящее – поддомен маскировки выглядит как обычная служба обновлений игры.
updates_page() {
  local p f n os items="[]"
  install -d -m 755 "$UPDATES_ROOT"
  if [[ -n ${STORE_DOMAIN-} ]]; then
    for p in $(store_names); do
      for f in "$STORE_SITE/$p"/*.apk "$STORE_SITE/$p"/*.exe; do
        [[ -f $f ]] || continue
        n=${f##*/}; [[ $n =~ ^[A-Za-z0-9._-]+$ ]] || continue
        if [[ $n == *.apk ]]; then os=android; else os=windows; fi
        items=$(jq -c --arg p "$p" --arg n "$n" --arg os "$os" --argjson size "$(stat -c %s "$f")" \
          --arg sum "$(sha256sum "$f" | cut -d' ' -f1)" --arg url "https://$STORE_DOMAIN/$p/$n" \
          --arg date "$(date -u -r "$f" +%FT%TZ)" \
          '. + [{product: $p, platform: $os, file: $n, size: $size, sha256: $sum, url: $url, published: $date}]' <<<"$items")
      done
    done
  fi
  jq -n --argjson b "$items" --arg now "$(date -u +%FT%TZ)" '{updated: $now, builds: $b}' >"$UPDATES_ROOT/latest.json.new"
  cat >"$UPDATES_ROOT/index.html.new" <<'HTML'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Update service</title></head>
<body><p>Update service. Current builds: <a href="latest.json">latest.json</a></p></body></html>
HTML
  chmod 644 "$UPDATES_ROOT/latest.json.new" "$UPDATES_ROOT/index.html.new"
  mv -f "$UPDATES_ROOT/latest.json.new" "$UPDATES_ROOT/latest.json"
  mv -f "$UPDATES_ROOT/index.html.new" "$UPDATES_ROOT/index.html"
}
