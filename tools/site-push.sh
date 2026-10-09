#!/usr/bin/env bash
# site-push.sh – выкладывает статический сайт (например, веб-сборку игры) на сервер vpnkit:
# rsync каталога по SSH во временный каталог сервера, затем vpnctl site deploy – новый релиз
# включается атомарно, прежние остаются для отката (vpnctl site rollback).
#
#   tools/site-push.sh [--store ИМЯ | --app ИМЯ] КАТАЛОГ [root@СЕРВЕР]
#
# --store ИМЯ – раздел магазина (STORE_DOMAIN): каталог с .apk и/или .exe; страницу скачивания
# (имя, размер, SHA256) сервер пишет сам. ИМЯ – как у приложения галереи, если оно там есть.
# Скрытые файлы и каталоги (.claude, .git, .env…) не выкладываются никогда.
# --app ИМЯ – приложение галереи (APP_DOMAIN): https://APP_DOMAIN/ИМЯ/, нужен index.html.
# Сервер по умолчанию – из VPNKIT_HOST; параметры ssh – из VPNKIT_SSH, например:
#   VPNKIT_HOST=root@203.0.113.10 VPNKIT_SSH="-i ~/.ssh/key -o IdentitiesOnly=yes" tools/site-push.sh ./web
set -Eeuo pipefail

KIND=site NAME=""
if [[ ${1-} == --store || ${1-} == --app ]]; then
  KIND=${1#--}; NAME=${2-}; shift 2 || true
  [[ $NAME =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] || { echo "--$KIND ИМЯ: строчная латиница, цифры, -" >&2; exit 1; }
fi
SRC=${1:?каталог сайта или приложения (с index.html) или раздела магазина (с .apk/.exe)}
HOST=${2:-${VPNKIT_HOST:?укажите сервер: root@IP вторым аргументом или в VPNKIT_HOST}}
read -ra SSH_OPTS <<<"${VPNKIT_SSH:-}"
INCOMING=/var/www/vpnkit-site/incoming

if [[ $KIND == store ]]; then
  compgen -G "$SRC/*.apk" >/dev/null || compgen -G "$SRC/*.exe" >/dev/null || { echo "В $SRC нет .apk и .exe" >&2; exit 1; }
else
  [[ -f $SRC/index.html ]] || { echo "В $SRC нет index.html" >&2; exit 1; }
fi
echo "==> $(du -sh "$SRC" | cut -f1) из $SRC → $HOST"
rsync -a --delete --exclude='.*' --chmod=D755,F644 -e "ssh ${SSH_OPTS[*]}" "$SRC/" "$HOST:$INCOMING/"
if [[ $KIND == site ]]; then
  ssh "${SSH_OPTS[@]}" "$HOST" "vpnctl site deploy $INCOMING && vpnctl site"
else
  ssh "${SSH_OPTS[@]}" "$HOST" "vpnctl $KIND deploy $NAME $INCOMING && vpnctl $KIND"
fi
