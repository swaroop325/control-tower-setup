.DEFAULT_GOAL := help
SHELL := /bin/bash

help: ## list targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-12s %s\n", $$1, $$2}'

config: ## create config.env from config.env.example (never overwrites)
	@test -f config.env && echo 'config.env already exists' || (cp config.env.example config.env && echo 'created config.env - edit it')

lint: ## offline checks (cfn-lint, shell, JSON, parameter wiring)
	tests/lint.sh

validate: ## validate every template against the CloudFormation API (needs AWS credentials)
	@set -e; for f in layer*/*.yaml layer1-governance/policies/*.yaml; do \
	  printf '%-62s' $$f; aws cloudformation validate-template --template-body file://$$f --query 'length(Parameters)' --output text; done

whoami: ## show which AWS account the scripts will act on
	@aws sts get-caller-identity --query '[Account,Arn]' --output text

deploy: lint whoami ## deploy all layers (idempotent)
	scripts/deploy.sh all

deploy-%: lint whoami ## deploy one layer, e.g. make deploy-0
	scripts/deploy.sh $*

new-account: ## plan (or APPLY=1) a new OU/account: make new-account ARGS='--ou Finance --name x --email y ...'
	scripts/new-account.sh $(ARGS) $(if $(APPLY),--apply)

harden: ## apply account-level hardening to all (or ACCOUNTS="id id") accounts
	scripts/harden-accounts.sh $(ACCOUNTS)

destroy: whoami ## tear down layers 2 -> 1 (DESTROY_LANDING_ZONE=true for layer 0)
	scripts/destroy.sh

.PHONY: help new-account config lint validate whoami deploy harden destroy
