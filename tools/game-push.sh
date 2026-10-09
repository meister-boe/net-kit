#!/usr/bin/env bash
# game-push.sh – выкладывает сборки игры одной командой: КАТАЛОГ/web – на сайт и в
# приложение галереи ИМЯ (если галерея есть), КАТАЛОГ/android/*.apk и КАТАЛОГ/windows/*.exe –
# в раздел магазина ИМЯ (через site-push.sh). ИМЯ – GAME_NAME или имя каталога игры
# (для .../brick-racing/build – brick-racing). Часть, которая не изменилась
# (SHA256 файлов совпадают с текущим релизом на сервере), пропускается – одинаковые
# релизы не вытесняют прежние, к которым можно откатиться. Выкладывается чистая копия:
# без служебных *.import Godot, скрытых файлов и отладочных сборок (debug в имени); если на
# платформу лежит несколько сборок (старое имя рядом с новым), берётся самая новая по времени.
#
#   tools/game-push.sh КАТАЛОГ-ИГРЫ [root@СЕРВЕР]
#
# Сервер и параметры ssh – как у site-push.sh: VPNKIT_HOST, VPNKIT_SSH.
set -Eeuo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
GAME=${1:?каталог игры с web/ и/или android/}
HOST=${2:-${VPNKIT_HOST:?укажите сервер: root@IP вторым аргументом или в VPNKIT_HOST}}
read -ra SSH_OPTS <<<"${VPNKIT_SSH:-}"
GAME=${GAME%/}
NAME=${GAME_NAME:-$(basename "$GAME")}
[[ $NAME != build ]] || NAME=$(basename "$(dirname "$GAME")")
[[ $NAME =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] || { echo "Имя игры $NAME не годится – задайте GAME_NAME (строчная латиница, цифры, -)" >&2; exit 1; }

[[ -f $GAME/web/index.html ]] || compgen -G "$GAME/android/*.apk" >/dev/null || compgen -G "$GAME/windows/*.exe" >/dev/null ||
  { echo "В $GAME нет web/index.html, android/*.apk и windows/*.exe" >&2; exit 1; }
STAGE=$(mktemp -d); trap 'rm -rf -- "$STAGE"' EXIT
if [[ -f $GAME/web/index.html ]]; then rsync -a --exclude '*.import' --exclude '.*' "$GAME/web/" "$STAGE/web/"; fi
for pat in "$GAME/android/*.apk" "$GAME/windows/*.exe"; do
  newest=""
  for f in $pat; do
    [[ -f $f ]] || continue
    if [[ ${f##*/} == *[Dd]ebug* ]]; then echo "==> пропускаю отладочную сборку ${f##*/}"; continue; fi
    if [[ -z $newest || $f -nt $newest ]]; then
      [[ -z $newest ]] || echo "==> пропускаю более старую сборку ${newest##*/}"
      newest=$f
    else echo "==> пропускаю более старую сборку ${f##*/}"; fi
  done
  [[ -z $newest ]] || install -D -m 644 "$newest" "$STAGE/store/${newest##*/}"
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
  if ssh -n "${SSH_OPTS[@]}" "$HOST" "test -d /var/www/vpnkit-apps"; then
    if [[ $(local_list "$STAGE/web") == "$(remote_list "/var/www/vpnkit-apps/$NAME")" ]]; then
      echo "==> Галерея: приложение $NAME не изменилось – пропускаю"
    else
      "$HERE/site-push.sh" --app "$NAME" "$STAGE/web" "$HOST"; pushed=1
    fi
  fi
fi
if [[ -d $STAGE/store ]]; then
  # В магазине сравниваются только сборки: страницу скачивания сервер пишет сам.
  if [[ $(local_list "$STAGE/store") == "$(remote_list "/var/www/vpnkit-store/site/$NAME" | grep -E '\.(apk|exe)$')" ]]; then
    echo "==> Магазин: сборки $NAME для Android и Windows не изменились – пропускаю"
  else
    "$HERE/site-push.sh" --store "$NAME" "$STAGE/store" "$HOST"; pushed=1
  fi
fi
if [[ $pushed == 0 ]]; then echo "Нечего выкладывать: на сервере те же сборки."; fi
