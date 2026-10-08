# Debian с systemd в роли PID 1: проверяем установщик так, как он работает на VPS,
# вместе с юнитом x-ui.service и его ограничениями. Пакеты Debian, которые ставит
# install.sh, стоят заранее – тест не зависит от зеркал deb.debian.org.
FROM debian:trixie-slim
ENV container=docker
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends systemd systemd-sysv dbus \
      procps python3 ca-certificates curl jq openssl iproute2 nginx libnginx-mod-stream qrencode age sqlite3 nftables rsync git xz-utils openssh-client openssh-server >/dev/null \
 && rm -rf /var/lib/apt/lists/* \
 && systemctl mask getty.target console-getty.service systemd-firstboot.service \
      systemd-udevd.service systemd-modules-load.service sys-kernel-debug.mount >/dev/null 2>&1 || true
COPY . /src
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
