# Common tasks. Run `make` for the list.
SHELL := /bin/bash
HOST ?= lab
ADMIN ?= ops
PROMETHEUS_IMAGE := prom/prometheus:v3.16.0

.DEFAULT_GOAL := help
.PHONY: help lint test molecule tf-init tf-plan tf-apply deploy check tunnel

help: ## Show this help
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-10s %s\n", $$1, $$2}'

lint: ## ShellCheck, yamllint, ansible-lint, terraform fmt
	shellcheck -x scripts/*.sh tests/*.bats
	yamllint -s .
	cd ansible && ansible-lint
	terraform fmt -check -recursive terraform

test: ## bats, Python unit tests and Prometheus rule tests
	bats tests/
	python3 -m unittest discover tests
	docker run --rm -v "$$PWD:/lab:ro" -w /lab --entrypoint promtool $(PROMETHEUS_IMAGE) test rules tests/prometheus/alerts_test.yml

molecule: ## Every Molecule scenario (needs Docker, takes a while)
	for role in hardening app node_exporter backup monitoring; do (cd ansible/roles/$$role && molecule test) || exit 1; done
	cd ansible && molecule test

tf-init: ## terraform init with the S3 backend (needs terraform/backend.hcl)
	terraform -chdir=terraform init -backend-config=backend.hcl

tf-plan: ## terraform plan
	terraform -chdir=terraform plan -out=lab.tfplan

tf-apply: ## Apply the saved plan
	terraform -chdir=terraform apply lab.tfplan

deploy: ## Run the full playbook against the inventory
	cd ansible && ansible-playbook site.yml --ask-vault-pass

check: ## Dry run: show what the playbook would change
	cd ansible && ansible-playbook site.yml --ask-vault-pass --check --diff

tunnel: ## Open Grafana (3000), Prometheus (9090) and Alertmanager (9093) on localhost
	ssh -N -L 3000:127.0.0.1:3000 -L 9090:127.0.0.1:9090 -L 9093:127.0.0.1:9093 $(ADMIN)@$(HOST)
