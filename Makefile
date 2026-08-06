# infra-ops-toolkit — development entry points.
#
#   make help      list every target
#   make check     everything CI runs, locally
#
SHELL := /usr/bin/env bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

SCRIPTS   := $(shell find . -name '*.sh' -not -path './.git/*' -not -path './.ansible/*' | sort)
PY_DIRS   := python-scripts tests
TF_DIRS   := $(wildcard terraform/modules/*/ terraform/examples/*/)

# Tools are optional; each target says so rather than failing with a bare
# "command not found".
have = $(shell command -v $(1) 2>/dev/null)

.PHONY: help
help: ## Show this help
	@printf '\033[1minfra-ops-toolkit\033[0m — available targets\n\n'
	@grep -hE '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
	  | sort \
	  | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'
	@printf '\n'

# ---------------------------------------------------------------------------
# Aggregate
# ---------------------------------------------------------------------------
.PHONY: check
check: lint test ## Run every lint and test target (what CI runs)
	@printf '\n\033[32mAll checks passed.\033[0m\n'

.PHONY: lint
lint: lint-shell lint-python lint-yaml lint-terraform lint-ansible ## Lint everything

.PHONY: test
test: test-bats test-python test-terraform ## Run every test suite

# ---------------------------------------------------------------------------
# Shell
# ---------------------------------------------------------------------------
.PHONY: lint-shell
lint-shell: ## ShellCheck + shfmt over every script
ifeq ($(call have,shellcheck),)
	@echo "shellcheck not installed — skipping (apt install shellcheck)"
else
	@echo "==> shellcheck ($(words $(SCRIPTS)) scripts)"
	@shellcheck --external-sources --severity=style --format=gcc $(SCRIPTS)
endif
ifeq ($(call have,shfmt),)
	@echo "shfmt not installed — skipping (go install mvdan.cc/sh/v3/cmd/shfmt@latest)"
else
	@echo "==> shfmt"
	@shfmt -d -i 4 -ci -bn $(SCRIPTS)
endif

.PHONY: fmt-shell
fmt-shell: ## Reformat every shell script with shfmt
	@shfmt -w -i 4 -ci -bn $(SCRIPTS)

.PHONY: test-bats
test-bats: ## Run the bats unit tests
ifeq ($(call have,bats),)
	@echo "bats not installed — skipping (apt install bats)"
else
	@echo "==> bats"
	@bats --print-output-on-failure --timing tests/bats/
endif

# ---------------------------------------------------------------------------
# Python
# ---------------------------------------------------------------------------
.PHONY: lint-python
lint-python: ## ruff + mypy over the Python scripts
	@echo "==> ruff check"
	@ruff check $(PY_DIRS)
	@echo "==> ruff format --check"
	@ruff format --check $(PY_DIRS)
	@echo "==> mypy"
	@mypy --python-version 3.9 python-scripts/

.PHONY: fmt-python
fmt-python: ## Reformat the Python sources
	@ruff check --fix $(PY_DIRS)
	@ruff format $(PY_DIRS)

.PHONY: test-python
test-python: ## Run the pytest suite
	@echo "==> pytest"
	@python3 -m pytest tests/python -q

# ---------------------------------------------------------------------------
# YAML / Ansible
# ---------------------------------------------------------------------------
.PHONY: lint-yaml
lint-yaml: ## yamllint over the repository
	@echo "==> yamllint"
	@yamllint .

.PHONY: lint-ansible
lint-ansible: ## ansible-lint at the production profile
	@echo "==> ansible-lint"
	@cd ansible && ansible-lint --offline --format=pep8

.PHONY: ansible-check
ansible-check: ## Dry-run the site playbook (--check --diff)
	@cd ansible && ansible-playbook -i inventory/hosts.yml playbooks/site.yml --check --diff

# ---------------------------------------------------------------------------
# Terraform
# ---------------------------------------------------------------------------
.PHONY: lint-terraform
lint-terraform: ## terraform fmt + validate over modules and examples
	@echo "==> terraform fmt"
	@terraform fmt -check -recursive -diff terraform/
	@for d in $(TF_DIRS); do \
	  echo "==> terraform validate $$d"; \
	  terraform -chdir="$$d" init -backend=false -input=false >/dev/null; \
	  terraform -chdir="$$d" validate -no-color; \
	done

.PHONY: fmt-terraform
fmt-terraform: ## Reformat the Terraform sources
	@terraform fmt -recursive terraform/

.PHONY: test-terraform
test-terraform: ## Run the Terraform module unit tests (plan-only, no credentials)
	@echo "==> terraform test"
	@terraform -chdir=terraform/modules/bootstrap init -backend=false -input=false >/dev/null
	@terraform -chdir=terraform/modules/bootstrap test -no-color

# ---------------------------------------------------------------------------
# Local demos
# ---------------------------------------------------------------------------
.PHONY: dry-run
dry-run: ## Dry-run every installer (no changes applied)
	@for s in installation_scripts/install_*.sh; do \
	  case "$$(basename $$s)" in \
	    install_nginx.sh|install_flask.sh) args="demo.example.com" ;; \
	    install_salt_minion.sh) args="10.0.0.1" ;; \
	    *) args="" ;; \
	  esac; \
	  printf '\n\033[1m==> %s\033[0m\n' "$$s"; \
	  DRY_RUN=true ASSUME_YES=true NAGIOS_ADMIN_PASSWORD=dry-run-placeholder \
	    bash "$$s" $$args || exit 1; \
	done

.PHONY: stats
stats: ## Print system stats in every output format
	@for f in text json csv prometheus; do \
	  printf '\n\033[1m==> %s\033[0m\n' "$$f"; \
	  sudo ./server_management/system_stats.sh --format $$f --no-public-ip; \
	done

.PHONY: observability
observability: ## Start the local Prometheus + Grafana stack
	docker compose -f observability/compose.yaml up -d
	@echo "Grafana:    http://localhost:3000 (admin/admin)"
	@echo "Prometheus: http://localhost:9090"

.PHONY: observability-down
observability-down: ## Stop the local observability stack
	docker compose -f observability/compose.yaml down

# ---------------------------------------------------------------------------
# Housekeeping
# ---------------------------------------------------------------------------
.PHONY: install-dev
install-dev: ## Install the development toolchain
	python3 -m pip install --upgrade ruff mypy pytest ansible-core ansible-lint yamllint
	@echo "Also install: shellcheck, shfmt, bats, terraform"

.PHONY: clean
clean: ## Remove caches and build artefacts
	@find . -type d -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null || true
	@find . -type d -name .pytest_cache -prune -exec rm -rf {} + 2>/dev/null || true
	@find . -type d -name .terraform -prune -exec rm -rf {} + 2>/dev/null || true
	@find . -name '.terraform.lock.hcl' -delete 2>/dev/null || true
	@rm -rf .mypy_cache .ruff_cache dist ansible/.ansible_fact_cache
	@echo "Cleaned."
