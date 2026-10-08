#!/usr/bin/env bash
# game-push.sh – выкладывает сборки игры одной командой: КАТАЛОГ/web – на сайт,
# КАТАЛОГ/android/*.apk – в магазин (через site-push.sh). Часть, которая не изменилась
# (SHA256 файлов совпадают с текущим релизом на сервере), пропускается – одинаковые
# релизы не вытесняют прежние, к которым можно откатиться. Выкладывается чистая копия:
# без служебных *.import Godot и без отладочных APK (debug в имени).
#
#   tools/game-push.sh КАТАЛОГ-ИГРЫ [root@СЕРВЕР]
#
# Сервер и параметры ssh – как у site-push.sh: VPNKIT_HOST, VPNKIT_SSH.
set -Eeuo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
GAME=${1:?каталог игры с web/ и/или android/}
HOST=${2:-${VPNKIT_HOST:?укажите сервер: root@IP вторым аргументом или в VPNKIT_HOST}}
read -ra SSH_OPTS <<<"${VPNKIT_SSH:-}"

[[ -f $GAME/web/index.html ]] || compgen -G "$GAME/android/*.apk" >/dev/null ||
  { echo "В $GAME нет web/index.html и android/*.apk" >&2; exit 1; }
STAGE=$(mktemp -d); trap 'rm -rf -- "$STAGE"' EXIT
if [[ -f $GAME/web/index.html ]]; then rsync -a --exclude '*.import' "$GAME/web/" "$STAGE/web/"; fi
for f in "$GAME"/android/*.apk; do
  [[ -f $f ]] || continue
  if [[ ${f##*/} == *[Dd]ebug* ]]; then echo "==> пропускаю отладочную сборку ${f##*/}"; continue; fi
  install -D -m 644 "$f" "$STAGE/android/${f##*/}"
done

# Список «sha256  путь» всех файлов каталога – локально и на сервере одной командой.
LIST='find . -type f -printf "%P\n" | LC_ALL=C sort | xargs -r -d "\n" sha256sum'
local_list() { (cd "$1" && bash -c "$LIST"); }
remote_list() { ssh -n "${SSH_OPTS[@]}" "$HOST" "cd $1 2>/dev/null && $LIST" || true; }

pushed=0
if [[ -d $STAGE/web ]]; then
  if [[ $(local_list "$STAGE/web") == "$(remote_list /var/www/vpnkit)" ]]; then
    echo "==> Сайт: $GAME/web не изменился – пропускаю"
  else
    "$HERE/site-push.sh" "$STAGE/web" "$HOST"; pushed=1
  fi
fi
if [[ -d $STAGE/android ]]; then
  # В магазине сравниваются только APK: страницу скачивания сервер пишет сам.
  if [[ $(local_list "$STAGE/android" | grep '\.apk$') == "$(remote_list /var/www/vpnkit-store/current | grep '\.apk$')" ]]; then
    echo "==> Магазин: APK в $GAME/android не изменились – пропускаю"
  else
    "$HERE/site-push.sh" --store "$STAGE/android" "$HOST"; pushed=1
  fi
fi
if [[ $pushed == 0 ]]; then echo "Нечего выкладывать: на сервере те же сборки."; fi
