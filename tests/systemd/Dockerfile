# Debian с systemd в роли PID 1: проверяем установщик так, как он работает на VPS,
# вместе с юнитом x-ui.service и его ограничениями.
FROM debian:trixie-slim
ENV container=docker
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends systemd systemd-sysv dbus \
      ca-certificates curl procps iproute2 python3 >/dev/null \
 && rm -rf /var/lib/apt/lists/* \
 && systemctl mask getty.target console-getty.service systemd-firstboot.service \
      systemd-udevd.service systemd-modules-load.service sys-kernel-debug.mount >/dev/null 2>&1 || true
COPY . /src
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
