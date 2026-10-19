#!/usr/bin/env bash
# install.sh – ставит панель 3X-UI закреплённой версии и vpnctl в /opt, поднимает
# VLESS+REALITY на 127.0.0.1 и nginx на 443, который пропускает к нему трафик.
#
#   sudo ./install.sh [--ip ПУБЛИЧНЫЙ_IP] [--sni addons.mozilla.org] [--xhttp-sni www.samsung.com]
#                     [--mtproto-sni www.cloudflare.com] [--vless-enc] [--firewall]
#                     [--site-domain example.org --site-domain www.example.org]
#                     [--store-domain store.example.org]
#                     [--git-domain git.example.org [--git-ssh-port 2222]]
#                     [--app-domain app.example.org]
#                     [--mask-domain updates.example.org] [--fingerprint firefox]
#                     [--no-acme] [--offline-dir КАТАЛОГ]
#
# Подключения: VLESS+REALITY (TCP) и VLESS+XHTTP+REALITY за nginx на 443 по разным SNI,
# Hysteria2 с обфускацией salamander на UDP 443 и MTProto для Telegram (FakeTLS) за тем же
# nginx по своему SNI. Всё – в одной подписке.
#
# --vless-enc включает поверх XHTTP постквантовое шифрование VLESS (ML-KEM-768). Его
# понимают только клиенты на Xray 25.8+, а включается оно сразу для всех на XHTTP –
# поэтому выключено по умолчанию. Однажды включённое остаётся при повторной установке.
#
# --git-domain ставит Forgejo (версия в versions.env): HTTP только на 127.0.0.1 за nginx
# по SNI домена, встроенный SSH на --git-ssh-port, SQLite, регистрация закрыта, без
# обращений наружу. Администратор – vpnctl git admin ИМЯ.
#
# --mask-domain маскирует REALITY (TCP) под свой поддомен вместо чужого сайта: SNI – этот
# поддомен (DNS – на этот сервер), тем, кто не клиент, отвечает наш nginx с настоящим
# сертификатом и «сервером обновлений» (latest.json по сборкам магазина). Нет несовпадения
# SNI и IP, по которому DPI узнаёт REALITY с чужим SNI. Вернуть чужой сайт – --sni ДОМЕН.
#
# --fingerprint – отпечаток TLS клиента в ссылках REALITY (fp): firefox по умолчанию.
# Отпечаток chrome (и chromium-подобные edge, ios, randomized) DPI в РФ узнаёт: после 3
# соединений REALITY замирает, firefox и safari проходят (замер 2026-10-19).
#   sudo ./install.sh --uninstall [--purge] [-y]
#
# --uninstall убирает службу, /opt/3x-ui, /opt/vpnkit и правило nginx, но оставляет
# данные (/var/lib/x-ui, /etc/vpnkit) и пользователя xui – повторная установка их
# подхватит. --purge удаляет и их. Пакеты apt и копии в /root/vpnkit-backups не трогает.
#
# Что ставится и куда:
#   /opt/3x-ui/<версия>/   бинарники панели и Xray (root, только чтение)
#   /opt/vpnkit/           vpnctl и его библиотека
#   /var/lib/x-ui/         база и рабочие файлы панели (пользователь xui)
#   /etc/vpnkit/vpnkit.env порт, путь, логин, токен API панели (root, 600)
#   /etc/vpnkit/tls/       сертификат на IP: Let's Encrypt (lego) или самоподписанный
#   /opt/lego/<версия>/    ACME-клиент lego (root, только чтение)
#   /var/www/vpnkit/       сайт-приманка на 80 и на 443 для запросов не к REALITY
#
# Чего установщик НЕ делает: не ставит таймеров и самообновлений, не ходит в сеть
# кроме apt и скачивания архива 3X-UI (сумма сверяется с versions.env), не
# открывает панель наружу – вход в неё только через SSH-туннель.
[ -n "${BASH_VERSION:-}" ] || { echo "Запустите через bash." >&2; exit 1; }
set -Eeuo pipefail
export LC_ALL=C.UTF-8

SRC=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
# shellcheck source=lib/common.sh
. "$SRC/lib/common.sh"

OPT_XUI=/opt/3x-ui
OPT_KIT=/opt/vpnkit
XUI_HOME=/var/lib/x-ui
XUI_LOG=/var/log/x-ui
NGINX_STREAM=/etc/nginx/vpnkit-stream.conf
CACHE=/var/cache/vpnkit
OPT_LEGO=/opt/lego
WWW=/var/www/vpnkit
SITE_DIR=/var/www/vpnkit-site
ACME_ROOT=/var/www/vpnkit-acme
NGINX_SITE=/etc/nginx/conf.d/vpnkit.conf
NGINX_DEFAULT=/etc/nginx/sites-enabled/default
XUI_ENVS=("XUI_DB_FOLDER=$XUI_HOME" "XUI_BIN_FOLDER=$XUI_HOME/bin" "XUI_LOG_FOLDER=$XUI_LOG")

# ---------- параметры ----------

ARG_VLESS_ENC=no ARG_FIREWALL=no ARG_SITE_DOMAINS="" ARG_STORE_DOMAIN="" ARG_GIT_DOMAIN="" ARG_GIT_SSH_PORT="" ARG_APP_DOMAIN="" ARG_MASK_DOMAIN="" ARG_FP="" ARG_IP="" ARG_SNI="" ARG_XHTTP_SNI="" ARG_MTP_SNI="www.cloudflare.com" ARG_OFFLINE="" NO_ACME=no MODE=install PURGE=no YES=no
while [[ $# -gt 0 ]]; do
  case $1 in
    --ip) ARG_IP=${2-}; shift 2 ;;
    --sni) ARG_SNI=${2-}; shift 2 ;;
    --xhttp-sni) ARG_XHTTP_SNI=${2-}; shift 2 ;;
    --mtproto-sni) ARG_MTP_SNI=${2-}; shift 2 ;;
    --vless-enc) ARG_VLESS_ENC=yes; shift ;;
    --firewall) ARG_FIREWALL=yes; shift ;;
    --site-domain)
      [[ ${2-} =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$ && ${2-} == *.* ]] || die "--site-domain: доменное имя в нижнем регистре"
      ARG_SITE_DOMAINS+="${ARG_SITE_DOMAINS:+ }$2"; shift 2 ;;
    --store-domain)
      [[ ${2-} =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$ && ${2-} == *.* ]] || die "--store-domain: доменное имя в нижнем регистре"
      ARG_STORE_DOMAIN=$2; shift 2 ;;
    --git-domain)
      [[ ${2-} =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$ && ${2-} == *.* ]] || die "--git-domain: доменное имя в нижнем регистре"
      ARG_GIT_DOMAIN=$2; shift 2 ;;
    --app-domain)
      [[ ${2-} =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$ && ${2-} == *.* ]] || die "--app-domain: доменное имя в нижнем регистре"
      ARG_APP_DOMAIN=$2; shift 2 ;;
    --mask-domain)
      [[ ${2-} =~ ^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$ && ${2-} == *.* ]] || die "--mask-domain: доменное имя в нижнем регистре"
      ARG_MASK_DOMAIN=$2; shift 2 ;;
    --fingerprint)
      [[ ${2-} =~ ^(firefox|safari|chrome|edge|ios|android|360|qq|random|randomized)$ ]] || die "--fingerprint: firefox, safari, chrome, edge, ios, android, 360, qq, random, randomized"
      ARG_FP=$2; shift 2 ;;
    --git-ssh-port)
      [[ ${2-} =~ ^[0-9]+$ ]] && ((${2} >= 1025 && ${2} <= 65535)) || die "--git-ssh-port: порт 1025–65535"
      ARG_GIT_SSH_PORT=$2; shift 2 ;;
    --offline-dir) ARG_OFFLINE=${2-}; shift 2 ;;
    --no-acme) NO_ACME=yes; shift ;;
    --uninstall) MODE=uninstall; shift ;;
    --purge) PURGE=yes; shift ;;
    -y) YES=yes; shift ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    *) die "Неизвестный параметр: $1 (см. --help)" ;;
  esac
done
[[ -z $ARG_SNI || $ARG_SNI =~ ^[A-Za-z0-9.-]{1,253}$ ]] || die "--sni: доменное имя, например addons.mozilla.org"
[[ -z $ARG_XHTTP_SNI || $ARG_XHTTP_SNI =~ ^[A-Za-z0-9.-]{1,253}$ ]] || die "--xhttp-sni: доменное имя, например www.samsung.com"
[[ $ARG_MTP_SNI =~ ^[A-Za-z0-9.-]{1,253}$ ]] || die "--mtproto-sni: доменное имя, например www.cloudflare.com"
[[ -z $ARG_SNI || -z $ARG_MASK_DOMAIN ]] || die "--sni и --mask-domain задают одно и то же (SNI REALITY) – укажите что-то одно"

