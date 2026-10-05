# Чистый Debian без systemd: install.sh сам запускает службы напрямую.
FROM debian:trixie-slim
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends ca-certificates curl procps iproute2 python3 >/dev/null \
 && rm -rf /var/lib/apt/lists/*
COPY . /src
CMD ["bash", "-c", "/src/tests/docker/e2e.sh && /src/tests/uninstall.sh"]
