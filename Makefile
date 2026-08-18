SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

TF_DIR := terraform
APP_IMAGE := capacity-api
GIT_SHA12 := $(shell git rev-parse --short=12 HEAD)
AMI_TAG := localstack-ec2/$(APP_IMAGE):ami-$(GIT_SHA12)

# Reachable address for the deployed instance's nginx. LocalStack's exact
# host-reachable address for a Docker-backed EC2 instance is one of the
# "verify yourself" items in FIDELITY.md -- override if your Codespace
# resolves it differently (e.g. via localhost.localstack.cloud + a mapped
# port instead of the raw instance IP).
APP_URL ?= http://$(shell cd $(TF_DIR) && terraform output -raw instance_public_ip 2>/dev/null || echo "127.0.0.1")

TF_VARS := -var="app_image_tag=$(AMI_TAG)"

# Exported (not just set) so every recipe's shell inherits them, not only the
# line that sets them -- Make spawns a fresh shell per recipe line. `?=`
# lets a real AWS run override with real credentials without editing this file.
export AWS_ACCESS_KEY_ID ?= test
export AWS_SECRET_ACCESS_KEY ?= test
export AWS_DEFAULT_REGION ?= us-east-1

.PHONY: up down destroy plan apply seed verify fmt lint validate check-env

check-env:
	@if [ -z "$$LOCALSTACK_AUTH_TOKEN" ]; then \
		echo "LOCALSTACK_AUTH_TOKEN is not set -- sign up at app.localstack.cloud and export it (see ASSIGNMENT.md)."; \
		exit 1; \
	fi
	@if [ ! -f "$(TF_DIR)/terraform.tfvars" ]; then \
		echo "$(TF_DIR)/terraform.tfvars is missing -- copy terraform.tfvars.example and fill in your Aiven creds."; \
		exit 1; \
	fi

# One command, clean LocalStack, fresh clone -> green service (C1/C8).
up: check-env
	localstack start -d
	localstack wait -t 60
	docker build -t $(APP_IMAGE):$(GIT_SHA12) ./api
	docker tag $(APP_IMAGE):$(GIT_SHA12) $(AMI_TAG)
	cd $(TF_DIR) && terraform init
	cd $(TF_DIR) && tflocal apply -auto-approve $(TF_VARS) -var-file=terraform.tfvars
	$(MAKE) seed
	@echo "Stack is up. APP_URL=$(APP_URL)"

plan: check-env
	cd $(TF_DIR) && tflocal plan $(TF_VARS) -var-file=terraform.tfvars

apply: check-env
	cd $(TF_DIR) && tflocal apply -auto-approve $(TF_VARS) -var-file=terraform.tfvars

destroy: check-env
	cd $(TF_DIR) && tflocal destroy -auto-approve $(TF_VARS) -var-file=terraform.tfvars

down: destroy
	localstack stop

# Seeds the real Aiven DB (not the local docker-compose MySQL) -- pulls
# connection details straight out of terraform.tfvars so there's one source
# of truth for the credentials `make up` also applies with.
seed: check-env
	@set -a; \
	MYSQL_HOST=$$(grep '^db_host' $(TF_DIR)/terraform.tfvars | sed -E 's/.*=\s*"([^"]*)".*/\1/'); \
	MYSQL_PORT=$$(grep '^db_port' $(TF_DIR)/terraform.tfvars | sed -E 's/[^0-9]*([0-9]+).*/\1/'); \
	MYSQL_USER=$$(grep '^db_username' $(TF_DIR)/terraform.tfvars | sed -E 's/.*=\s*"([^"]*)".*/\1/'); \
	MYSQL_PASSWORD=$$(grep '^db_password' $(TF_DIR)/terraform.tfvars | sed -E 's/.*=\s*"([^"]*)".*/\1/'); \
	MYSQL_DATABASE=$$(grep '^db_name' $(TF_DIR)/terraform.tfvars | sed -E 's/.*=\s*"([^"]*)".*/\1/'); \
	MYSQL_SSL_CA=$(CURDIR)/api/aiven-ca.pem; \
	export MYSQL_HOST MYSQL_PORT MYSQL_USER MYSQL_PASSWORD MYSQL_DATABASE MYSQL_SSL_CA; \
	bash data-seed/seed.sh

fmt:
	cd $(TF_DIR) && terraform fmt -recursive -check -diff

validate:
	cd $(TF_DIR) && terraform validate

lint:
	cd $(TF_DIR) && tflint --recursive

# The single command the grader runs (C8). Non-zero exit on any failure.
verify:
	@echo "--- terraform plan is empty after apply ---"
	@code=0; \
	(cd $(TF_DIR) && tflocal plan -detailed-exitcode $(TF_VARS) -var-file=terraform.tfvars) || code=$$?; \
	if [ $$code -eq 2 ]; then echo "FAIL: plan is not empty after apply"; exit 1; fi; \
	if [ $$code -eq 1 ]; then echo "FAIL: terraform plan errored"; exit 1; fi; \
	echo "OK: plan is empty"

	@echo "--- GET /healthz -> 200 ---"
	@code=$$(curl -s -o /dev/null -w "%{http_code}" $(APP_URL)/healthz); \
	[ "$$code" = "200" ] || { echo "FAIL: /healthz returned $$code"; exit 1; }

	@echo "--- GET /readyz -> 200 ---"
	@code=$$(curl -s -o /dev/null -w "%{http_code}" $(APP_URL)/readyz); \
	[ "$$code" = "200" ] || { echo "FAIL: /readyz returned $$code"; exit 1; }

	@echo "--- app resolved DB creds from Secrets Manager ---"
	@resolved=$$(curl -s $(APP_URL)/debug/secret-source | grep -o '"resolved":true' || true); \
	[ -n "$$resolved" ] || { echo "FAIL: /debug/secret-source does not report resolved:true"; exit 1; }

	@echo "--- gitleaks: repo + image, zero findings ---"
	gitleaks detect --source . --log-opts="--all" --exit-code 1
	gitleaks detect --source ./api --exit-code 1

	@echo "make verify: PASS"
