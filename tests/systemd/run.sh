#!/usr/bin/env bash
# run.sh – тест-контейнер с systemd: собирает образ, поднимает контейнер с /sbin/init,
# гоняет e2e.sh и checks.sh, перезагружает контейнер и проверяет автозапуск.
# Контейнер удаляется в конце, в том числе при ошибке (KEEP=1 – оставить для разбора).
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
IMAGE=vpnkit-systemd-test
NAME=vpnkit-systemd-$$

cleanup() { [[ ${KEEP:-0} == 1 ]] && { echo "Контейнер оставлен: $NAME"; return; }; docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

"$ROOT/tests/fetch-deps.sh"
# Docker Hub иногда рвёт соединение при проверке базового образа – до трёх попыток.
for i in 1 2 3; do
  docker build -q -t "$IMAGE" -f "$ROOT/tests/systemd/Dockerfile" "$ROOT" >/dev/null && break
  [[ $i == 3 ]] && exit 1; sleep 10
done

# systemd в контейнере нужны свой cgroup-namespace, tmpfs для /run и права на
# пространства имён для ограничений юнита (ProtectSystem, PrivateTmp и т. п.).
docker run -d --name "$NAME" --privileged --cgroupns=private \
  --tmpfs /run --tmpfs /run/lock --tmpfs /tmp \
  --add-host game.test:127.0.0.1 --add-host www.game.test:127.0.0.1 --add-host store.game.test:127.0.0.1 --add-host git.game.test:127.0.0.1 --add-host app.game.test:127.0.0.1 --add-host brick-racing.game.test:127.0.0.1 --add-host notes.game.test:127.0.0.1 --add-host updates.game.test:127.0.0.1 \
  -v "$ROOT/tests/.cache:/cache:ro" "$IMAGE" >/dev/null

boot() {
  for _ in $(seq 60); do
    state=$(docker exec "$NAME" systemctl is-system-running 2>/dev/null || true)
    [[ $state == running || $state == degraded ]] && return 0
    sleep 1
  done
  docker exec "$NAME" systemctl --failed --no-pager || true
  echo "systemd не загрузился: $state" >&2; return 1
}
boot
docker exec -e VPNKIT_OFFLINE=/cache "$NAME" /src/tests/docker/e2e.sh
docker exec -e VPNKIT_OFFLINE=/cache "$NAME" /src/tests/systemd/checks.sh main
docker restart "$NAME" >/dev/null
boot
docker exec -e VPNKIT_OFFLINE=/cache "$NAME" /src/tests/systemd/checks.sh reboot
docker exec -e VPNKIT_OFFLINE=/cache "$NAME" /src/tests/uninstall.sh
printf '\n\033[32m\033[1mТест с systemd пройден.\033[0m\n'
