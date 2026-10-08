#!/usr/bin/env bash
# fetch-deps.sh – скачивает закреплённые архивы (3X-UI, lego, Forgejo) в tests/.cache один раз
# и сверяет SHA256 с versions.env. Имена – как в кэше установщика, поэтому каталог
# годится для install.sh --offline-dir: контейнеры не зависят от доступности GitHub.
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CACHE=$ROOT/tests/.cache
ARCH=amd64
[[ $(uname -m) == aarch64 ]] && ARCH=arm64
v() { sed -n "s/^$1=//p" "$ROOT/versions.env"; }

get() { # имя url sha
  local file=$CACHE/$1
  if [[ ! -f $file || $(sha256sum "$file" | cut -d' ' -f1) != "$3" ]]; then
    curl -fsSL --proto '=https' --retry 3 -m 300 -o "$file.part" "$2"
    [[ $(sha256sum "$file.part" | cut -d' ' -f1) == "$3" ]] || { echo "SHA256 $1 не совпал с versions.env" >&2; rm -f "$file.part"; exit 1; }
    mv "$file.part" "$file"
  fi
}

mkdir -p "$CACHE"
xv=$(v XUI_VERSION); lv=$(v LEGO_VERSION)
get "x-ui-$xv-linux-$ARCH.tar.gz" "$(v XUI_URL_BASE)/$xv/x-ui-linux-$ARCH.tar.gz" "$(v "XUI_SHA256_$ARCH")"
get "lego_${lv}_linux_$ARCH.tar.gz" "$(v LEGO_URL_BASE)/$lv/lego_${lv}_linux_$ARCH.tar.gz" "$(v "LEGO_SHA256_$ARCH")"
fv=$(v FORGEJO_VERSION)
get "forgejo-${fv#v}-linux-$ARCH.xz" "$(v FORGEJO_URL_BASE)/$fv/forgejo-${fv#v}-linux-$ARCH.xz" "$(v "FORGEJO_SHA256_$ARCH")"