[[ $EUID -eq 0 ]] || die "Запустите от root."
command -v apt-get >/dev/null || die "Нужен Debian или Ubuntu (apt-get)."
case $(uname -m) in
  x86_64) ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) die "Архитектура $(uname -m) не поддерживается (нужна amd64 или arm64)." ;;
esac

read_env "$SRC/versions.env" XUI_VERSION XUI_URL_BASE "XUI_SHA256_$ARCH" LEGO_VERSION LEGO_URL_BASE "LEGO_SHA256_$ARCH" \
  FORGEJO_VERSION FORGEJO_URL_BASE "FORGEJO_SHA256_$ARCH"
sha_var="XUI_SHA256_$ARCH"; XUI_SHA256=${!sha_var-}
sha_var="LEGO_SHA256_$ARCH"; LEGO_SHA256=${!sha_var-}
[[ $XUI_VERSION =~ ^v[0-9]+(\.[0-9]+)+$ && $XUI_SHA256 =~ ^[0-9a-f]{64}$ ]] || die "versions.env повреждён (3X-UI)"
[[ $LEGO_VERSION =~ ^v[0-9]+(\.[0-9]+)+$ && $LEGO_SHA256 =~ ^[0-9a-f]{64}$ ]] || die "versions.env повреждён (lego)"
sha_var="FORGEJO_SHA256_$ARCH"; FORGEJO_SHA256=${!sha_var-}
[[ $FORGEJO_VERSION =~ ^v[0-9]+(\.[0-9]+)+$ && $FORGEJO_SHA256 =~ ^[0-9a-f]{64}$ ]] || die "versions.env повреждён (Forgejo)"

# Без systemd (контейнер для тестов) службы запускаются напрямую.
has_systemd() { [[ -d /run/systemd/system ]]; }

rand_alnum() { openssl rand -base64 64 | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c "$1"; }
port_free() { ! ss -Hltn "sport = :$1" | grep -q .; }
rand_port() {
  local p
  for _ in $(seq 50); do p=$((20000 + $(od -An -N2 -tu2 /dev/urandom) % 40000)); port_free "$p" && { echo "$p"; return; }; done
  die "Не нашёл свободный порт"
}
wait_port() { # порт секунд
  for _ in $(seq "$2"); do ss -Hltn "sport = :$1" | grep -q . && return 0; sleep 1; done
  return 1
}
xui_cli() { runuser -u xui -- env "${XUI_ENVS[@]}" "$OPT_XUI/current/x-ui" "$@"; }

# fetch_pinned ИМЯ URL SHA256 ФАЙЛ – кладёт в ФАЙЛ архив с заданной суммой. Порядок:
# кэш /var/cache/vpnkit, --offline-dir, загрузка по https. Сумма сверяется всегда,
# проверенный архив остаётся в кэше: повторная установка не зависит от сети.
fetch_pinned() {
  local name=$1 url=$2 sum=$3 out=$4 src=""
  if [[ -f $CACHE/$name && $(sha256sum "$CACHE/$name" | cut -d' ' -f1) == "$sum" ]]; then
    src=$CACHE/$name
  elif [[ -n $ARG_OFFLINE && -f $ARG_OFFLINE/$name ]]; then
    src=$ARG_OFFLINE/$name
  fi
  if [[ -n $src ]]; then
    cp -- "$src" "$out"
  else
    say "Скачиваю $name"
    curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -m 300 -o "$out" "$url"
  fi
  local got; got=$(sha256sum "$out" | cut -d' ' -f1)
  [[ $got == "$sum" ]] || die "SHA256 $name: $got не совпал с versions.env – ничего не ставлю."
  install -d -m 700 "$CACHE"
  [[ $src == "$CACHE/$name" ]] || install -m 600 "$out" "$CACHE/$name"
}

# Частный или служебный адрес – Let's Encrypt его не проверит.
private_ip() { [[ $1 =~ ^(10\.|127\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|169\.254\.) ]]; }

# ---------- удаление ----------

uninstall() {
  local what="службы x-ui и vpnkit-cert, /opt/3x-ui, /opt/lego, /opt/vpnkit, vpnctl, правила nginx и сайт-приманку"
  [[ -d $OPT_FORGEJO ]] && what+=", служба forgejo и /opt/forgejo"
  [[ $PURGE == yes ]] && what+=", а также базу клиентов /var/lib/x-ui, /etc/vpnkit (ключи, сертификат), кэш, логи и пользователя xui"
  [[ $PURGE == yes && -d $FORGEJO_HOME ]] && what+=", ${Y}репозитории и базу Forgejo $FORGEJO_HOME${N}, /etc/forgejo и пользователя forgejo"
  if [[ $YES != yes ]]; then
    [[ -t 0 ]] || die "Без терминала удаление только с -y"
    local ans=""
    echo "Будут удалены: $what."
    [[ $PURGE == yes ]] && echo "${Y}Клиенты и ключи будут потеряны безвозвратно – сначала: vpnctl backup${N}"
    read -rp "Продолжить? [y/N] " ans
    [[ $ans =~ ^[yYдД]$ ]] || { echo "Отменено."; exit 0; }
  fi

  NGINX_DEFAULT_OFF=no
  [[ -f $VPNKIT_ENV ]] && read_env "$VPNKIT_ENV" NGINX_DEFAULT_OFF
  if has_systemd; then
    systemctl disable --now x-ui vpnkit-cert.timer >/dev/null 2>&1 || true
    systemctl disable --now forgejo >/dev/null 2>&1 || true
  else
    pkill -u forgejo -f "^$OPT_FORGEJO/" 2>/dev/null || true
    pkill -u xui -f "^$OPT_XUI/" 2>/dev/null || true
    pkill -u xui -f "^$XUI_HOME/bin/" 2>/dev/null || true
    sleep 2
  fi
  rm -f /etc/systemd/system/x-ui.service /etc/systemd/system/vpnkit-cert.service /etc/systemd/system/vpnkit-cert.timer \
    /etc/systemd/system/forgejo.service
  has_systemd && systemctl daemon-reload

  # nginx: убираем только своё – include и файл stream; остальной конфиг не трогаем.
  if [[ -f /etc/nginx/nginx.conf ]] && grep -qxF "include $NGINX_STREAM;" /etc/nginx/nginx.conf; then
    local tmp; tmp=$(mktemp)
    grep -vxF "include $NGINX_STREAM;" /etc/nginx/nginx.conf >"$tmp"
    cat "$tmp" >/etc/nginx/nginx.conf; rm -f "$tmp"
  fi
  rm -f "$NGINX_STREAM" "$NGINX_SITE"
  rm -rf -- "$WWW" "$SITE_DIR" "$STORE_DIR" "$APPS_ROOT" "$APPS_DATA" "$APPS_GALLERY" "$UPDATES_ROOT" "$ACME_ROOT" /etc/nginx/vpnkit-site-headers.conf
  if [[ $NGINX_DEFAULT_OFF == yes && -e /etc/nginx/sites-available/default && ! -e $NGINX_DEFAULT ]]; then
    ln -s /etc/nginx/sites-available/default "$NGINX_DEFAULT"
  fi
  if command -v nginx >/dev/null && nginx -t -q 2>/dev/null; then
    if has_systemd; then systemctl reload nginx 2>/dev/null || true
    elif pgrep -x nginx >/dev/null; then nginx -s reload; fi
  else
    warn "nginx -t не проходит после удаления правила – проверьте /etc/nginx/nginx.conf"
  fi
  # reload асинхронный: ждём, пока nginx отпустит 443.
  for _ in $(seq 10); do port_free 443 && break; sleep 1; done
  port_free 443 || warn "443 всё ещё кто-то слушает: ss -ltnp 'sport = :443'"

  rm -f /usr/local/sbin/vpnctl
  rm -rf -- "$OPT_KIT" "$OPT_XUI" "$OPT_LEGO" "$OPT_FORGEJO"

  if [[ $PURGE == yes ]]; then
    rm -rf -- "$XUI_HOME" "$XUI_LOG" /etc/vpnkit "$CACHE"
    # Firewall vpnkit: снимаем свою таблицу и возвращаем исходный nftables.conf.
    if grep -qs "table inet vpnkit_fw" /etc/nftables.conf; then
      nft delete table inet vpnkit_fw 2>/dev/null || true
      if [[ -f /etc/nftables.conf.orig ]]; then mv -f /etc/nftables.conf.orig /etc/nftables.conf; else rm -f /etc/nftables.conf; fi
    fi
    id xui >/dev/null 2>&1 && userdel xui
    rm -rf -- "$FORGEJO_HOME" /etc/forgejo
    if id forgejo >/dev/null 2>&1; then userdel forgejo; fi
    say "vpnkit удалён полностью."
  else
    say "vpnkit удалён. Данные оставлены: $XUI_HOME, /etc/vpnkit, пользователь xui."
    echo "  Вернуть: ./install.sh (подхватит клиентов и ключи). Стереть всё: ./install.sh --uninstall --purge"
  fi
  command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active' &&
    echo "  Правило ufw для 443/tcp оставлено: ufw delete allow 443/tcp"
  echo "  Пакеты apt (nginx, age, ...) и копии в /root/vpnkit-backups не тронуты."
}
if [[ $MODE == uninstall ]]; then uninstall; exit 0; fi

