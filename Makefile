IMAGE := vpnkit-test

.PHONY: test test-systemd lint

# Сквозной тест в чистом Debian: установка, пользователи, трафик, копия.
test:
	docker build -q -t $(IMAGE) -f tests/docker/Dockerfile .
	docker run --rm -v $(CURDIR)/tests/.cache:/cache:ro \
	  -e VPNKIT_TARBALL=/cache/$$(tests/fetch-xui.sh) $(IMAGE)

# То же в контейнере с systemd: юнит x-ui, ограничения, падение, перезагрузка.
test-systemd:
	tests/systemd/run.sh

lint:
	shellcheck -x install.sh bin/vpnctl lib/common.sh tests/docker/e2e.sh tests/systemd/run.sh tests/systemd/checks.sh tests/uninstall.sh tests/fetch-xui.sh
