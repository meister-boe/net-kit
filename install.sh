#!/usr/bin/env bash
# install.sh – ставит панель 3X-UI закреплённой версии и vpnctl в /opt, поднимает
# VLESS+REALITY на 127.0.0.1 и nginx на 443, который пропускает к нему трафик.
#
#   sudo ./install.sh [--ip ПУБЛИЧНЫЙ_IP] [--sni www.microsoft.com] [--tarball ФАЙЛ]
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
XUI_ENVS=(XUI_DB_FOLDER=$XUI_HOME XUI_BIN_FOLDER=$XUI_HOME/bin XUI_LOG_FOLDER=$XUI_LOG)

# ---------- параметры ----------

ARG_IP="" ARG_SNI="www.microsoft.com" ARG_TARBALL="" MODE=install PURGE=no YES=no
while [[ $# -gt 0 ]]; do
  case $1 in
    --ip) ARG_IP=${2-}; shift 2 ;;
    --sni) ARG_SNI=${2-}; shift 2 ;;
    --tarball) ARG_TARBALL=${2-}; shift 2 ;;
    --uninstall) MODE=uninstall; shift ;;
    --purge) PURGE=yes; shift ;;
    -y) YES=yes; shift ;;
    -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
    *) die "Неизвестный параметр: $1 (см. --help)" ;;
  esac
done
[[ $ARG_SNI =~ ^[A-Za-z0-9.-]{1,253}$ ]] || die "--sni: доменное имя, например www.microsoft.com"

[[ $EUID -eq 0 ]] || die "Запустите от root."
command -v apt-get >/dev/null || die "Нужен Debian или Ubuntu (apt-get)."
case $(uname -m) in
  x86_64) ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) die "Архитектура $(uname -m) не поддерживается (нужна amd64 или arm64)." ;;
esac

read_env "$SRC/versions.env" XUI_VERSION XUI_URL_BASE "XUI_SHA256_$ARCH"
sha_var="XUI_SHA256_$ARCH"; XUI_SHA256=${!sha_var-}
[[ $XUI_VERSION =~ ^v[0-9]+(\.[0-9]+)+$ && $XUI_SHA256 =~ ^[0-9a-f]{64}$ ]] || die "versions.env повреждён"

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

# ---------- удаление ----------

