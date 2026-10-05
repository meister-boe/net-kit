#!/usr/bin/env bash
# fetch-xui.sh – скачивает архив 3X-UI для тестов в tests/.cache один раз и сверяет
# SHA256 с versions.env. Печатает имя файла. Контейнеры получают его через
# монтирование и не зависят от доступности GitHub.
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CACHE=$ROOT/tests/.cache
ARCH=amd64
[[ $(uname -m) == aarch64 ]] && ARCH=arm64

ver=$(sed -n 's/^XUI_VERSION=//p' "$ROOT/versions.env")
base=$(sed -n 's/^XUI_URL_BASE=//p' "$ROOT/versions.env")
sum=$(sed -n "s/^XUI_SHA256_$ARCH=//p" "$ROOT/versions.env")
name="x-ui-$ver-linux-$ARCH.tar.gz"
file=$CACHE/$name

mkdir -p "$CACHE"
if [[ ! -f $file || $(sha256sum "$file" | cut -d' ' -f1) != "$sum" ]]; then
  curl -fsSL --proto '=https' --retry 3 -m 300 -o "$file.part" "$base/$ver/x-ui-linux-$ARCH.tar.gz"
  [[ $(sha256sum "$file.part" | cut -d' ' -f1) == "$sum" ]] || { echo "SHA256 не совпал с versions.env" >&2; rm -f "$file.part"; exit 1; }
  mv "$file.part" "$file"
fi
echo "$name"
