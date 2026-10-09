#!/usr/bin/env bash
# site-push.sh – выкладывает статический сайт (например, веб-сборку игры) на сервер vpnkit:
# rsync каталога по SSH во временный каталог сервера, затем vpnctl site deploy – новый релиз
# включается атомарно, прежние остаются для отката (vpnctl site rollback).
#
#   tools/site-push.sh [--store | --app ИМЯ] КАТАЛОГ [root@СЕРВЕР]
#
# --store – в магазин (STORE_DOMAIN): каталог с .apk и/или .exe, страницу скачивания сервер сделает
# сам (имя, размер, SHA256), если в каталоге нет своего index.html.
# Скрытые файлы и каталоги (.claude, .git, .env…) не выкладываются никогда.
# --app ИМЯ – приложение галереи (APP_DOMAIN): https://APP_DOMAIN/ИМЯ/, нужен index.html.
# Сервер по умолчанию – из VPNKIT_HOST; параметры ssh – из VPNKIT_SSH, например:
#   VPNKIT_HOST=root@203.0.113.10 VPNKIT_SSH="-i ~/.ssh/key -o IdentitiesOnly=yes" tools/site-push.sh ./web
set -Eeuo pipefail

STORE="" APP=""
if [[ ${1-} == --store ]]; then STORE=--store; shift
elif [[ ${1-} == --app ]]; then
  APP=${2-}; shift 2 || true
  [[ $APP =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] || { echo "--app ИМЯ: строчная латиница, цифры, -" >&2; exit 1; }
fi
SRC=${1:?каталог сайта (с index.html) или магазина (с .apk/.exe)}
HOST=${2:-${VPNKIT_HOST:?укажите сервер: root@IP вторым аргументом или в VPNKIT_HOST}}
read -ra SSH_OPTS <<<"${VPNKIT_SSH:-}"
INCOMING=/var/www/vpnkit-site/incoming

if [[ -n $STORE ]]; then
  compgen -G "$SRC/*.apk" >/dev/null || compgen -G "$SRC/*.exe" >/dev/null || [[ -f $SRC/index.html ]] ||
    { echo "В $SRC нет .apk и .exe" >&2; exit 1; }
else
  [[ -f $SRC/index.html ]] || { echo "В $SRC нет index.html" >&2; exit 1; }
fi
echo "==> $(du -sh "$SRC" | cut -f1) из $SRC → $HOST"
rsync -a --delete --exclude='.*' --chmod=D755,F644 -e "ssh ${SSH_OPTS[*]}" "$SRC/" "$HOST:$INCOMING/"
if [[ -n $APP ]]; then
  ssh "${SSH_OPTS[@]}" "$HOST" "vpnctl app deploy $APP $INCOMING && vpnctl app"
else
  ssh "${SSH_OPTS[@]}" "$HOST" "vpnctl site $STORE deploy $INCOMING && vpnctl site $STORE"
fi