# ---------- пакеты и пользователь ----------

PKGS=(ca-certificates curl jq openssl iproute2 nginx libnginx-mod-stream qrencode age sqlite3 nftables rsync)
# Forgejo нужен git, архив релиза – .xz.
if [[ -n $ARG_GIT_DOMAIN ]] || grep -qs '^GIT_DOMAIN=.' "$VPNKIT_ENV"; then PKGS+=(git xz-utils); fi
# Пакеты уже стоят (повторная установка) – apt не трогаем: быстрее и без зеркал.
if dpkg-query -W -f='${Status}\n' "${PKGS[@]}" 2>/dev/null | grep -vqx 'install ok installed' ||
   (( $(dpkg-query -W -f='${Status}\n' "${PKGS[@]}" 2>/dev/null | wc -l) < ${#PKGS[@]} )); then
  say "Пакеты: nginx со stream, curl, jq, openssl, qrencode, age, sqlite3"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends "${PKGS[@]}" >/dev/null
fi

id xui >/dev/null 2>&1 || useradd --system --home-dir "$XUI_HOME" --no-create-home --shell /usr/sbin/nologin xui
install -d -o xui -g xui -m 750 "$XUI_HOME" "$XUI_HOME/bin" "$XUI_LOG"
install -d -o root -g root -m 700 /etc/vpnkit

# ---------- 3X-UI в /opt ----------

tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT

dest="$OPT_XUI/$XUI_VERSION"
if [[ ! -x $dest/x-ui ]]; then
  fetch_pinned "x-ui-$XUI_VERSION-linux-$ARCH.tar.gz" "$XUI_URL_BASE/$XUI_VERSION/x-ui-linux-$ARCH.tar.gz" \
    "$XUI_SHA256" "$tmp/x-ui.tar.gz"
  tar -xzf "$tmp/x-ui.tar.gz" -C "$tmp" --no-same-owner --no-same-permissions
  # -f, а не -x: на /tmp с noexec бит исполнения не проверить; права выставляются ниже.
  [[ -f $tmp/x-ui/x-ui && -f $tmp/x-ui/bin/xray-linux-$ARCH ]] || die "В архиве нет x-ui или xray"
  install -d -m 755 "$OPT_XUI"
  chmod -R u=rwX,go=rX "$tmp/x-ui"
  chmod 755 "$tmp/x-ui/x-ui" "$tmp/x-ui/bin/xray-linux-$ARCH"
  mv "$tmp/x-ui" "$dest"
  chown -R root:root "$dest"
fi
# Сменилась версия – панель потом перезапускается; иначе повторная установка её не трогает.
old_current=$(readlink "$OPT_XUI/current" 2>/dev/null || true)
ln -sfn "$dest" "$OPT_XUI/current"
XUI_CHANGED=0; [[ $old_current == "$dest" ]] || XUI_CHANGED=1
say "3X-UI $XUI_VERSION: $dest"

lego_dest="$OPT_LEGO/$LEGO_VERSION"
if [[ ! -x $lego_dest/lego ]]; then
  fetch_pinned "lego_${LEGO_VERSION}_linux_$ARCH.tar.gz" \
    "$LEGO_URL_BASE/$LEGO_VERSION/lego_${LEGO_VERSION}_linux_$ARCH.tar.gz" "$LEGO_SHA256" "$tmp/lego.tar.gz"
  tar -xzf "$tmp/lego.tar.gz" -C "$tmp" --no-same-owner --no-same-permissions lego
  install -d -m 755 "$lego_dest"
  install -m 755 -o root -g root "$tmp/lego" "$lego_dest/lego"
fi
ln -sfn "$lego_dest" "$OPT_LEGO/current"

# Xray – ссылкой на бинарник в /opt (xui его не изменит), геобазы – копией: панель
# умеет их обновлять и пишет рядом config.json.
ln -sfn "$OPT_XUI/current/bin/xray-linux-$ARCH" "$XUI_HOME/bin/xray-linux-$ARCH"
# mtg (MTProto) панель ищет там же; имя ссылки = имя бинарника, по нему она снимает зависшие процессы.
ln -sfn "$OPT_XUI/current/bin/mtg-linux-$ARCH" "$XUI_HOME/bin/mtg-linux-$ARCH"
for f in "$OPT_XUI/current/bin/"geo*.dat; do
  [[ -e $XUI_HOME/bin/${f##*/} ]] || install -o xui -g xui -m 640 "$f" "$XUI_HOME/bin/"
done

# ---------- vpnctl в /opt ----------

install -d -m 755 "$OPT_KIT" "$OPT_KIT/bin" "$OPT_KIT/lib"
install -m 755 "$SRC/bin/vpnctl" "$OPT_KIT/bin/vpnctl"
install -m 644 "$SRC/lib/common.sh" "$OPT_KIT/lib/common.sh"
install -m 644 "$SRC/versions.env" "$OPT_KIT/versions.env"
ln -sfn "$OPT_KIT/bin/vpnctl" /usr/local/sbin/vpnctl

# ---------- настройки панели ----------

if [[ -f $VPNKIT_ENV ]]; then
  read_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"
  say "Беру существующие настройки из $VPNKIT_ENV"
fi
PANEL_PORT=${PANEL_PORT:-$(rand_port)}
PANEL_PATH=${PANEL_PATH:-$(rand_alnum 18)}
PANEL_USER=${PANEL_USER:-$(rand_alnum 12)}
PANEL_PASS=${PANEL_PASS:-$(rand_alnum 28)}
XRAY_PORT=${XRAY_PORT:-$(rand_port)}
# SNI: явный флаг важнее сохранённого (так его меняют на работающем сервере), иначе –
# сохранённый, иначе – значение по умолчанию вне списка рискованных у Xray. Маскировка под
# свой поддомен (--mask-domain) задаёт SNI сама; --sni её снимает.
if [[ -n $ARG_MASK_DOMAIN ]]; then MASK_DOMAIN=$ARG_MASK_DOMAIN; elif [[ -n $ARG_SNI ]]; then MASK_DOMAIN=""; fi
MASK_DOMAIN=${MASK_DOMAIN-}
REALITY_SNI=${MASK_DOMAIN:-${ARG_SNI:-${REALITY_SNI:-addons.mozilla.org}}}
REALITY_FP=${ARG_FP:-${REALITY_FP:-firefox}}
SUB_PORT=${SUB_PORT:-$(rand_port)}
SUB_PATH=${SUB_PATH:-$(rand_alnum 20)}
SITE_PORT=${SITE_PORT:-$(rand_port)}
XHTTP_PORT=${XHTTP_PORT:-$(rand_port)}
XHTTP_SNI=${ARG_XHTTP_SNI:-${XHTTP_SNI:-www.samsung.com}}
[[ $XHTTP_SNI != "$REALITY_SNI" ]] || die "SNI XHTTP должен отличаться от SNI REALITY: nginx разводит подключения по SNI"
for sni in "$REALITY_SNI" "$XHTTP_SNI"; do
  if risky_sni "$sni"; then
    warn "$sni – из целей, на которые Xray предупреждает как на повышающие риск блокировки; лучше сайт из сети вашего хостера"
  fi
done
XHTTP_PATH=${XHTTP_PATH:-$(rand_alnum 12)}
HY2_OBFS=${HY2_OBFS:-$(rand_alnum 24)}
MTP_PORT=${MTP_PORT:-$(rand_port)}
MTP_SNI=${MTP_SNI:-$ARG_MTP_SNI}
[[ $MTP_SNI != "$REALITY_SNI" && $MTP_SNI != "$XHTTP_SNI" ]] || die "SNI MTProto должен отличаться от SNI REALITY и XHTTP"
[[ $ARG_VLESS_ENC == yes ]] && VLESS_ENC=yes
VLESS_ENC=${VLESS_ENC:-no}
# Firewall: по флагу, либо если таблица vpnkit_fw уже стоит (её принимаем под управление).
if [[ $ARG_FIREWALL == yes ]] || grep -qs 'table inet vpnkit_fw' /etc/nftables.conf; then FIREWALL=yes; fi
FIREWALL=${FIREWALL:-no}
# Домены сайта: явные флаги заменяют сохранённый список, иначе он остаётся.
if [[ -n $ARG_SITE_DOMAINS ]]; then SITE_DOMAINS=$ARG_SITE_DOMAINS; fi
SITE_DOMAINS=${SITE_DOMAINS-}
if [[ -n $ARG_STORE_DOMAIN ]]; then STORE_DOMAIN=$ARG_STORE_DOMAIN; fi
STORE_DOMAIN=${STORE_DOMAIN-}
if [[ -n $ARG_APP_DOMAIN ]]; then APP_DOMAIN=$ARG_APP_DOMAIN; fi
APP_DOMAIN=${APP_DOMAIN-}
if [[ -n $ARG_GIT_DOMAIN ]]; then GIT_DOMAIN=$ARG_GIT_DOMAIN; fi
GIT_DOMAIN=${GIT_DOMAIN-}
if [[ -n $GIT_DOMAIN ]]; then
  GIT_PORT=${GIT_PORT:-$(rand_port)}
  GIT_SSH_PORT=${ARG_GIT_SSH_PORT:-${GIT_SSH_PORT:-2222}}
fi
# Поддомен маскировки – только свой: SNI целиком уходит в Xray, сайтом он быть не может.
# grep без -q: под pipefail ранний выход grep обрывал бы cert_domains (SIGPIPE) – совпадение терялось.
if [[ -n $MASK_DOMAIN ]] && MASK_DOMAIN="" cert_domains | grep -xF "$MASK_DOMAIN" >/dev/null; then
  die "--mask-domain $MASK_DOMAIN уже занят сайтом, магазином, git или галереей – нужен отдельный поддомен"
fi
NGINX_DEFAULT_OFF=${NGINX_DEFAULT_OFF:-no}
if [[ -n $ARG_IP ]]; then
  PUBLIC_IP=$ARG_IP
elif [[ -z ${PUBLIC_IP-} ]]; then
  # Адрес берём из таблицы маршрутов, без обращения к внешним сервисам.
  PUBLIC_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')
  warn "Публичный IP определён по маршруту: ${PUBLIC_IP:-нет}. За NAT укажите его явно: --ip"
fi
[[ $PUBLIC_IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Нужен IPv4-адрес сервера: --ip 203.0.113.10"
if [[ $NO_ACME == yes ]]; then ACME=no
elif private_ip "$PUBLIC_IP"; then ACME=no; warn "$PUBLIC_IP – частный адрес: Let's Encrypt его не проверит, сертификат будет самоподписанным"
else ACME=${ACME:-yes}; fi

# Пароль на время вызова виден в ps – других способов передать его x-ui нет;
# вызов однократный и идёт от root до запуска служб.
xui_cli setting -port "$PANEL_PORT" -username "$PANEL_USER" -password "$PANEL_PASS" \
  -webBasePath "/$PANEL_PATH/" -listenIP 127.0.0.1 >/dev/null
API_TOKEN=$(xui_cli setting -getApiToken -tokenName vpnkit | sed -n 's/^apiToken: //p')
[[ -n $API_TOKEN ]] || die "x-ui не выдал токен API"
write_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"

# ---------- сертификат ----------

# Сертификат: пока Let's Encrypt не выпустил свой, nginx работает на самоподписанном.
install -d -m 700 "$VPNKIT_TLS"
if [[ ! -s $VPNKIT_TLS/fullchain.pem ]]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -subj "/CN=$PUBLIC_IP" -addext "subjectAltName=IP:$PUBLIC_IP" \
    -keyout "$VPNKIT_TLS/privkey.pem" -out "$VPNKIT_TLS/fullchain.pem" 2>/dev/null
  chmod 600 "$VPNKIT_TLS/privkey.pem"
fi

# Копия для Xray (Hysteria2): xui читает её, но не /etc/vpnkit.
install -d -o root -g xui -m 750 "$XUI_HOME/tls"
install -o root -g xui -m 640 "$VPNKIT_TLS/fullchain.pem" "$XUI_HOME/tls/fullchain.pem"
install -o root -g xui -m 640 "$VPNKIT_TLS/privkey.pem" "$XUI_HOME/tls/privkey.pem"

# ---------- служба x-ui ----------

cat >"$tmp/x-ui.service" <<UNIT
[Unit]
Description=3X-UI panel (vpnkit)
After=network-online.target
Wants=network-online.target

[Service]
User=xui
Group=xui
WorkingDirectory=$XUI_HOME
Environment=${XUI_ENVS[0]} ${XUI_ENVS[1]} ${XUI_ENVS[2]}
ExecStart=$OPT_XUI/current/x-ui
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=$XUI_HOME $XUI_LOG
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
# Только право занять порт ниже 1024 (Hysteria2 на UDP 443), больше ничего.
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
UNIT

start_xui() {
  if has_systemd; then
    systemctl daemon-reload
    systemctl enable -q x-ui
    systemctl restart x-ui
  else
    pkill -u xui -f "$OPT_XUI/current/x-ui" 2>/dev/null || true
    sleep 1
    # Как в юните: от xui и с одним CAP_NET_BIND_SERVICE.
    (cd "$XUI_HOME" && setpriv --reuid=xui --regid=xui --init-groups --inh-caps=+net_bind_service \
      --ambient-caps=+net_bind_service env "${XUI_ENVS[@]}" setsid "$OPT_XUI/current/x-ui" \
      >>"$XUI_LOG/stdout.log" 2>&1 </dev/null &)
  fi
  wait_port "$PANEL_PORT" 30 || die "Панель не поднялась на 127.0.0.1:$PANEL_PORT (лог: $XUI_LOG)"
}
if ! cmp -s "$tmp/x-ui.service" /etc/systemd/system/x-ui.service; then
  install -m 644 "$tmp/x-ui.service" /etc/systemd/system/x-ui.service; XUI_CHANGED=1
fi
xui_running() {
  if has_systemd; then systemctl is-active -q x-ui; else pgrep -u xui -f "^$OPT_XUI/current/x-ui" >/dev/null; fi
}
# Перезапуск панели перезапускает и Xray – у клиентов рвутся соединения. Только по делу.
if [[ $XUI_CHANGED == 1 ]] || ! xui_running; then
  say "Запускаю панель от пользователя xui на 127.0.0.1:$PANEL_PORT"
  start_xui
else
  say "Панель уже работает, версия и юнит прежние – без перезапуска"
  if has_systemd; then systemctl enable -q x-ui; fi
fi

# Встроенная подписка 3X-UI: только loopback (по умолчанию она слушает все
# интерфейсы на 2096), свой порт и секретный путь; снаружи – через nginx по HTTPS.
all=$(api POST setting/all)
want=$(jq -c --argjson port "$SUB_PORT" --arg path "/$SUB_PATH/" --arg uri "https://$PUBLIC_IP/$SUB_PATH/" \
  '.subEnable = true | .subListen = "127.0.0.1" | .subPort = $port | .subPath = $path | .subURI = $uri
   | .subCertFile = "" | .subKeyFile = ""' <<<"$all")
if ! json_eq "$want" "$all"; then
  api POST setting/update "$want" >/dev/null
  say "Подписка 3X-UI: 127.0.0.1:$SUB_PORT, наружу https://$PUBLIC_IP/…"
  start_xui
fi
wait_port "$SUB_PORT" 30 || die "Подписка 3X-UI не поднялась на 127.0.0.1:$SUB_PORT"

# ---------- подключение VLESS + REALITY ----------

if [[ -n ${INBOUND_ID-} ]] && api GET "inbounds/get/$INBOUND_ID" >/dev/null 2>&1; then
  say "Подключение #$INBOUND_ID уже есть"
else
  keys=$(api GET server/getNewX25519Cert)
  body=$(jq -nc --arg ip "$PUBLIC_IP" --arg sni "$REALITY_SNI" --argjson port "$XRAY_PORT" \
    --arg priv "$(jq -r '.privateKey' <<<"$keys")" --arg pub "$(jq -r '.publicKey' <<<"$keys")" --argjson sids "$(short_ids)" '{
    enable: true, remark: "vless-reality", listen: "127.0.0.1", port: $port, protocol: "vless",
    expiryTime: 0, total: 0,
    settings: {clients: [], decryption: "none", fallbacks: []},
    streamSettings: {
      network: "tcp",
      tcpSettings: {acceptProxyProtocol: true, header: {type: "none"}},
      security: "reality",
      externalProxy: [{forceTls: "same", dest: $ip, port: 443, remark: ""}],
      realitySettings: {show: false, xver: 0, target: ($sni + ":443"), serverNames: [$sni],
        privateKey: $priv, shortIds: $sids,
        settings: {publicKey: $pub, fingerprint: "firefox", spiderX: ""}}
    },
    sniffing: {enabled: true, destOverride: ["http", "tls", "quic"]}
  }')
  INBOUND_ID=$(api POST inbounds/add "$body" | jq -r '.id')
  [[ $INBOUND_ID =~ ^[0-9]+$ ]] || die "Панель не вернула id подключения"
  write_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"
  say "Создано подключение VLESS+REALITY #$INBOUND_ID (маскировка: $REALITY_SNI)"
fi

# ---------- VLESS + XHTTP + REALITY ----------

if [[ -n ${XHTTP_ID-} ]] && api GET "inbounds/get/$XHTTP_ID" >/dev/null 2>&1; then
  say "Подключение XHTTP #$XHTTP_ID уже есть"
else
  keys=$(api GET server/getNewX25519Cert)
  body=$(jq -nc --arg ip "$PUBLIC_IP" --arg sni "$XHTTP_SNI" --argjson port "$XHTTP_PORT" --arg path "/$XHTTP_PATH" \
    --arg priv "$(jq -r '.privateKey' <<<"$keys")" --arg pub "$(jq -r '.publicKey' <<<"$keys")" --argjson sids "$(short_ids)" '{
    enable: true, remark: "vless-xhttp", listen: "127.0.0.1", port: $port, protocol: "vless",
    expiryTime: 0, total: 0,
    settings: {clients: [], decryption: "none", encryption: "none"},
    streamSettings: {
      network: "xhttp", security: "reality",
      xhttpSettings: {path: $path, host: "", mode: "auto"},
      sockopt: {acceptProxyProtocol: true},
      externalProxy: [{forceTls: "same", dest: $ip, port: 443, remark: ""}],
      realitySettings: {show: false, xver: 0, target: ($sni + ":443"), serverNames: [$sni],
        privateKey: $priv, shortIds: $sids,
        settings: {publicKey: $pub, fingerprint: "firefox", spiderX: ""}}
    },
    sniffing: {enabled: true, destOverride: ["http", "tls", "quic"]}
  }')
  XHTTP_ID=$(api POST inbounds/add "$body" | jq -r '.id')
  [[ $XHTTP_ID =~ ^[0-9]+$ ]] || die "Панель не вернула id подключения XHTTP"
  write_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"
  say "Создано подключение VLESS+XHTTP+REALITY #$XHTTP_ID (маскировка: $XHTTP_SNI)"
fi

# ---------- Hysteria2 на UDP 443 ----------

if [[ -n ${HY2_ID-} ]] && api GET "inbounds/get/$HY2_ID" >/dev/null 2>&1; then
  say "Подключение Hysteria2 #$HY2_ID уже есть"
else
  body=$(jq -nc --arg ip "$PUBLIC_IP" --arg obfs "$HY2_OBFS" --arg dir "$XUI_HOME/tls" '{
    enable: true, remark: "hysteria2", listen: "", port: 443, protocol: "hysteria",
    expiryTime: 0, total: 0,
    settings: {version: 2, clients: []},
    streamSettings: {
      network: "hysteria", security: "tls",
      hysteriaSettings: {version: 2, udpIdleTimeout: 60},
      tlsSettings: {serverName: $ip, alpn: ["h3"],
        certificates: [{certificateFile: ($dir + "/fullchain.pem"), keyFile: ($dir + "/privkey.pem")}],
        settings: {fingerprint: "", pinnedPeerCertSha256: [], verifyPeerCertByName: ""}},
      finalmask: {udp: [{type: "salamander", settings: {password: $obfs}}]},
      externalProxy: [{dest: $ip, port: 443, remark: ""}]
    },
    sniffing: {enabled: true, destOverride: ["http", "tls", "quic"]}
  }')
  HY2_ID=$(api POST inbounds/add "$body" | jq -r '.id')
  [[ $HY2_ID =~ ^[0-9]+$ ]] || die "Панель не вернула id подключения Hysteria2"
  write_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"
  say "Создано подключение Hysteria2 #$HY2_ID (UDP 443, обфускация salamander)"
fi

# ---------- защита от DPI ----------

# Идемпотентно: на новых и на старых установках доводит подключения до нужного вида.
# harden_inbound ID SNI [ЦЕЛЬ XVER] – защита REALITY, отпечаток клиента REALITY_FP в ссылках и
# цель маскировки (по умолчанию SNI:443, без PROXY protocol); на XHTTP при VLESS_ENC=yes ещё и ML-KEM.
harden_inbound() {
  local id=$1 sni=$2 target=${3:-$2:443} xver=${4:-0} inb new enc="null"
  inb=$(api GET "inbounds/get/$id")
  if [[ $id == "$XHTTP_ID" && $VLESS_ENC == yes ]] &&
     [[ $(jq -r '(.settings | if type == "string" then fromjson else . end).decryption // "none"' <<<"$inb") == none ]]; then
    enc=$(api GET server/getNewVlessEnc | jq -c '.auths[] | select(.id == "mlkem768") | {decryption, encryption}')
    [[ $enc != "" && $enc != null ]] || die "Панель не выдала ключи ML-KEM-768"
    warn "Включаю ML-KEM на XHTTP: пользователям, у кого он уже был, нужно обновить подписку"
  fi
  new=$(jq -c --argjson enc "$enc" --arg sni "$sni" --arg target "$target" --argjson xver "$xver" --arg fp "$REALITY_FP" "$REALITY_HARDEN"'
    def s(f): if type == "string" then (fromjson | f | tojson) else f end;
    .streamSettings |= s(.realitySettings |= (harden | .serverNames = [$sni] | .target = $target | .xver = $xver | .settings.fingerprint = $fp))
    | if $enc != null then .settings |= s(.decryption = $enc.decryption | .encryption = $enc.encryption) else . end' <<<"$inb")
  if ! json_eq "$new" "$inb"; then
    api POST "inbounds/update/$id" "$new" >/dev/null
    say "Подключение #$id: защита REALITY, SNI $sni, цель $target, отпечаток $REALITY_FP$( [[ $enc != null ]] && echo ", ML-KEM-768")"
    if [[ -n $ARG_SNI$ARG_XHTTP_SNI$ARG_MASK_DOMAIN$ARG_FP ]] || [[ $(jq -r '(.streamSettings | if type == "string" then fromjson else . end).realitySettings.settings.fingerprint' <<<"$inb") != "$REALITY_FP" ]]; then warn "Если SNI или отпечаток сменились – пользователям нужно обновить подписку"; fi
  fi
}
# Маскировка под свой поддомен: не-клиентов REALITY отдаёт нашему nginx (сайт поддомена с
# настоящим сертификатом) напрямую на loopback, адрес клиента – по PROXY protocol, как от stream.
if [[ -n $MASK_DOMAIN ]]; then harden_inbound "$INBOUND_ID" "$REALITY_SNI" "127.0.0.1:$SITE_PORT" 1
else harden_inbound "$INBOUND_ID" "$REALITY_SNI"; fi
harden_inbound "$XHTTP_ID" "$XHTTP_SNI"

# Закрепить сертификат в ссылках Hysteria2 (для самоподписанного) и перезапустить Xray.
/usr/local/sbin/vpnctl cert sync >/dev/null

# ---------- MTProto для Telegram ----------

# mtg (отдельный процесс от xui) слушает 127.0.0.1 и принимает proxy_protocol от nginx.
# Ссылка tg:// получает IP:443 через запись Host: externalProxy для mtproto панель стирает.
if [[ -n ${MTP_ID-} ]] && api GET "inbounds/get/$MTP_ID" >/dev/null 2>&1; then
  say "Подключение MTProto #$MTP_ID уже есть"
else
  body=$(jq -nc --argjson port "$MTP_PORT" --arg sni "$MTP_SNI" '{
    enable: true, remark: "telegram", listen: "127.0.0.1", port: $port, protocol: "mtproto",
    expiryTime: 0, total: 0,
    settings: {fakeTlsDomain: $sni, proxyProtocolListener: true, clients: []}
  }')
  MTP_ID=$(api POST inbounds/add "$body" | jq -r '.id')
  [[ $MTP_ID =~ ^[0-9]+$ ]] || die "Панель не вернула id подключения MTProto"
  api POST hosts/add "$(jq -nc --argjson id "$MTP_ID" --arg ip "$PUBLIC_IP" \
    '{inboundIds: [$id], remark: "tg", hosts: [$ip], port: 443, security: "same"}')" >/dev/null
  write_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"
  say "Создано подключение MTProto #$MTP_ID (FakeTLS: $MTP_SNI)"
fi

# Порядок в подписке: приложения по умолчанию берут первое подключение. XHTTP первым –
# на мобильных сетях долгое TCP-соединение REALITY замирает после ~16 КБ, а XHTTP (много
# коротких запросов) и Hysteria2 (UDP) проходят. REALITY TCP – для проводных сетей.
n=1
for id in "$XHTTP_ID" "$HY2_ID" "$INBOUND_ID" "$MTP_ID"; do
  cur=$(api GET "inbounds/get/$id" | jq -r '.subSortIndex // 0')
  if [[ $cur != "$n" ]]; then api POST "inbounds/$id/subSortIndex" "{\"subSortIndex\": $n}" >/dev/null; fi
  n=$((n + 1))
done

# Клиенты, заведённые до появления новых подключений, получают и их.
new_ids=$(jq -nc --argjson x "$XHTTP_ID" --argjson h "$HY2_ID" --argjson m "$MTP_ID" '[$x, $h, $m]')
for e in $(api GET clients/list | jq -r --argjson n "$new_ids" '(if type == "array" then . else .clients end)[]
    | select(.inboundIds as $have | any($n[]; . as $i | ($have | index($i)) == null)) | .email'); do
  missing=$(api GET clients/list | jq -c --arg e "$e" --argjson n "$new_ids" '(if type == "array" then . else .clients end)[]
    | select(.email == $e) | .inboundIds as $have | [$n[] | . as $i | select(($have | index($i)) == null)]')
  api POST "clients/$e/attach" "$(jq -nc --argjson ids "$missing" '{inboundIds: $ids}')" >/dev/null
  say "Пользователь $e подключён к новым протоколам"
done

# ---------- Forgejo (модуль git) ----------

# Только при GIT_DOMAIN. Бинарник – по сумме из versions.env, данные – $FORGEJO_HOME от
# forgejo, app.ini – root:forgejo 640: служба его читает, но не меняет. Секреты создаются
# один раз (/etc/forgejo/secrets.env), app.ini собирается заново и сравнивается: служба
# перезапускается, только если сменились версия, настройки или юнит.
if [[ -n $GIT_DOMAIN ]]; then
  fg_dest="$OPT_FORGEJO/$FORGEJO_VERSION"
  if [[ ! -x $fg_dest/forgejo ]]; then
    fetch_pinned "forgejo-${FORGEJO_VERSION#v}-linux-$ARCH.xz" \
      "$FORGEJO_URL_BASE/$FORGEJO_VERSION/forgejo-${FORGEJO_VERSION#v}-linux-$ARCH.xz" "$FORGEJO_SHA256" "$tmp/forgejo.xz"
    xz -dc "$tmp/forgejo.xz" >"$tmp/forgejo"
    install -d -m 755 "$OPT_FORGEJO" "$fg_dest"
    install -m 755 -o root -g root "$tmp/forgejo" "$fg_dest/forgejo"
  fi
  FG_CHANGED=0
  [[ $(readlink "$OPT_FORGEJO/current" 2>/dev/null || true) == "$fg_dest" ]] || FG_CHANGED=1
  ln -sfn "$fg_dest" "$OPT_FORGEJO/current"
  say "Forgejo $FORGEJO_VERSION: $fg_dest"

  id forgejo >/dev/null 2>&1 || useradd --system --home-dir "$FORGEJO_HOME" --no-create-home --shell /usr/sbin/nologin forgejo
  install -d -o forgejo -g forgejo -m 750 "$FORGEJO_HOME" "$FORGEJO_HOME/data" "$FORGEJO_HOME/repos" "$FORGEJO_HOME/log" "$FORGEJO_HOME/custom"
  install -d -o root -g forgejo -m 750 /etc/forgejo
  if [[ ! -s /etc/forgejo/secrets.env ]]; then
    fg_secret() { runuser -u forgejo -- "$OPT_FORGEJO/current/forgejo" generate secret "$1"; }
    (umask 077; {
      echo "FG_SECRET_KEY=$(fg_secret SECRET_KEY)"
      echo "FG_INTERNAL_TOKEN=$(fg_secret INTERNAL_TOKEN)"
      echo "FG_JWT_SECRET=$(fg_secret JWT_SECRET)"
      echo "FG_LFS_JWT_SECRET=$(fg_secret LFS_JWT_SECRET)"
    } >/etc/forgejo/secrets.env)
  fi
  read_env /etc/forgejo/secrets.env FG_SECRET_KEY FG_INTERNAL_TOKEN FG_JWT_SECRET FG_LFS_JWT_SECRET
  [[ -n ${FG_SECRET_KEY-} && -n ${FG_INTERNAL_TOKEN-} && -n ${FG_JWT_SECRET-} && -n ${FG_LFS_JWT_SECRET-} ]] ||
    die "/etc/forgejo/secrets.env неполный"

  # Нейтральное имя, без версии в подвале; проверка обновлений, федерация, почта, аватары
  # из сети и миграции из локальной сети выключены – служба сама наружу не ходит.
  cat >"$tmp/app.ini" <<INI
; vpnkit: собирается install.sh – правки руками перезапишутся.
APP_NAME = Git
RUN_USER = forgejo
RUN_MODE = prod
WORK_PATH = $FORGEJO_HOME

[server]
PROTOCOL = http
HTTP_ADDR = 127.0.0.1
HTTP_PORT = $GIT_PORT
DOMAIN = $GIT_DOMAIN
ROOT_URL = https://$GIT_DOMAIN/
APP_DATA_PATH = $FORGEJO_HOME/data
DISABLE_SSH = false
START_SSH_SERVER = true
SSH_DOMAIN = $GIT_DOMAIN
SSH_PORT = $GIT_SSH_PORT
SSH_LISTEN_PORT = $GIT_SSH_PORT
LFS_START_SERVER = true
LFS_JWT_SECRET = $FG_LFS_JWT_SECRET
OFFLINE_MODE = true

[database]
DB_TYPE = sqlite3
PATH = $FORGEJO_HOME/data/forgejo.db

[repository]
ROOT = $FORGEJO_HOME/repos
DEFAULT_PRIVATE = private

[security]
INSTALL_LOCK = true
SECRET_KEY = $FG_SECRET_KEY
INTERNAL_TOKEN = $FG_INTERNAL_TOKEN
REVERSE_PROXY_TRUSTED_PROXIES = 127.0.0.1/32

[oauth2]
JWT_SECRET = $FG_JWT_SECRET

[service]
DISABLE_REGISTRATION = true
REQUIRE_SIGNIN_VIEW = true
DEFAULT_KEEP_EMAIL_PRIVATE = true

[session]
COOKIE_SECURE = true

[mailer]
ENABLED = false

[picture]
DISABLE_GRAVATAR = true
ENABLE_FEDERATED_AVATAR = false

[federation]
ENABLED = false

[migrations]
ALLOW_LOCALNETWORKS = false

[cron.update_checker]
ENABLED = false

[other]
SHOW_FOOTER_VERSION = false
SHOW_FOOTER_TEMPLATE_LOAD_TIME = false

[log]
MODE = console
LEVEL = Warn
INI
  if ! cmp -s "$tmp/app.ini" "$FORGEJO_CONF"; then
    install -o root -g forgejo -m 640 "$tmp/app.ini" "$FORGEJO_CONF"; FG_CHANGED=1
  fi

  cat >"$tmp/forgejo.service" <<UNIT
[Unit]
Description=Forgejo (vpnkit)
After=network-online.target
Wants=network-online.target

[Service]
User=forgejo
Group=forgejo
WorkingDirectory=$FORGEJO_HOME
Environment=USER=forgejo HOME=$FORGEJO_HOME
ExecStart=$OPT_FORGEJO/current/forgejo web --config $FORGEJO_CONF --work-path $FORGEJO_HOME
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=$FORGEJO_HOME
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
UNIT
  if ! cmp -s "$tmp/forgejo.service" /etc/systemd/system/forgejo.service; then
    install -m 644 "$tmp/forgejo.service" /etc/systemd/system/forgejo.service; FG_CHANGED=1
  fi
  forgejo_running() {
    if has_systemd; then systemctl is-active -q forgejo; else pgrep -u forgejo -f "^$OPT_FORGEJO/current/forgejo web" >/dev/null; fi
  }
  if [[ $FG_CHANGED == 1 ]] || ! forgejo_running; then
    say "Запускаю Forgejo от пользователя forgejo на 127.0.0.1:$GIT_PORT, SSH – порт $GIT_SSH_PORT"
    if has_systemd; then
      systemctl daemon-reload
      systemctl enable -q forgejo
      systemctl restart forgejo
    else
      pkill -u forgejo -f "^$OPT_FORGEJO/" 2>/dev/null || true
      sleep 1
      (cd "$FORGEJO_HOME" && setpriv --reuid=forgejo --regid=forgejo --init-groups --inh-caps=-all \
        env USER=forgejo HOME="$FORGEJO_HOME" setsid "$OPT_FORGEJO/current/forgejo" web \
        --config "$FORGEJO_CONF" --work-path "$FORGEJO_HOME" >>"$FORGEJO_HOME/log/stdout.log" 2>&1 </dev/null &)
    fi
    wait_port "$GIT_PORT" 60 || die "Forgejo не поднялся на 127.0.0.1:$GIT_PORT (journalctl -u forgejo или $FORGEJO_HOME/log)"
  else
    say "Forgejo уже работает, версия и настройки прежние – без перезапуска"
  fi
fi

# ---------- TLS, сайт-приманка, nginx ----------

# Сайт-приманка: релизы в $SITE_DIR/releases, $WWW – ссылка на текущий. Свой сайт (игра)
# выкладывается vpnctl site deploy / tools/site-push.sh; повторная установка его не трогает.
install -d -m 755 "$ACME_ROOT" "$SITE_DIR" "$SITE_DIR/releases" "$SITE_DIR/releases/default"
install -m 644 "$SRC"/share/www/* "$SITE_DIR/releases/default/"
if [[ -d $WWW && ! -L $WWW ]]; then rm -rf -- "$WWW"; fi   # старая раскладка: каталог с заглушкой
if [[ ! -L $WWW ]]; then ln -sfn "$SITE_DIR/releases/default" "$WWW.new" && mv -T "$WWW.new" "$WWW"; fi
# Магазин: разделы выкладывает vpnctl store deploy; страница собирается из них. Прежняя
# раскладка (один релиз на весь магазин) переезжает в legacy/ – не удаляется и не отдаётся.
if [[ -n $STORE_DOMAIN ]]; then
  install -d -m 755 "$STORE_DIR" "$STORE_SITE" "$STORE_PRODUCTS"
  if [[ -e $STORE_DIR/releases || -L $STORE_DIR/current ]]; then
    install -d -m 755 "$STORE_DIR/legacy"
    for old in releases current; do
      if [[ -e $STORE_DIR/$old || -L $STORE_DIR/$old ]]; then mv -T "$STORE_DIR/$old" "$STORE_DIR/legacy/$old"; fi
    done
    warn "Магазин теперь с разделами: прежние сборки – в $STORE_DIR/legacy, выложите их заново: vpnctl store deploy ИМЯ КАТАЛОГ"
  fi
fi
# Галерея приложений: страница собирается из уже выложенных приложений (vpnctl app deploy);
# после магазина – в карточках ссылки на его разделы.
if [[ -n $APP_DOMAIN ]]; then
  install -d -m 755 "$APPS_ROOT" "$APPS_DATA" "$APPS_GALLERY"
  gallery_page
fi
if [[ -n $STORE_DOMAIN ]]; then store_page; fi
if [[ -n $MASK_DOMAIN ]]; then updates_page; fi

# Заголовки сайта: изоляция origin (нужна многопоточному Godot – SharedArrayBuffer) и
# запрет угадывания типов. Отдельным файлом: add_header во вложенных location не наследуется.
cat >/etc/nginx/vpnkit-site-headers.conf <<'HDR'
add_header Cross-Origin-Opener-Policy "same-origin" always;
add_header Cross-Origin-Embedder-Policy "require-corp" always;
add_header Cross-Origin-Resource-Policy "same-origin" always;
add_header X-Content-Type-Options "nosniff" always;
HDR

# Стандартный сайт Debian занимает 80 как default_server – отключаем, при удалении вернём.
if [[ -L $NGINX_DEFAULT ]]; then rm -f "$NGINX_DEFAULT"; NGINX_DEFAULT_OFF=yes; fi
write_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"

listen80_6="" listen443_6=""
if [[ -e /proc/net/if_inet6 ]]; then
  listen80_6="    listen [::]:80 default_server;"
  listen443_6="    listen [::]:443;"
fi
# Сертификат доменов сайта и магазина – общий: пока Let's Encrypt не выдал настоящий –
# самоподписанный, чтобы конфиг nginx был валиден. Самоподписанный перевыпускается, если
# появился новый домен; настоящий перевыпустит vpnctl cert renew (--force-cert-domains).
site_server="" store_server="" git_server="" app_server="" mask_server=""
CERT_DOMAINS=$(cert_domains | paste -sd " " -)
if [[ -n $CERT_DOMAINS ]]; then
  sans=$(openssl x509 -in "$SITE_TLS/fullchain.pem" -noout -ext subjectAltName 2>/dev/null || true)
  covers=yes; for d in $CERT_DOMAINS; do grep -q "DNS:$d\b" <<<"$sans" || covers=no; done
  if [[ ! -s $SITE_TLS/fullchain.pem || ( $ACME != yes && $covers == no ) ]]; then
    install -d -m 700 "$SITE_TLS"
    san=""; for d in $CERT_DOMAINS; do san+="${san:+,}DNS:$d"; done
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
      -subj "/CN=${CERT_DOMAINS%% *}" -addext "subjectAltName=$san" \
      -keyout "$SITE_TLS/privkey.pem" -out "$SITE_TLS/fullchain.pem" 2>/dev/null
    chmod 600 "$SITE_TLS/privkey.pem"
  fi
fi
if [[ -n $SITE_DOMAINS ]]; then
  # Сайт на доменах – тот же, но со своим сертификатом и без подписки (она – только по IP).
  site_server="
server {
    listen 127.0.0.1:$SITE_PORT ssl proxy_protocol;
    http2 on;
    server_name $SITE_DOMAINS;
    server_tokens off;
    ssl_certificate $SITE_TLS/fullchain.pem;
    ssl_certificate_key $SITE_TLS/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;
    root $WWW;
    gzip on;
    gzip_min_length 1024;
    gzip_types application/wasm application/javascript text/css application/json image/svg+xml application/octet-stream;
    location / {
        include /etc/nginx/vpnkit-site-headers.conf;
        try_files \$uri \$uri/ =404;
    }
    location ~* \\.(html|js|json|webmanifest)\$ {
        include /etc/nginx/vpnkit-site-headers.conf;
        add_header Cache-Control \"no-cache\" always;
        try_files \$uri =404;
    }
}"
fi
if [[ -n $APP_DOMAIN ]]; then
  # Галерея – на APP_DOMAIN; приложения – каждое на своём поддомене ИМЯ.зона одним server по
  # регулярке: точные имена (www, store, git, app) nginx выбирает раньше регулярки. Заголовки
  # и кэш – как у сайта (Godot), service worker и манифест PWA – без кэша.
  zone_re=$(sed 's/\./\\./g' <<<"${APP_DOMAIN#*.}")
  app_common="
    listen 127.0.0.1:$SITE_PORT ssl proxy_protocol;
    http2 on;
    server_tokens off;
    absolute_redirect off;
    ssl_certificate $SITE_TLS/fullchain.pem;
    ssl_certificate_key $SITE_TLS/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;
    gzip on;
    gzip_min_length 1024;
    gzip_types application/wasm application/javascript text/css application/json application/manifest+json image/svg+xml application/octet-stream;
    location / {
        include /etc/nginx/vpnkit-site-headers.conf;
        try_files \$uri \$uri/ =404;
    }
    location ~* \\.(html|js|json|webmanifest)\$ {
        include /etc/nginx/vpnkit-site-headers.conf;
        add_header Cache-Control \"no-cache\" always;
        try_files \$uri =404;
    }"
  app_server="
server {
    server_name $APP_DOMAIN;
    root $APPS_GALLERY;
$app_common
}
server {
    server_name \"~^(?<vpnkit_app>[a-z0-9][a-z0-9-]{0,30})\\.$zone_re\$\";
    root $APPS_ROOT/\$vpnkit_app;
$app_common
}"
fi
if [[ -n $GIT_DOMAIN ]]; then
  # Forgejo: TLS снимает nginx, дальше – HTTP на loopback. Большие push – без буферизации.
  git_server="
server {
    listen 127.0.0.1:$SITE_PORT ssl proxy_protocol;
    http2 on;
    server_name $GIT_DOMAIN;
    server_tokens off;
    ssl_certificate $SITE_TLS/fullchain.pem;
    ssl_certificate_key $SITE_TLS/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;
    client_max_body_size 1g;
    location / {
        proxy_pass http://127.0.0.1:$GIT_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$proxy_protocol_addr;
        proxy_set_header X-Forwarded-For \$proxy_protocol_addr;
        proxy_set_header X-Forwarded-Proto https;
        proxy_request_buffering off;
        proxy_buffering off;
        proxy_read_timeout 1h;
    }
}"
fi
if [[ -n $STORE_DOMAIN ]]; then
  # Магазин: страница и сборки. APK и EXE – со своим типом и как вложение; кэш – только у них
  # (имя файла меняется с версией), страница – всегда свежая.
  store_server="
server {
    listen 127.0.0.1:$SITE_PORT ssl proxy_protocol;
    http2 on;
    server_name $STORE_DOMAIN;
    server_tokens off;
    ssl_certificate $SITE_TLS/fullchain.pem;
    ssl_certificate_key $SITE_TLS/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;
    root $STORE_SITE;
    location / {
        add_header X-Content-Type-Options \"nosniff\" always;
        add_header Cache-Control \"no-cache\" always;
        try_files \$uri \$uri/ =404;
    }
    location ~* \\.apk\$ {
        types { }
        default_type application/vnd.android.package-archive;
        add_header X-Content-Type-Options \"nosniff\" always;
        add_header Content-Disposition \"attachment\" always;
        try_files \$uri =404;
    }
    location ~* \\.exe\$ {
        types { }
        default_type application/vnd.microsoft.portable-executable;
        add_header X-Content-Type-Options \"nosniff\" always;
        add_header Content-Disposition \"attachment\" always;
        try_files \$uri =404;
    }
}"
fi
if [[ -n $MASK_DOMAIN ]]; then
  # Поддомен маскировки REALITY: сюда приходят не через stream (SNI поддомена stream отдаёт
  # Xray), а от самого Xray – те, кто не клиент REALITY (сканеры, проверки DPI). Ответ –
  # настоящий сайт с настоящим сертификатом: «сервер обновлений» игры.
  mask_server="
server {
    listen 127.0.0.1:$SITE_PORT ssl proxy_protocol;
    http2 on;
    server_name $MASK_DOMAIN;
    server_tokens off;
    ssl_certificate $SITE_TLS/fullchain.pem;
    ssl_certificate_key $SITE_TLS/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;
    root $UPDATES_ROOT;
    location / {
        add_header X-Content-Type-Options \"nosniff\" always;
        add_header Cache-Control \"no-cache\" always;
        try_files \$uri \$uri/ =404;
    }
}"
fi

cat >"$NGINX_SITE" <<NGX
# vpnkit: сайт-приманка и подписка. Сюда приходят порт 80 напрямую и порт 443
# через stream, если SNI не от REALITY (запрос по IP, сканеры, браузер).

server {
    listen 80 default_server;
$listen80_6
    server_name _;
    server_tokens off;
    location ^~ /.well-known/acme-challenge/ {
        root $ACME_ROOT;
        default_type text/plain;
        try_files \$uri =404;
    }
    # Сайт – только по HTTPS: многопоточному Godot нужен защищённый контекст.
    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen 127.0.0.1:$SITE_PORT ssl proxy_protocol;
    http2 on;
    server_name _;
    server_tokens off;
    ssl_certificate $VPNKIT_TLS/fullchain.pem;
    ssl_certificate_key $VPNKIT_TLS/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;
    root $WWW;
    gzip on;
    gzip_min_length 1024;
    gzip_types application/wasm application/javascript text/css application/json image/svg+xml application/octet-stream;
    location /$SUB_PATH/ {
        proxy_pass http://127.0.0.1:$SUB_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_protocol_addr;
        proxy_set_header X-Forwarded-Proto https;
    }
    location / {
        include /etc/nginx/vpnkit-site-headers.conf;
        try_files \$uri \$uri/ =404;
    }
    # Страница, скрипты и service worker – без кэша: обновление игры доходит сразу.
    location ~* \.(html|js|json|webmanifest)\$ {
        include /etc/nginx/vpnkit-site-headers.conf;
        add_header Cache-Control "no-cache" always;
        try_files \$uri =404;
    }
}
$site_server
$store_server
$git_server
$app_server
$mask_server
NGX

cat >"$NGINX_STREAM" <<NGX
# vpnkit: 443 разбирается по SNI без снятия TLS (ssl_preread). SNI REALITY – в Xray
# на 127.0.0.1:$XRAY_PORT, всё остальное – на сайт-приманку с подпиской.
# proxy_protocol передаёт настоящий адрес клиента (лимит устройств, журналы).
stream {
  map \$ssl_preread_server_name \$vpnkit_backend {
    $REALITY_SNI vpnkit_reality;
    $XHTTP_SNI vpnkit_xhttp;
    $MTP_SNI vpnkit_mtproto;
    default vpnkit_site;
  }
  upstream vpnkit_reality { server 127.0.0.1:$XRAY_PORT; }
  upstream vpnkit_xhttp { server 127.0.0.1:$XHTTP_PORT; }
  upstream vpnkit_mtproto { server 127.0.0.1:$MTP_PORT; }
  upstream vpnkit_site { server 127.0.0.1:$SITE_PORT; }
  server {
    listen 443;
$listen443_6
    ssl_preread on;
    proxy_pass \$vpnkit_backend;
    proxy_protocol on;
    proxy_timeout 1h;
  }
}
NGX
grep -qxF "include $NGINX_STREAM;" /etc/nginx/nginx.conf || printf '\ninclude %s;\n' "$NGINX_STREAM" >>/etc/nginx/nginx.conf
nginx -t -q || die "nginx -t не прошёл – проверьте /etc/nginx/nginx.conf"
# reload, а не restart: через nginx на 443 идут REALITY, XHTTP и MTProto – restart рвал бы
# все соединения; при reload старые воркеры дослуживают свои соединения.
if has_systemd; then
  systemctl enable -q nginx
  if systemctl is-active -q nginx; then systemctl reload nginx; else systemctl start nginx; fi
else
  if pgrep -x nginx >/dev/null; then nginx -s reload; else nginx; fi
fi
wait_port 443 10 || die "nginx не слушает 443"

if [[ $FIREWALL == yes ]]; then /usr/local/sbin/vpnctl firewall apply; fi

if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow 443/tcp >/dev/null && ufw allow 443/udp >/dev/null && ufw allow 80/tcp >/dev/null &&
    say "ufw: открыты 80/tcp и 443/tcp+udp"
fi

# Xray панель запускает после себя – дожидаемся, чтобы установщик не рапортовал раньше времени.
wait_port "$XRAY_PORT" 30 || die "Xray не поднялся на 127.0.0.1:$XRAY_PORT (лог: $XUI_LOG)"
wait_port "$XHTTP_PORT" 30 || die "Xray не поднял XHTTP на 127.0.0.1:$XHTTP_PORT (лог: $XUI_LOG)"
for _ in $(seq 30); do ss -Hlun "sport = :443" | grep -q . && break; sleep 1; done
ss -Hlun "sport = :443" | grep -q . || die "Hysteria2 не слушает UDP 443 (лог: $XUI_LOG)"

# ---------- сертификат и его продление ----------

# Таймер только продлевает сертификат (lego обращается к Let's Encrypt) или
# перевыпускает самоподписанный. Кода он не скачивает и ничего не обновляет.
cat >/etc/systemd/system/vpnkit-cert.service <<UNIT
[Unit]
Description=vpnkit: продление сертификата на IP
After=network-online.target nginx.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vpnctl cert renew
UNIT
cat >/etc/systemd/system/vpnkit-cert.timer <<UNIT
[Unit]
Description=vpnkit: проверка сертификата каждые 6 часов

[Timer]
OnCalendar=*-*-* 00/6:00:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
UNIT
if has_systemd; then
  systemctl daemon-reload
  systemctl enable -q --now vpnkit-cert.timer
fi
if [[ $ACME == yes ]]; then
  say "Запрашиваю сертификат Let's Encrypt на $PUBLIC_IP (профиль shortlived, ~6 дней)"
  /usr/local/sbin/vpnctl cert renew --now || warn "Let's Encrypt не выдал сертификат – пока самоподписанный. Повторить: vpnctl cert renew --now"
fi

# ---------- итог ----------

echo
echo "${G}${B}Готово.${N} 3X-UI $XUI_VERSION, VLESS+REALITY на $PUBLIC_IP:443."
echo
echo "Пользователи:   ${B}vpnctl user add имя${N}   (подписка одной ссылкой; vpnctl help – все команды)"
echo "Сертификат:     $( [[ $ACME == yes ]] && echo "Let's Encrypt на IP, продлевается таймером vpnkit-cert" || echo "самоподписанный (--no-acme или частный IP)")"
echo "Проверка:       ${B}vpnctl check${N}"
if [[ -n $GIT_DOMAIN ]]; then
  echo "Forgejo:        https://$GIT_DOMAIN/, SSH – порт $GIT_SSH_PORT; администратор: ${B}vpnctl git admin имя${N}"
fi
echo "Панель (только через SSH-туннель, на своём компьютере):"
echo "  ssh -N -L 2053:127.0.0.1:$PANEL_PORT root@$PUBLIC_IP"
echo "  затем http://127.0.0.1:2053/$PANEL_PATH/  – логин и пароль в $VPNKIT_ENV"
