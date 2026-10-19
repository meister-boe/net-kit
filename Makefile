IMAGE := vpnkit-test

.PHONY: test test-systemd lint live

# Сквозной тест в чистом Debian: установка, пользователи, трафик, копия.
test:
	tests/fetch-deps.sh
	# Docker Hub иногда рвёт соединение при проверке базового образа – до трёх попыток.
	for i in 1 2 3; do docker build -q -t $(IMAGE) -f tests/docker/Dockerfile . && break; \
	  [ $$i = 3 ] && exit 1; sleep 10; done
	docker run --rm --add-host game.test:127.0.0.1 --add-host www.game.test:127.0.0.1 --add-host store.game.test:127.0.0.1 --add-host git.game.test:127.0.0.1 --add-host app.game.test:127.0.0.1 --add-host brick-racing.game.test:127.0.0.1 --add-host notes.game.test:127.0.0.1 --add-host updates.game.test:127.0.0.1 \
	  -v $(CURDIR)/tests/.cache:/cache:ro \
	  -e VPNKIT_OFFLINE=/cache $(IMAGE)

# То же в контейнере с systemd: юнит x-ui, ограничения, падение, перезагрузка.
test-systemd:
	tests/systemd/run.sh

# Настоящий сервер снаружи: трафик по ссылкам пользователя, подписка, сайты, vpnctl check.
#   make live VPN_USER=имя VPNKIT_HOST=root@IP [VPNKIT_SSH="-i ключ"]
live:
	tests/live.sh "$(VPN_USER)" $(VPNKIT_HOST)

# shellcheck локально или, если его нет, из официального Docker-образа. Падает только на
# предупреждениях и ошибках: замечания info (SC2016 в bash -c '…' тестов и т. п.) – намеренные.
SHELLCHECK := $(shell command -v shellcheck || echo docker run --rm -v $(CURDIR):/mnt:ro -w /mnt koalaman/shellcheck:stable)
lint:
	$(SHELLCHECK) -x -S warning install.sh bin/vpnctl lib/common.sh tests/docker/e2e.sh tests/systemd/run.sh tests/systemd/checks.sh tests/uninstall.sh tests/fetch-deps.sh tools/site-push.sh tests/live.sh
