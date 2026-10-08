# Debian без systemd: install.sh сам запускает службы напрямую. Пакеты Debian, которые
# ставит install.sh, стоят заранее – тест не зависит от зеркал deb.debian.org.
FROM debian:trixie-slim
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends procps python3 \
      ca-certificates curl jq openssl iproute2 nginx libnginx-mod-stream qrencode age sqlite3 nftables rsync git xz-utils openssh-client >/dev/null \
 && rm -rf /var/lib/apt/lists/*
COPY . /src
CMD ["bash", "-c", "/src/tests/docker/e2e.sh && /src/tests/uninstall.sh"]