uninstall() {
  local what="службу x-ui, /opt/3x-ui, /opt/vpnkit, vpnctl и правило nginx на 443"
  [[ $PURGE == yes ]] && what+=", а также базу клиентов /var/lib/x-ui, /etc/vpnkit, логи и пользователя xui"
  if [[ $YES != yes ]]; then
    [[ -t 0 ]] || die "Без терминала удаление только с -y"
    local ans=""
    echo "Будут удалены: $what."
    [[ $PURGE == yes ]] && echo "${Y}Клиенты и ключи будут потеряны безвозвратно – сначала: vpnctl backup${N}"
    read -rp "Продолжить? [y/N] " ans
    [[ $ans =~ ^[yYдД]$ ]] || { echo "Отменено."; exit 0; }
  fi

  if has_systemd; then
    systemctl disable --now x-ui >/dev/null 2>&1 || true
  else
    pkill -u xui -f "^$OPT_XUI/" 2>/dev/null || true
    pkill -u xui -f "^$XUI_HOME/bin/" 2>/dev/null || true
    sleep 2
  fi
  rm -f /etc/systemd/system/x-ui.service
  has_systemd && systemctl daemon-reload

  # nginx: убираем только своё – include и файл stream; остальной конфиг не трогаем.
  if [[ -f /etc/nginx/nginx.conf ]] && grep -qxF "include $NGINX_STREAM;" /etc/nginx/nginx.conf; then
    local tmp; tmp=$(mktemp)
    grep -vxF "include $NGINX_STREAM;" /etc/nginx/nginx.conf >"$tmp"
    cat "$tmp" >/etc/nginx/nginx.conf; rm -f "$tmp"
  fi
  rm -f "$NGINX_STREAM"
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
  rm -rf -- "$OPT_KIT" "$OPT_XUI"

  if [[ $PURGE == yes ]]; then
    rm -rf -- "$XUI_HOME" "$XUI_LOG" /etc/vpnkit "$CACHE"
    id xui >/dev/null 2>&1 && userdel xui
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

say "Пакеты: nginx со stream, curl, jq, openssl, qrencode, age, sqlite3"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends ca-certificates curl jq openssl iproute2 \
  nginx libnginx-mod-stream qrencode age sqlite3 >/dev/null

id xui >/dev/null 2>&1 || useradd --system --home-dir "$XUI_HOME" --no-create-home --shell /usr/sbin/nologin xui
install -d -o xui -g xui -m 750 "$XUI_HOME" "$XUI_HOME/bin" "$XUI_LOG"
install -d -o root -g root -m 700 /etc/vpnkit

# ---------- 3X-UI в /opt ----------

dest="$OPT_XUI/$XUI_VERSION"
if [[ ! -x $dest/x-ui ]]; then
  tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT
  cache="$CACHE/x-ui-$XUI_VERSION-linux-$ARCH.tar.gz"
  if [[ -n $ARG_TARBALL ]]; then
    cp -- "$ARG_TARBALL" "$tmp/x-ui.tar.gz"
  elif [[ -f $cache ]] && [[ $(sha256sum "$cache" | cut -d' ' -f1) == "$XUI_SHA256" ]]; then
    say "Беру 3X-UI $XUI_VERSION из кэша $CACHE"
    cp -- "$cache" "$tmp/x-ui.tar.gz"
  else
    say "Скачиваю 3X-UI $XUI_VERSION ($ARCH)"
    curl -fsSL --proto '=https' --tlsv1.2 -m 300 -o "$tmp/x-ui.tar.gz" \
      "$XUI_URL_BASE/$XUI_VERSION/x-ui-linux-$ARCH.tar.gz"
  fi
  got=$(sha256sum "$tmp/x-ui.tar.gz" | cut -d' ' -f1)
  [[ $got == "$XUI_SHA256" ]] || die "SHA256 архива $got не совпал с versions.env – ничего не ставлю."
  # Проверенный архив сохраняем: повторная установка не зависит от сети и GitHub.
  install -d -m 700 "$CACHE"
  install -m 600 "$tmp/x-ui.tar.gz" "$cache"
  tar -xzf "$tmp/x-ui.tar.gz" -C "$tmp" --no-same-owner --no-same-permissions
  # -f, а не -x: на /tmp с noexec бит исполнения не проверить; права выставляются ниже.
  [[ -f $tmp/x-ui/x-ui && -f $tmp/x-ui/bin/xray-linux-$ARCH ]] || die "В архиве нет x-ui или xray"
  install -d -m 755 "$OPT_XUI"
  chmod -R u=rwX,go=rX "$tmp/x-ui"
  chmod 755 "$tmp/x-ui/x-ui" "$tmp/x-ui/bin/xray-linux-$ARCH"
  mv "$tmp/x-ui" "$dest"
  chown -R root:root "$dest"
fi
ln -sfn "$dest" "$OPT_XUI/current"
say "3X-UI $XUI_VERSION: $dest"

# Xray – ссылкой на бинарник в /opt (xui его не изменит), геобазы – копией: панель
# умеет их обновлять и пишет рядом config.json.
ln -sfn "$OPT_XUI/current/bin/xray-linux-$ARCH" "$XUI_HOME/bin/xray-linux-$ARCH"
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
REALITY_SNI=${REALITY_SNI:-$ARG_SNI}
if [[ -n $ARG_IP ]]; then
  PUBLIC_IP=$ARG_IP
elif [[ -z ${PUBLIC_IP-} ]]; then
  # Адрес берём из таблицы маршрутов, без обращения к внешним сервисам.
  PUBLIC_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')
  warn "Публичный IP определён по маршруту: ${PUBLIC_IP:-нет}. За NAT укажите его явно: --ip"
fi
[[ $PUBLIC_IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Нужен IPv4-адрес сервера: --ip 203.0.113.10"

# Пароль на время вызова виден в ps – других способов передать его x-ui нет;
# вызов однократный и идёт от root до запуска служб.
xui_cli setting -port "$PANEL_PORT" -username "$PANEL_USER" -password "$PANEL_PASS" \
  -webBasePath "/$PANEL_PATH/" -listenIP 127.0.0.1 >/dev/null
API_TOKEN=$(xui_cli setting -getApiToken -tokenName vpnkit | sed -n 's/^apiToken: //p')
[[ -n $API_TOKEN ]] || die "x-ui не выдал токен API"
write_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"

# ---------- служба x-ui ----------

cat >/etc/systemd/system/x-ui.service <<UNIT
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
    (cd "$XUI_HOME" && runuser -u xui -- env "${XUI_ENVS[@]}" setsid "$OPT_XUI/current/x-ui" \
      >>"$XUI_LOG/stdout.log" 2>&1 </dev/null &)
  fi
  wait_port "$PANEL_PORT" 30 || die "Панель не поднялась на 127.0.0.1:$PANEL_PORT (лог: $XUI_LOG)"
}
say "Запускаю панель от пользователя xui на 127.0.0.1:$PANEL_PORT"
start_xui

# Встроенная подписка 3X-UI по умолчанию слушает все интерфейсы (порт 2096) –
# закрываем её на loopback, наружу она пойдёт только через nginx.
all=$(api POST setting/all)
if [[ $(jq -r '.subListen // ""' <<<"$all") != 127.0.0.1 ]]; then
  api POST setting/update "$(jq -c '.subListen = "127.0.0.1"' <<<"$all")" >/dev/null
  say "Подписка 3X-UI переведена на 127.0.0.1"
  start_xui
fi

# ---------- подключение VLESS + REALITY ----------

if [[ -n ${INBOUND_ID-} ]] && api GET "inbounds/get/$INBOUND_ID" >/dev/null 2>&1; then
  say "Подключение #$INBOUND_ID уже есть"
else
  keys=$(api GET server/getNewX25519Cert)
  short_id=$(openssl rand -hex 8)
  body=$(jq -nc --arg ip "$PUBLIC_IP" --arg sni "$REALITY_SNI" --argjson port "$XRAY_PORT" \
    --arg priv "$(jq -r '.privateKey' <<<"$keys")" --arg pub "$(jq -r '.publicKey' <<<"$keys")" --arg sid "$short_id" '{
    enable: true, remark: "vless-reality", listen: "127.0.0.1", port: $port, protocol: "vless",
    expiryTime: 0, total: 0,
    settings: {clients: [], decryption: "none", fallbacks: []},
    streamSettings: {
      network: "tcp",
      tcpSettings: {acceptProxyProtocol: true, header: {type: "none"}},
      security: "reality",
      externalProxy: [{forceTls: "same", dest: $ip, port: 443, remark: ""}],
      realitySettings: {show: false, xver: 0, target: ($sni + ":443"), serverNames: [$sni],
        privateKey: $priv, shortIds: [$sid],
        settings: {publicKey: $pub, fingerprint: "chrome", spiderX: ""}}
    },
    sniffing: {enabled: true, destOverride: ["http", "tls", "quic"]}
  }')
  INBOUND_ID=$(api POST inbounds/add "$body" | jq -r '.id')
  [[ $INBOUND_ID =~ ^[0-9]+$ ]] || die "Панель не вернула id подключения"
  write_env "$VPNKIT_ENV" "${VPNKIT_KEYS[@]}"
  say "Создано подключение VLESS+REALITY #$INBOUND_ID (маскировка: $REALITY_SNI)"
fi

# ---------- nginx на 443 ----------

listen6=""
[[ -e /proc/net/if_inet6 ]] && listen6="    listen [::]:443;"
cat >"$NGINX_STREAM" <<NGX
# vpnkit: 443 → REALITY на 127.0.0.1:$XRAY_PORT. TLS здесь не снимается (ssl_preread
# только читает SNI); proxy_protocol передаёт Xray настоящий адрес клиента, иначе
# лимит устройств видел бы у всех 127.0.0.1.
stream {
  map \$ssl_preread_server_name \$vpnkit_backend {
    default vpnkit_reality;
  }
  upstream vpnkit_reality {
    server 127.0.0.1:$XRAY_PORT;
  }
  server {
    listen 443;
$listen6
    ssl_preread on;
    proxy_pass \$vpnkit_backend;
    proxy_protocol on;
    proxy_timeout 1h;
  }
}
NGX
grep -qxF "include $NGINX_STREAM;" /etc/nginx/nginx.conf || printf '\ninclude %s;\n' "$NGINX_STREAM" >>/etc/nginx/nginx.conf
nginx -t -q || die "nginx -t не прошёл – проверьте /etc/nginx/nginx.conf"
if has_systemd; then
  systemctl enable -q nginx
  systemctl restart nginx
else
  if pgrep -x nginx >/dev/null; then nginx -s reload; else nginx; fi
fi
wait_port 443 10 || die "nginx не слушает 443"

if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow 443/tcp >/dev/null && say "ufw: открыт 443/tcp"
fi

# Xray панель запускает после себя – дожидаемся, чтобы установщик не рапортовал раньше времени.
wait_port "$XRAY_PORT" 30 || die "Xray не поднялся на 127.0.0.1:$XRAY_PORT (лог: $XUI_LOG)"

# ---------- итог ----------

echo
echo "${G}${B}Готово.${N} 3X-UI $XUI_VERSION, VLESS+REALITY на $PUBLIC_IP:443."
echo
echo "Пользователи:   ${B}vpnctl user add имя${N}   (vpnctl help – все команды)"
echo "Проверка:       ${B}vpnctl check${N}"
echo "Панель (только через SSH-туннель, на своём компьютере):"
echo "  ssh -N -L 2053:127.0.0.1:$PANEL_PORT root@$PUBLIC_IP"
echo "  затем http://127.0.0.1:2053/$PANEL_PATH/  – логин и пароль в $VPNKIT_ENV"
