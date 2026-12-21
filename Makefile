.PHONY: test unit lint ansible e2e image

test: lint unit ansible  ## allt som går att köra utan Kubernetes

unit:
	python3 -m pytest -q tests
	tests/backup_test.sh
	cd monitoring && promtool test rules alerts_test.yml

lint:
	shellcheck scripts/*.sh tests/*.sh
	yamllint .
	cd ansible && ansible-lint site.yml
	helm lint helm/driftlabb
	helm template t helm/driftlabb | kubeconform -strict -summary

ansible:
	DISTRO=ubuntu scripts/ansible-test.sh
	DISTRO=rocky scripts/ansible-test.sh

e2e:  ## kräver Docker och kind
	scripts/e2e.sh

image:
	docker build -t driftlabb:0.1.0 .
