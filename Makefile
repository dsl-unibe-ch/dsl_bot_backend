PYTHON := $(firstword $(wildcard .venv/bin/python) $(wildcard .venv/Scripts/python.exe) python)
VERSION=$(shell grep '^version' pyproject.toml | head -1 | cut -d '"' -f2)
FE_DIR := .tmp/e2e-frontend
FE_REPO := https://github.com/dsl-unibe-ch/dsl_bot_frontend
FE_BRANCH ?= main
FE_PORT := 5173
E2E_CUSTOMER_ID ?= bnf
INTERACTIVE_LOGIN ?= true
E2E_LOGIN_TIMEOUT_SECONDS ?= 60
INTERACTIVE_LOGIN_ARGS := $(if $(filter true 1 yes,$(INTERACTIVE_LOGIN)),--headed -s --interactive-login --login-timeout-seconds $(E2E_LOGIN_TIMEOUT_SECONDS),)
E2E_LOCAL_FRONTEND_URL = $(shell ENV=$(ENV) PYTHONPATH=$(CURDIR) $(PYTHON) -c "from app.config import settings; from app.customer_config import get_customer_config; print(get_customer_config(settings.FALLBACK_CUSTOMER_ID).FRONTEND_ORIGIN)")
CUSTOMER_REGISTRY_DIR ?= customer_config
FALLBACK_CUSTOMER_ID ?= default
CUSTOMER_REGISTRY_MANIFEST_CONTAINER ?= customer-registry
CUSTOMER_REGISTRY_CONTAINER_PREFIX ?= customer-registry-

lint:
	@echo $@
	$(PYTHON) -m ruff format app demo 
	@echo $@
	$(PYTHON) -m ruff check --fix app demo 

.PHONY: validate-customer-registry
validate-customer-registry:
	@PYTHONPATH=$(CURDIR) $(PYTHON) -m scripts.validate_customer_registry \
		--config-dir "$(CUSTOMER_REGISTRY_DIR)" \
		--fallback-customer-id "$(FALLBACK_CUSTOMER_ID)"

.PHONY: upload-customer-registry
upload-customer-registry:
	@$(TF) -chdir=$(TF_DIR) workspace select global >/dev/null 2>&1 || \
		{ echo "ERROR: Terraform workspace 'global' not found"; exit 1; }; \
	REGISTRY_ACCOUNT_URL="$$( $(TF) -chdir=$(TF_DIR) output -raw AZURE_CUSTOMER_REGISTRY_ACCOUNT_URL 2>/dev/null )"; \
	test -n "$$REGISTRY_ACCOUNT_URL" || { echo "ERROR: customer registry account URL output not found"; exit 1; }; \
	PYTHONPATH=$(CURDIR) $(PYTHON) -m scripts.upload_customer_registry \
		--account-url "$$REGISTRY_ACCOUNT_URL" \
		--config-dir "$(CUSTOMER_REGISTRY_DIR)" \
		--fallback-customer-id "$(FALLBACK_CUSTOMER_ID)" \
		--manifest-container "$(CUSTOMER_REGISTRY_MANIFEST_CONTAINER)" \
		--customer-container-prefix "$(CUSTOMER_REGISTRY_CONTAINER_PREFIX)"

.PHONY: generate-assessment-dataset
generate-assessment-dataset:
	@echo $@
	@CUSTOMER_NAME=$${CUSTOMER_NAME:?Set CUSTOMER_NAME (e.g. make $@ CUSTOMER_NAME=bnf)} ; \
	ENV=dev PYTHONPATH=$(shell pwd) python scripts/assessment_data/generate_AI_assessment_dataset.py --customer-name $$CUSTOMER_NAME

.PHONY: upload-ai-assessment-dataset
upload-ai-assessment-dataset:
	@echo $@
	@CUSTOMER_NAME=$${CUSTOMER_NAME:?Set CUSTOMER_NAME (e.g. make $@ CUSTOMER_NAME=bnf)} ; \
	ENV=dev PYTHONPATH=$(shell pwd) python scripts/assessment_data/upload_AI_dataset_to_langfuse.py --customer-name $$CUSTOMER_NAME

.PHONY: upload-human-annotations
upload-human-annotations:
	@echo $@
	@CUSTOMER_NAME=$${CUSTOMER_NAME:?Set CUSTOMER_NAME (e.g. make $@ CUSTOMER_NAME=bnf)} ; \
	ENV=dev PYTHONPATH=$(shell pwd) python scripts/assessment_data/upload_human_annotations_to_langfuse.py --customer-name $$CUSTOMER_NAME

.PHONY: download-langfuse-dataset
download-langfuse-dataset:
	@echo $@
	@DATASET=$${DATASET:?Set DATASET (e.g. make $@ DATASET=bnf_human_annotated)} ; \
	ENV=dev PYTHONPATH=$(shell pwd) python scripts/assessment_data/download_from_langfuse.py dataset "$$DATASET"

.PHONY: download-langfuse-experiment
download-langfuse-experiment:
	@echo $@
	@EXPERIMENT=$${EXPERIMENT:?Set EXPERIMENT to the run name (e.g. make $@ EXPERIMENT=6b5172f-2026-12-17T12-34-57)} ; \
	ENV=dev PYTHONPATH=$(shell pwd) python scripts/assessment_data/download_from_langfuse.py experiment "$$EXPERIMENT"

.PHONY: require-customer-name
require-customer-name:
	@test -n "$(strip $(CUSTOMER_NAME))" || { echo "ERROR: Set CUSTOMER_NAME to a registry customer ID (e.g. make run-demo CUSTOMER_NAME=bnf)"; exit 1; }

run-demo: require-customer-name build-image-dev compose-down-dev compose-up-dev
	@echo $@
	@ENV=dev PYTHONPATH=$(shell pwd) REDIS_HOST=localhost python demo/demo.py --customer_name "$(CUSTOMER_NAME)"

show-last-trace:
	@echo $@
	@ENV=$${ENV:-dev}; \
	CONN_STR=$$(grep -E '^AZURE_STORAGE_ACCOUNT_PRIMARY_CONNECTION_STRING=' .env.$${ENV} | cut -d'=' -f2-); \
	CONTAINER_NAME=$$(grep -E '^AZURE_CONTAINER_STORAGE_NAME=' .env.$${ENV} | cut -d'=' -f2-); \
	BLOB_NAME=$$(az storage blob list \
		--connection-string "$$CONN_STR" \
		--container-name "$$CONTAINER_NAME" \
		--prefix rag_logs/ \
		--num-results 1 \
		--query "sort_by(@,&properties.lastModified)[-1].name" \
		-o tsv); \
	if [ -z "$$BLOB_NAME" ]; then \
		echo "No log blobs found under rag_logs/"; \
		exit 0; \
	fi; \
	TMP_FILE=".tmp/show-last-trace.log"; \
	az storage blob download \
		--connection-string "$$CONN_STR" \
		--container-name "$$CONTAINER_NAME" \
		--name "$$BLOB_NAME" \
		--file "$$TMP_FILE" \
		--overwrite >/dev/null; \
	echo "Blob: $$BLOB_NAME"; \
	$(PYTHON) -c "import json, pathlib; envelope=json.loads(pathlib.Path('$$TMP_FILE').read_text(encoding='utf-8')); d=json.loads(envelope['message']); print(json.dumps(d.get('agentic_trace', []), indent=2)); print('agentic_search_enabled=', d.get('agentic_search_enabled')); print('retrieval_count=', d.get('retrieval_count')); print('agent_action_count=', d.get('agent_action_count'))"; \
	rm -f "$$TMP_FILE"


build-image-dev:
	@ENV=dev; \
	. ./.env.$${ENV}; \
	docker buildx build --platform linux/amd64,linux/arm64 \
	-t $${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER}/dsl-bot-backend-api:$(VERSION)-$${ENV} \
	-f Dockerfile . --load

build-image-prod:
	@ENV=prod; \
	. ./.env.$${ENV}; \
	docker buildx build --platform linux/amd64,linux/arm64 \
	-t $${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER}/dsl-bot-backend-api:$(VERSION)-$${ENV} \
	-f Dockerfile . --load

compose-up-dev:
	@echo $@
	@ENV=dev; \
	. ./.env.$${ENV}; \
	ENV=$${ENV} VERSION=$(VERSION) AZURE_CONTAINER_REGISTRY_LOGIN_SERVER=$${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER} docker compose --project-name dsl-bot-backend-$${ENV} up -d

compose-up-prod:
	@echo $@
	@ENV=prod; \
	. ./.env.$${ENV}; \
	ENV=$${ENV} VERSION=$(VERSION) AZURE_CONTAINER_REGISTRY_LOGIN_SERVER=$${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER} docker compose --project-name dsl-bot-backend-$${ENV} up -d

compose-down-dev:
	@echo $@
	@ENV=dev; \
	. ./.env.$${ENV}; \
	ENV=$${ENV} VERSION=$(VERSION) AZURE_CONTAINER_REGISTRY_LOGIN_SERVER=$${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER} docker compose --project-name dsl-bot-backend-$${ENV} down

compose-down-prod:
	@echo $@
	@ENV=prod; \
	. ./.env.$${ENV}; \
	ENV=$${ENV} VERSION=$(VERSION) AZURE_CONTAINER_REGISTRY_LOGIN_SERVER=$${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER} docker compose --project-name dsl-bot-backend-$${ENV} down

push-image-dev:
	@ENV=dev; \
	. ./.env.$${ENV}; \
	read -p "Username: " USERNAME; \
	read -s -p "Password: " PASSWORD; echo; \
	echo $$PASSWORD | docker login $${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER} -u $$USERNAME --password-stdin; \
	if ! docker manifest inspect $${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER}/dsl-bot-backend-api:${VERSION}-$${ENV} >/dev/null 2>&1; then \
		echo "Image does not exist in registry, pushing..."; \
		docker push $${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER}/dsl-bot-backend-api:${VERSION}-$${ENV}; \
	else \
		echo "Image already exists in registry, skipping push."; \
	fi

push-image-prod:
	@ENV=prod; \
	. ./.env.$${ENV}; \
	read -p "Username: " USERNAME; \
	read -s -p "Password: " PASSWORD; echo; \
	echo $$PASSWORD | docker login $${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER} -u $$USERNAME --password-stdin; \
	if ! docker manifest inspect $${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER}/dsl-bot-backend-api:${VERSION}-$${ENV} >/dev/null 2>&1; then \
		echo "Image does not exist in registry, pushing..."; \
		docker push $${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER}/dsl-bot-backend-api:${VERSION}-$${ENV}; \
	else \
		echo "Image already exists in registry, skipping push."; \
	fi

unit-tests: build-image-dev compose-down-dev compose-up-dev
	@echo $@
	@ENV=dev CUSTOMER_NAME=$${CUSTOMER_NAME:-} PYTHONPATH=$(shell pwd) REDIS_HOST=localhost pytest -v -s -m langfuse tests/unit/ $(if $(SUITE),-k "$(SUITE)")


# ---- E2E Testing with Local FE and BE ----
.PHONY: setup-fe-local setup-be-local e2e-local2local stop-fe-local

.PHONY: clone-fe
clone-fe:
	@echo "Cloning frontend branch $(FE_BRANCH) for E2E testing..."
	@rm -rf "$(FE_DIR)"
	@git clone --depth 1 --branch "$(FE_BRANCH)" "$(FE_REPO)" "$(FE_DIR)"

setup-fe-local: clone-fe
	@echo "Setting up Frontend for local E2E testing..."
	@echo "Installing frontend dependencies..."
	@cd $(FE_DIR) && pnpm install
	@echo "Configuring PUBLIC_API environment variable..."
	@BACKEND_URL=$$(grep -E '^BACKEND_URL=' .env.$(ENV) | cut -d'=' -f2- | tr -d '"' | sed 's:/*$$::'); \
	echo "Detected BACKEND_URL: $$BACKEND_URL"; \
	if [ -f "$(FE_DIR)/.env" ]; then \
		grep -v '^PUBLIC_API=' "$(FE_DIR)/.env" > "$(FE_DIR)/.env.tmp" || true; \
		mv "$(FE_DIR)/.env.tmp" "$(FE_DIR)/.env"; \
	fi; \
	echo "PUBLIC_API=$$BACKEND_URL" >> "$(FE_DIR)/.env"
	@echo "Frontend setup complete!"

setup-be-local:
	@echo "Setting up Backend for local E2E testing..."
	@echo "Installing Chromium for Playwright..."
	@$(PYTHON) -m playwright install chromium
	@echo "Configuring .env.$(ENV) for local testing..."
	@grep -v '^BACKEND_URL=' .env.$(ENV) > .env.$(ENV).tmp || true
	@echo "BACKEND_URL=http://localhost:8000" >> .env.$(ENV).tmp
	@mv .env.$(ENV).tmp .env.$(ENV)
	@echo "Backend E2E setup complete!"

stop-fe-local:
	@echo "Stopping frontend server..."
	@if [ -f .fe-server.pid ]; then \
		FE_PID=$$(cat .fe-server.pid); \
		if ps -p $$FE_PID > /dev/null 2>&1; then \
			echo "Killing frontend server process $$FE_PID..."; \
			kill $$FE_PID 2>/dev/null || true; \
			sleep 2; \
			kill -9 $$FE_PID 2>/dev/null || true; \
		fi; \
		rm -f .fe-server.pid; \
	fi
	@FE_PIDS=$$(lsof -ti tcp:$(FE_PORT) 2>/dev/null); \
	if [ -n "$$FE_PIDS" ]; then \
		echo "Killing processes listening on port $(FE_PORT): $$FE_PIDS"; \
		kill $$FE_PIDS 2>/dev/null || true; \
	fi
	@echo "Frontend server stopped."

e2e-local2local: setup-be-local setup-fe-local build-image-$(ENV) compose-down-$(ENV) compose-up-$(ENV)
	@echo "========================================"
	@echo "Local FE to Local BE E2E Test Workflow"
	@echo "========================================"
	@echo ""
	@echo "Stopping any existing frontend servers..."
	@$(MAKE) stop-fe-local
	@echo "STEP 1/2: Starting frontend server in background..."
	@(cd $(FE_DIR) && pnpm dev --port $(FE_PORT) --strictPort > $(shell pwd)/.fe-server.log 2>&1 & echo $$! > $(shell pwd)/.fe-server.pid)
	@echo "Waiting for frontend server to be ready..."
	@timeout=60; \
	while ! curl -s http://localhost:$(FE_PORT) > /dev/null 2>&1; do \
		timeout=$$((timeout - 1)); \
		if [ $$timeout -le 0 ]; then \
			echo "ERROR: Frontend server failed to start within 60 seconds"; \
			echo "Frontend server logs:"; \
			cat .fe-server.log 2>/dev/null || echo "No logs available"; \
			$(MAKE) stop-fe-local; \
			exit 1; \
		fi; \
		sleep 1; \
	done
	@echo "Frontend server is ready!"
	@echo "STEP 2/2: Running E2E tests against local FE and local BE..."
	@KAFKA_LOGGING_ENABLED=false ENV=$(ENV) PYTHONPATH=$(shell pwd) $(PYTHON) -m pytest -v tests/e2e/ $(INTERACTIVE_LOGIN_ARGS) --frontend-url "$(E2E_LOCAL_FRONTEND_URL)" --customer-id "$(E2E_CUSTOMER_ID)" || \
		(echo "Tests failed, cleaning up..."; $(MAKE) stop-fe-local; exit 1)
	@echo "Tests completed successfully!"
	@$(MAKE) stop-fe-local
	@rm -f .fe-server.log
	@echo ""
	@echo "========================================"
	@echo "Local FE to Local BE E2E Test Complete!"
	@echo "========================================"

# ---- E2E Testing with Local FE and Remote BE (AKS) ----
.PHONY: get-aks-external-ip setup-fe-remote e2e-local2remote e2e-remote2remote

get-aks-external-ip:
	@echo "Getting AKS external IP for $(ENV)..." >&2
	@KUBECONFIG_FILE=scripts/terraform/azure/outputs/$(ENV).kubeconfig; \
	if [ ! -f "$$KUBECONFIG_FILE" ]; then \
		echo "ERROR: $$KUBECONFIG_FILE not found. Run 'make kubeconfig-$(ENV)' first." >&2; \
		exit 1; \
	fi; \
	AKS_EXTERNAL_IP=$$(KUBECONFIG="$$KUBECONFIG_FILE" kubectl get svc -n dsl-bot-$(ENV) -o jsonpath='{.items[?(@.spec.type=="LoadBalancer")].status.loadBalancer.ingress[0].ip}' 2>/dev/null); \
	if [ -z "$$AKS_EXTERNAL_IP" ]; then \
		echo "ERROR: Could not find external IP. Make sure the service is deployed." >&2; \
		exit 1; \
	fi; \
	echo "$$AKS_EXTERNAL_IP"

update-apim-backend-url:
	@echo "Updating apim_backend_url for $(ENV)..." >&2
	@TFVARS_FILE=scripts/terraform/azure/environments/$(ENV).tfvars; \
	if [ ! -f "$$TFVARS_FILE" ]; then \
		echo "ERROR: $$TFVARS_FILE not found." >&2; \
		exit 1; \
	fi; \
	AKS_EXTERNAL_IP=$$($(MAKE) --no-print-directory get-aks-external-ip ENV=$(ENV)); \
	if [ -z "$$AKS_EXTERNAL_IP" ]; then \
		echo "ERROR: AKS external IP is empty. Ensure the service exists and has a LoadBalancer IP." >&2; \
		exit 1; \
	fi; \
	AKS_BACKEND_URL="http://$$AKS_EXTERNAL_IP:8000"; \
	echo "Setting apim_backend_url=$$AKS_BACKEND_URL"; \
	grep -v '^apim_backend_url' "$$TFVARS_FILE" > "$$TFVARS_FILE.tmp" || true; \
	echo "apim_backend_url = \"$$AKS_BACKEND_URL\"" >> "$$TFVARS_FILE.tmp"; \
	mv "$$TFVARS_FILE.tmp" "$$TFVARS_FILE"

setup-fe-remote: clone-fe
	@echo "Setting up Frontend for remote backend testing ($(ENV))..."
	@echo "Installing frontend dependencies..."
	@cd $(FE_DIR) && pnpm install
	@BACKEND_URL_REMOTE=$$(grep -E '^BACKEND_URL=' .env.$(ENV) | cut -d'=' -f2- | tr -d '"' | sed 's:/*$$::'); \
	if [ -z "$$BACKEND_URL_REMOTE" ]; then \
		echo "ERROR: BACKEND_URL is required in .env.$(ENV)"; \
		exit 1; \
	fi; \
	echo "Configuring frontend to use remote backend: $$BACKEND_URL_REMOTE"; \
	if [ -f "$(FE_DIR)/.env" ]; then \
		grep -v '^PUBLIC_API=' "$(FE_DIR)/.env" > "$(FE_DIR)/.env.tmp" || true; \
		mv "$(FE_DIR)/.env.tmp" "$(FE_DIR)/.env"; \
	fi; \
	echo "PUBLIC_API=$$BACKEND_URL_REMOTE" >> "$(FE_DIR)/.env"
	@echo "Frontend setup for remote backend testing is complete!"

e2e-local2remote:
	@echo "========================================"
	@echo "Local FE to Remote BE E2E Test Workflow ($(ENV))"
	@echo "========================================"
	@echo ""
	@echo "NOTE: Make sure that the backend URL is correctly set to the APIM URL in the .env.$(ENV) file."
	@echo "Step 1/1: Running E2E tests against local FE and remote BE...."
	@$(MAKE) setup-fe-remote ENV=$(ENV)
	@echo "[audit] BACKEND_URL after setup-fe-remote: $$(rg -m 1 '^BACKEND_URL=' .env.$(ENV) | cut -d'=' -f2- | tr -d '"')"
	@echo "Stopping any existing frontend servers..."
	@$(MAKE) stop-fe-local
	@echo "Starting frontend server in background..."
	@(cd $(FE_DIR) && pnpm dev --port $(FE_PORT) --strictPort > $(shell pwd)/.fe-server.log 2>&1 & echo $$! > $(shell pwd)/.fe-server.pid)
	@echo "Waiting for frontend server to be ready..."
	@timeout=60; \
	while ! curl -s http://localhost:$(FE_PORT) > /dev/null 2>&1; do \
		timeout=$$((timeout - 1)); \
		if [ $$timeout -le 0 ]; then \
			echo "ERROR: Frontend server failed to start within 60 seconds"; \
			echo "Frontend server logs:"; \
			cat .fe-server.log 2>/dev/null || echo "No logs available"; \
			$(MAKE) stop-fe-local; \
			exit 1; \
		fi; \
		sleep 1; \
	done
	@echo "Frontend server is ready!"
	@BACKEND_URL_VAL=$$(grep -E '^BACKEND_URL=' .env.$(ENV) | cut -d'=' -f2- | tr -d '"'); \
	echo "Using frontend URL from the customer registry"; \
	echo "Using BACKEND_URL=$$BACKEND_URL_VAL"
	@echo "Running E2E tests with local FE and remote BE..."
	@KAFKA_LOGGING_ENABLED=false ENV=$(ENV) PYTHONPATH=$(shell pwd) $(PYTHON) -m pytest -v tests/e2e/ $(INTERACTIVE_LOGIN_ARGS) --frontend-url "$(E2E_LOCAL_FRONTEND_URL)" --customer-id "$(E2E_CUSTOMER_ID)" || \
		(echo "Tests failed, cleaning up..."; $(MAKE) stop-fe-local; exit 1)
	@$(MAKE) stop-fe-local
	@rm -f .fe-server.log
	@echo ""
	@echo "========================================"
	@echo "Local FE to Remote BE Test Complete!"
	@echo "========================================"

e2e-remote2remote:
	@echo "========================================"
	@echo "Remote FE to Remote BE E2E Test Workflow ($(ENV))"
	@echo "========================================"
	@echo ""
	@echo "NOTE: Make sure that the backend URL is correctly set to the APIM URL in the .env.$(ENV) file."
	@echo "Step 1/2: Set frontend IP to the remote frontend URL in the .env.$(ENV) file."
	if [ -z "$(FRONTEND_URL)" ]; then \
		echo "ERROR: FRONTEND_URL is required. Usage: make e2e-remote2remote ENV=dev FRONTEND_URL=<url>"; \
		exit 1; \
	fi; \
	BACKEND_URL=$$(grep -E '^BACKEND_URL=' .env.$(ENV) | cut -d'=' -f2- | tr -d '"' | sed 's:/*$$::'); \
	if [ -z "$$BACKEND_URL" ]; then \
		echo "ERROR: BACKEND_URL is required in .env.$(ENV)"; \
		exit 1; \
	fi; \
	echo "Frontend URL: $(FRONTEND_URL)"; \
	echo "Backend URL: $$BACKEND_URL"; \
	grep -v '^BACKEND_URL=' .env.$(ENV) > .env.$(ENV).tmp || true; \
	echo "BACKEND_URL=$$BACKEND_URL" >> .env.$(ENV).tmp; \
	mv .env.$(ENV).tmp .env.$(ENV)
	@echo "Step 2/2: Running E2E tests against remote FE and remote BE..."
	@KAFKA_LOGGING_ENABLED=false ENV=$(ENV) PYTHONPATH=$(shell pwd) $(PYTHON) -m pytest -v tests/e2e/ $(INTERACTIVE_LOGIN_ARGS) --customer-id "$(E2E_CUSTOMER_ID)" || \
		(echo "Tests failed!"; exit 1)
	@echo ""
	@echo "========================================"
	@echo "Remote FE to Remote BE Test Complete! ✓"
	@echo "========================================"
	



load-tests-dev:
	@echo $@
	$(eval BACKEND_URL := $(shell grep -E '^BACKEND_URL=' .env.dev | cut -d'=' -f2- | tr -d '"' | sed 's:/*$$::'))
	@ENV=dev PYTHONPATH=$(shell pwd) locust -f tests/load_test/load_test.py --web-host 0.0.0.0 --host $(BACKEND_URL) -u 10 -r 1 --run-time 3m

# ---- config ----
TF      ?= terraform
TF_DIR  ?= scripts/terraform/azure
ENV     ?= dev
TFVARS  ?= environments/$(ENV).tfvars
AZ_SUBSCRIPTION_ID ?= $(shell az account show --query id -o tsv 2>/dev/null)
PURGE_LOCATION ?= SwitzerlandNorth
ifdef USERPROFILE # if the system is Windows
KUBE_HOME := $(subst \,/,$(USERPROFILE))
KUBECONFIG ?= $(KUBE_HOME)/.kube/config
else # else (the system is not Windows)
KUBECONFIG ?= $(HOME)/.kube/config
endif
DASHBOARD_CHART_VERSION = 7.14.0
# GitHub Pages index.yaml is currently unavailable; use gh-pages raw URL.
DASHBOARD_CHART_REPO ?= https://raw.githubusercontent.com/kubernetes/dashboard/gh-pages/

# ---- phony targets ----
.PHONY: help login set-sub init workspace plan apply destroy output fmt validate clean

help:
	@echo "Usage:"
	@echo "  make login                 # az login"
	@echo "  make set-subscription               # set Azure subscription (needs AZ_SUBSCRIPTION_ID)"
	@echo "  make az-register-providers # register required resource providers on the subscription"
	@echo "  make init                  # terraform init"
	@echo "  make workspace ENV=dev     # select/create workspace"
	@echo "  make plan ENV=dev          # plan with environments/dev.tfvars"
	@echo "  make apply ENV=dev         # apply with environments/dev.tfvars"
	@echo "  make destroy ENV=dev       # destroy with environments/dev.tfvars"
	@echo "  make terraform-destroy-purge ENV=dev   # destroy + purge soft-deletes"
	@echo "  make output                # show outputs"
	@echo "  make kubeconfig ENV=dev    # write kubeconfig file from TF output"
	@echo "  make k8s-create-namespace-dev   # create K8s namespace (dev)"
	@echo "  make k8s-create-namespace-prod  # create K8s namespace (prod)"
	@echo "  make k8s-create-secrets-dev     # create K8s secrets from .env (dev)"
	@echo "  make k8s-create-secrets-prod    # create K8s secrets from .env (prod)"
	@echo "  make helm-install-dev      # install Helm chart to K8s (dev)"
	@echo "  make helm-install-prod     # install Helm chart to K8s (prod)"
	@echo "  make helm-upgrade-dev      # upgrade Helm release (dev)"
	@echo "  make helm-upgrade-prod     # upgrade Helm release (prod)"
	@echo "  make helm-uninstall-dev    # uninstall Helm release (dev)"
	@echo "  make helm-uninstall-prod   # uninstall Helm release (prod)"
	@echo "  make fmt validate          # housekeeping"
	@echo "  make clean                 # remove local tf state/cache"
	@echo "\nE2E Testing (Local FE + Local BE):"
	@echo "  make e2e-local2local ENV=dev E2E_CUSTOMER_ID=bnf  # Human-assisted login and E2E test"
	@echo "  make setup-fe-local        # Setup frontend for E2E testing"
	@echo "  make setup-be-local        # Setup backend for E2E testing"
	@echo "  make stop-fe-local         # Stop frontend development server"
	@echo "\nE2E Testing (Local FE + Remote BE on AKS):"
	@echo "  make e2e-local2remote ENV=dev         # Complete: setup IP + deploy + test (ONE COMMAND)"
	@echo "  make terraform-deploy-dev             # Full deploy: terraform + build + push + helm"
	@echo "  make terraform-deploy-prod            # Full deploy for production"
	@echo "  make get-aks-external-ip ENV=dev      # Get AKS cluster external IP"
	@echo "  make setup-fe-remote ENV=dev          # Setup FE to connect to remote BE"
	@echo "\nE2E Testing (Remote FE + Remote BE on AKS):"
	@echo "  make e2e-remote2remote ENV=dev FRONTEND_URL=<url>   # Deploy BE + run tests"
	@echo "\nKubernetes Dashboard:"
	@echo "  make helm-dashboard-install     # install/upgrade dashboard"
	@echo "  make helm-dashboard-status      # show dashboard release status"
	@echo "  make helm-dashboard-port        # port-forward 8443->443"
	@echo "  make helm-dashboard-uninstall   # uninstall dashboard"
	@echo "  make get-aks-credentials # configures the local kubectl to connect to the AKS cluster"
	@echo "\nDev AKS cluster power (dev only, refuses prod):"
	@echo "  make aks-status-dev     # show whether the dev cluster is running"
	@echo "  make aks-stop-dev       # stop the dev cluster (releases node VMs)"
	@echo "  make aks-start-dev      # start it, wait for pods, check LoadBalancer IP and APIM"
	@echo "\nSelf-hosted Langfuse (prod cluster, see README → Langfuse):"
	@echo "  make langfuse-secrets-prod        # create/update Kubernetes secrets"
	@echo "  make langfuse-clickhouse-prod     # deploy single-node ClickHouse"
	@echo "  make langfuse-install-prod LANGFUSE_AZURE_AD_CLIENT_ID=...  # install/upgrade Langfuse"
	@echo "  make langfuse-backups-prod        # install nightly backup CronJobs"
	@echo "  make langfuse-backup-now-prod     # run both backups now"
	@echo "  make langfuse-list-backups-prod   # list backups in Blob"
	@echo "  make langfuse-restore-test-prod CLICKHOUSE_BACKUP=... POSTGRES_BACKUP=...  # restore test, live data untouched"
	@echo "  make langfuse-port-forward-prod   # open the UI at http://localhost:3000"
	@echo "  make langfuse-status-prod         # pods, disks, backup jobs"
	@echo "\nGlobal workspace (never destroy):"
	@echo "  make terraform-plan-global   # plan shared Storage & ACR"
	@echo "  make terraform-apply-global  # apply shared Storage & ACR"
	@echo "  make terraform-output-global # outputs for global"
	@echo "  make write-output-to-env-dev # writes the output to the .env.dev file"
	@echo "  make write-output-to-env-prod # writes the output to the .env.prod file"
	@echo "  make write-output-to-env # writes the output to the .env file"

az-login:
	az login

az-set-subscription:
	@if [ -n "$(AZ_SUBSCRIPTION_ID)" ]; then \
		echo "Setting subscription to $(AZ_SUBSCRIPTION_ID)"; \
		az account set --subscription "$(AZ_SUBSCRIPTION_ID)"; \
	else \
		echo "AZ_SUBSCRIPTION_ID not set; skipping az account set"; \
	fi

az-get-tenant-id:
	@az account show --query tenantId -o tsv

# Resource providers used by the terraform modules; required once per subscription.
AZ_REQUIRED_PROVIDERS := Microsoft.Resources Microsoft.Storage Microsoft.ContainerRegistry \
	Microsoft.KeyVault Microsoft.ContainerService Microsoft.CognitiveServices \
	Microsoft.Search Microsoft.ApiManagement Microsoft.Network Microsoft.Authorization \
	Microsoft.DBforPostgreSQL

az-register-providers:
	@echo "Registering required resource providers on the current subscription..."
	@for provider in $(AZ_REQUIRED_PROVIDERS); do \
		state=$$(az provider show -n $$provider --query registrationState -o tsv 2>/dev/null); \
		if [ "$$state" = "Registered" ]; then \
			echo "$$provider already registered"; \
		else \
			echo "Registering $$provider..."; \
			az provider register -n $$provider --wait; \
		fi; \
	done
	@echo "All required resource providers are registered."

terraform-init:
	$(TF) -chdir=$(TF_DIR) init -upgrade

terraform-workspace:
	@$(TF) -chdir=$(TF_DIR) workspace select $(ENV) >/dev/null 2>&1 || \
	$(TF) -chdir=$(TF_DIR) workspace new $(ENV)

terraform-workspace-dev:
	@$(MAKE) terraform-workspace ENV=dev

terraform-workspace-prod:
	@$(MAKE) terraform-workspace ENV=prod

terraform-workspace-global:
	@$(MAKE) terraform-workspace ENV=global

terraform-require-tfvars:
	@test -f "$(TF_DIR)/$(TFVARS)" || (echo "ERROR: missing $(TF_DIR)/$(TFVARS)"; exit 1)

terraform-plan: terraform-require-tfvars terraform-workspace
	@ENV=$(ENV); \
	IMAGE_TAG="$(VERSION)-$${ENV}"; \
	$(TF) -chdir=$(TF_DIR) plan -var-file=$(TFVARS) -var="image_tag_override=$${IMAGE_TAG}" -out=$(ENV).plan

terraform-plan-dev:
	@$(MAKE) terraform-plan ENV=dev

terraform-plan-prod:
	@$(MAKE) terraform-plan ENV=prod

terraform-plan-global:
	@$(MAKE) terraform-plan ENV=global

terraform-apply-target: terraform-require-tfvars terraform-workspace
	@ENV=$(ENV); \
	IMAGE_TAG="$(VERSION)-$${ENV}"; \
	if [ -z "$(TARGET)" ]; then \
		echo "ERROR: TARGET not set (e.g., TARGET=module.api_management)"; \
		exit 1; \
	fi; \
	$(TF) -chdir=$(TF_DIR) apply -auto-approve -var-file=$(TFVARS) -var="image_tag_override=$${IMAGE_TAG}" -target=$(TARGET)

terraform-apply: 
	@test -f "${TF_DIR}/${ENV}.plan" || { echo "No plan at ${TF_DIR}/${ENV}.plan. Run 'make terraform-plan-${ENV}' first."; exit 1; }
	$(TF) -chdir=$(TF_DIR) apply -auto-approve ${ENV}.plan

terraform-apply-dev:
	@$(MAKE) terraform-apply ENV=dev

terraform-apply-prod:
	@$(MAKE) terraform-apply ENV=prod

terraform-apply-global:
	@$(MAKE) terraform-apply ENV=global

terraform-destroy: terraform-require-tfvars terraform-workspace
	$(TF) -chdir=$(TF_DIR) destroy -auto-approve -var-file=$(TFVARS)
	@TFVARS_FILE=$(TF_DIR)/$(TFVARS); \
	if [ ! -f "$$TFVARS_FILE" ]; then \
		echo "ERROR: $$TFVARS_FILE not found." >&2; \
		exit 1; \
	fi; \
	if [ -z "$(AZ_SUBSCRIPTION_ID)" ]; then \
		echo "ERROR: AZ_SUBSCRIPTION_ID is not set and az account show failed." >&2; \
		exit 1; \
	fi; \
	APIM_NAME=$$(awk -F'=' '/^apim_name/{gsub(/"/,"",$$2); gsub(/[[:space:]]+/,"",$$2); print $$2}' "$$TFVARS_FILE"); \
	OPENAI_NAME=$$(awk -F'=' '/^cognitive_model_account_name/{gsub(/"/,"",$$2); gsub(/[[:space:]]+/,"",$$2); print $$2}' "$$TFVARS_FILE"); \
	LOCATION="$(PURGE_LOCATION)"; \
	if [ -z "$$APIM_NAME" ] && [ -z "$$OPENAI_NAME" ]; then \
		echo "No apim_name or cognitive_model_account_name found in $$TFVARS_FILE; skipping purge."; \
		exit 0; \
	fi; \
	if [ -n "$$APIM_NAME" ]; then \
		echo "Checking deleted APIM services for $$APIM_NAME..."; \
		APIM_DELETED=$$(az rest --method get --url "https://management.azure.com/subscriptions/$(AZ_SUBSCRIPTION_ID)/providers/Microsoft.ApiManagement/deletedservices?api-version=2022-08-01" --query "value[?name=='$$APIM_NAME'].name" -o tsv 2>/dev/null); \
		if [ -n "$$APIM_DELETED" ]; then \
			echo "Purging APIM $$APIM_NAME..."; \
			az rest --method post --url "https://management.azure.com/subscriptions/$(AZ_SUBSCRIPTION_ID)/providers/Microsoft.ApiManagement/deletedservices/$$APIM_NAME/purge?api-version=2022-08-01"; \
		else \
			echo "No soft-deleted APIM named $$APIM_NAME found."; \
		fi; \
	fi; \
	if [ -n "$$OPENAI_NAME" ]; then \
		echo "Checking deleted OpenAI accounts for $$OPENAI_NAME in $$LOCATION..."; \
		OPENAI_DELETED=$$(az rest --method get --url "https://management.azure.com/subscriptions/$(AZ_SUBSCRIPTION_ID)/providers/Microsoft.CognitiveServices/locations/$$LOCATION/deletedAccounts?api-version=2023-05-01" --query "value[?name=='$$OPENAI_NAME'].name" -o tsv 2>/dev/null); \
		if [ -n "$$OPENAI_DELETED" ]; then \
			echo "Purging OpenAI account $$OPENAI_NAME..."; \
			az rest --method post --url "https://management.azure.com/subscriptions/$(AZ_SUBSCRIPTION_ID)/providers/Microsoft.CognitiveServices/locations/$$LOCATION/deletedAccounts/$$OPENAI_NAME/purge?api-version=2023-05-01"; \
		else \
			echo "No soft-deleted OpenAI account named $$OPENAI_NAME found."; \
		fi; \
	fi

terraform-destroy-dev:
	@$(MAKE) terraform-destroy ENV=dev PURGE_LOCATION=SwitzerlandNorth

terraform-destroy-prod:
	@$(MAKE) terraform-destroy ENV=prod PURGE_LOCATION=SwitzerlandNorth

# Explicitly no 'destroy-global' target; protect global workspace
terraform-destroy-global:
	@echo "ERROR: The global workspace must never be destroyed. Aborting." && exit 1


terraform-output:
	@$(TF) -chdir=$(TF_DIR) workspace select $(ENV) >/dev/null 2>&1 || \
	  { echo "Workspace '$(ENV)' not found. Run plan/apply first."; exit 1; }
	@mkdir -p $(TF_DIR)/outputs
	@$(TF) -chdir=$(TF_DIR) output -json | jq -r 'to_entries[] | "\(.key)=\(.value.value)"' | tee $(TF_DIR)/outputs/$(ENV).output
	@echo "Wrote outputs to $(TF_DIR)/outputs/$(ENV).output"

terraform-output-var:
	@$(TF) -chdir=$(TF_DIR) workspace select $(ENV) >/dev/null 2>&1 || \
	  { echo "Workspace '$(ENV)' not found. Run plan/apply first."; exit 1; }
	@$(TF) -chdir=$(TF_DIR) output -json | jq -r '.${VAR}.value'

terraform-output-dev:  
	@$(MAKE) terraform-output ENV=dev

terraform-output-prod: 
	@$(MAKE) terraform-output ENV=prod

terraform-output-global:
	@$(MAKE) terraform-output ENV=global

terraform-fmt:
	$(TF) -chdir=$(TF_DIR) fmt -recursive

terraform-validate:
	$(TF) -chdir=$(TF_DIR) validate

kubeconfig:
	@$(TF) -chdir=$(TF_DIR) workspace select $(ENV) >/dev/null 2>&1 || \
	  { echo "Workspace '$(ENV)' not found. Run plan/apply first."; exit 1; }
	@mkdir -p $(TF_DIR)/outputs
	@$(TF) -chdir=$(TF_DIR) output -raw kube_config_raw > $(TF_DIR)/outputs/$(ENV).kubeconfig
	@echo "Wrote kubeconfig to $(TF_DIR)/outputs/$(ENV).kubeconfig"

kubeconfig-dev:
	@$(MAKE) kubeconfig ENV=dev

kubeconfig-prod:
	@$(MAKE) kubeconfig ENV=prod


write-output-to-env:
	  $(PYTHON) scripts/terraform/azure/scripts/update_output_to_env.py -e $(ENV)

write-output-to-env-dev:
	@$(MAKE) write-output-to-env ENV=dev

write-output-to-env-prod:
	@$(MAKE) write-output-to-env ENV=prod

write-secrets-to-container-file:
	@PYTHONPATH=$(shell pwd) python scripts/terraform/azure/scripts/push_secrets_to_container.py -f "$(FILES)"

write-secrets-to-container-dev:
	@$(MAKE) write-secrets-to-container-file FILES=".env.dev,scripts/terraform/azure/outputs/dev.output" 

write-secrets-to-container-prod:
	@$(MAKE) write-secrets-to-container-file FILES=".env.prod,scripts/terraform/azure/outputs/prod.output"	

write-secrets-to-container-global:
	@$(MAKE) write-secrets-to-container-file FILES="scripts/terraform/azure/outputs/global.output" 

# ---- Helm deployment targets ----
.PHONY: helm-install
helm-install:
	@ENV=$(ENV); \
	test -f ./.env.$${ENV} || { echo "ERROR: missing .env.$${ENV} at repo root"; exit 1; }; \
	. ./.env.$${ENV}; \
	KUBECONFIG_FILE=$(TF_DIR)/outputs/$${ENV}.kubeconfig; \
	test -f "$${KUBECONFIG_FILE}" || { echo "ERROR: kubeconfig not found at $${KUBECONFIG_FILE}. Run 'make kubeconfig-$${ENV}' first."; exit 1; }; \
	REGISTRY_CLIENT_ID="$$( $(TF) -chdir=$(TF_DIR) output -raw CUSTOMER_REGISTRY_IDENTITY_CLIENT_ID 2>/dev/null )"; \
	REGISTRY_ACCOUNT_URL="$$( $(TF) -chdir=$(TF_DIR) output -raw AZURE_CUSTOMER_REGISTRY_ACCOUNT_URL 2>/dev/null )"; \
	test -n "$${REGISTRY_CLIENT_ID}" || { echo "ERROR: customer registry identity output not found"; exit 1; }; \
	test -n "$${REGISTRY_ACCOUNT_URL}" || { echo "ERROR: customer registry account URL output not found"; exit 1; }; \
	IMAGE_REPO="$${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER}/dsl-bot-backend-api"; \
	IMAGE_TAG="$(VERSION)-$${ENV}"; \
	echo "Installing Helm chart for environment: $${ENV}"; \
	echo "Using image: $${IMAGE_REPO}:$${IMAGE_TAG}"; \
	KUBECONFIG="$${KUBECONFIG_FILE}" helm install dsl-bot-backend-$${ENV} ./scripts/helm \
		--values ./scripts/helm/values-$${ENV}.yaml \
		--set api.image.repository="$${IMAGE_REPO}" \
		--set api.image.tag="$${IMAGE_TAG}" \
		--set-string workloadIdentity.clientId="$${REGISTRY_CLIENT_ID}" \
		--set-string customerRegistry.accountUrl="$${REGISTRY_ACCOUNT_URL}" \
		--set kafkaConsumer.image.repository="$${IMAGE_REPO}" \
		--set kafkaConsumer.image.tag="$${IMAGE_TAG}" \
		--create-namespace \
		--namespace dsl-bot-$${ENV}

.PHONY: k8s-create-namespace
k8s-create-namespace:
	@ENV=$(ENV); \
	KUBECONFIG_FILE=$(TF_DIR)/outputs/$${ENV}.kubeconfig; \
	test -f "$${KUBECONFIG_FILE}" || { echo "ERROR: kubeconfig not found at $${KUBECONFIG_FILE}. Run 'make kubeconfig-$${ENV}' first."; exit 1; }; \
	echo "Creating namespace for environment: $${ENV}"; \
	KUBECONFIG="$${KUBECONFIG_FILE}" kubectl create namespace dsl-bot-$${ENV}

.PHONY: k8s-create-namespace-dev
k8s-create-namespace-dev:
	@$(MAKE) k8s-create-namespace ENV=dev

.PHONY: k8s-create-namespace-prod
k8s-create-namespace-prod:
	@$(MAKE) k8s-create-namespace ENV=prod

.PHONY: k8s-create-secrets
k8s-create-secrets:
	@ENV=$(ENV); \
	test -f ./.env.$${ENV} || { echo "ERROR: missing .env.$${ENV} at repo root"; exit 1; }; \
	KUBECONFIG_FILE=$(TF_DIR)/outputs/$${ENV}.kubeconfig; \
	test -f "$${KUBECONFIG_FILE}" || { echo "ERROR: kubeconfig not found at $${KUBECONFIG_FILE}. Run 'make kubeconfig-$${ENV}' first."; exit 1; }; \
	echo "Applying secrets for environment: $${ENV}"; \
	KUBECONFIG="$${KUBECONFIG_FILE}" kubectl create secret generic dsl-bot-backend-$${ENV}-secrets \
		--from-env-file=.env.$${ENV} \
		--namespace=dsl-bot-$${ENV} \
		--dry-run=client -o yaml | \
	KUBECONFIG="$${KUBECONFIG_FILE}" kubectl apply -f -

.PHONY: k8s-create-secrets-dev
k8s-create-secrets-dev:
	@$(MAKE) k8s-create-secrets ENV=dev

.PHONY: k8s-create-secrets-prod
k8s-create-secrets-prod:
	@$(MAKE) k8s-create-secrets ENV=prod

.PHONY: helm-install-dev
helm-install-dev:
	@$(MAKE) helm-install ENV=dev

.PHONY: helm-install-prod
helm-install-prod:
	@$(MAKE) helm-install ENV=prod

.PHONY: helm-upgrade
helm-upgrade:
	@ENV=$(ENV); \
	test -f ./.env.$${ENV} || { echo "ERROR: missing .env.$${ENV} at repo root"; exit 1; }; \
	. ./.env.$${ENV}; \
	KUBECONFIG_FILE=$(TF_DIR)/outputs/$${ENV}.kubeconfig; \
	test -f "$${KUBECONFIG_FILE}" || { echo "ERROR: kubeconfig not found at $${KUBECONFIG_FILE}. Run 'make kubeconfig-$${ENV}' first."; exit 1; }; \
	REGISTRY_CLIENT_ID="$$( $(TF) -chdir=$(TF_DIR) output -raw CUSTOMER_REGISTRY_IDENTITY_CLIENT_ID 2>/dev/null )"; \
	REGISTRY_ACCOUNT_URL="$$( $(TF) -chdir=$(TF_DIR) output -raw AZURE_CUSTOMER_REGISTRY_ACCOUNT_URL 2>/dev/null )"; \
	test -n "$${REGISTRY_CLIENT_ID}" || { echo "ERROR: customer registry identity output not found"; exit 1; }; \
	test -n "$${REGISTRY_ACCOUNT_URL}" || { echo "ERROR: customer registry account URL output not found"; exit 1; }; \
	APIM_IP="$$( $(TF) -chdir=$(TF_DIR) output -json apim_public_ip_addresses 2>/dev/null | jq -r '.[0] // empty' )"; \
	if [ -z "$${APIM_IP}" ]; then \
		echo "ERROR: APIM public IP not found. Run 'make terraform-output-$${ENV}' first."; \
		exit 1; \
	fi; \
	IMAGE_REPO="$${AZURE_CONTAINER_REGISTRY_LOGIN_SERVER}/dsl-bot-backend-api"; \
	IMAGE_TAG="$(VERSION)-$${ENV}"; \
	echo "Upgrading Helm release for environment: $${ENV}"; \
	echo "Using image: $${IMAGE_REPO}:$${IMAGE_TAG}"; \
	echo "Allowing APIM IP: $${APIM_IP}/32"; \
	echo "Syncing Kubernetes secret from .env.$${ENV} ..."; \
	KUBECONFIG="$${KUBECONFIG_FILE}" kubectl create secret generic dsl-bot-backend-$${ENV}-secrets \
		--from-env-file=.env.$${ENV} \
		--namespace dsl-bot-$${ENV} \
		--dry-run=client -o yaml | \
	KUBECONFIG="$${KUBECONFIG_FILE}" kubectl apply -f -; \
	KUBECONFIG="$${KUBECONFIG_FILE}" helm upgrade dsl-bot-backend-$${ENV} ./scripts/helm \
		--values ./scripts/helm/values-$${ENV}.yaml \
		--set api.image.repository="$${IMAGE_REPO}" \
		--set api.image.tag="$${IMAGE_TAG}" \
		--set api.service.loadBalancerSourceRanges[0]="$${APIM_IP}/32" \
		--set-string workloadIdentity.clientId="$${REGISTRY_CLIENT_ID}" \
		--set-string customerRegistry.accountUrl="$${REGISTRY_ACCOUNT_URL}" \
		--set kafkaConsumer.image.repository="$${IMAGE_REPO}" \
		--set kafkaConsumer.image.tag="$${IMAGE_TAG}" \
		--namespace dsl-bot-$${ENV} \
		--wait \
		--timeout 5m; \
	echo "Forcing rolling restart of deployments..."; \
	KUBECONFIG="$${KUBECONFIG_FILE}" kubectl rollout restart deployment/dsl-bot-backend-$${ENV}-api -n dsl-bot-$${ENV}; \
	KUBECONFIG="$${KUBECONFIG_FILE}" kubectl rollout restart deployment/dsl-bot-backend-$${ENV}-kafka-consumer -n dsl-bot-$${ENV}; \
	echo "Waiting for rollout to complete..."; \
	KUBECONFIG="$${KUBECONFIG_FILE}" kubectl rollout status deployment/dsl-bot-backend-$${ENV}-api -n dsl-bot-$${ENV} --timeout=5m; \
	KUBECONFIG="$${KUBECONFIG_FILE}" kubectl rollout status deployment/dsl-bot-backend-$${ENV}-kafka-consumer -n dsl-bot-$${ENV} --timeout=5m; \
	echo "All deployments ready!"

.PHONY: helm-upgrade-dev
helm-upgrade-dev:
	@$(MAKE) helm-upgrade ENV=dev

.PHONY: helm-upgrade-prod
helm-upgrade-prod:
	@$(MAKE) helm-upgrade ENV=prod

.PHONY: helm-uninstall
helm-uninstall:
	@ENV=$(ENV); \
	KUBECONFIG_FILE=$(TF_DIR)/outputs/$${ENV}.kubeconfig; \
	test -f "$${KUBECONFIG_FILE}" || { echo "ERROR: kubeconfig not found at $${KUBECONFIG_FILE}. Run 'make kubeconfig-$${ENV}' first."; exit 1; }; \
	echo "Uninstalling Helm release for environment: $${ENV}"; \
	KUBECONFIG="$${KUBECONFIG_FILE}" helm uninstall dsl-bot-backend-$${ENV} \
		--namespace dsl-bot-$${ENV}

.PHONY: helm-uninstall-dev
helm-uninstall-dev:
	@$(MAKE) helm-uninstall ENV=dev

.PHONY: helm-uninstall-prod
helm-uninstall-prod:
	@$(MAKE) helm-uninstall ENV=prod


# ---- Kubernetes Dashboard ----
.PHONY: helm-dashboard-install helm-dashboard-status helm-dashboard-port helm-dashboard-uninstall get-aks-credentials

helm-dashboard-install:
	@echo $@
	KUBECONFIG="$(KUBECONFIG)" helm upgrade --install kubernetes-dashboard kubernetes-dashboard \
	  --repo $(DASHBOARD_CHART_REPO) \
	  --namespace kubernetes-dashboard --create-namespace \
	  --version $(DASHBOARD_CHART_VERSION) \
	  --set metricsScraper.enabled=true \
	  --wait

helm-dashboard-status:
	@echo $@
	KUBECONFIG="$(KUBECONFIG)" helm status kubernetes-dashboard -n kubernetes-dashboard || true

helm-dashboard-port:
	@echo $@
	KUBECONFIG="$(KUBECONFIG)" kubectl -n kubernetes-dashboard port-forward svc/kubernetes-dashboard-kong-proxy 8443:443

create-dashboard-admin-service-account-and-cluster-role-binding:
	@echo "Creating dashboard-admin service account and cluster role binding..."
	@printf '%s\n' \
	  'apiVersion: v1' \
	  'kind: ServiceAccount' \
	  'metadata:' \
	  '  name: dashboard-admin' \
	  '  namespace: kubernetes-dashboard' \
	  '---' \
	  'apiVersion: rbac.authorization.k8s.io/v1' \
	  'kind: ClusterRoleBinding' \
	  'metadata:' \
	  '  name: dashboard-admin' \
	  'roleRef:' \
	  '  apiGroup: rbac.authorization.k8s.io' \
	  '  kind: ClusterRole' \
	  '  name: cluster-admin' \
	  'subjects:' \
	  '  - kind: ServiceAccount' \
	  '    name: dashboard-admin' \
	  '    namespace: kubernetes-dashboard' \
	  | kubectl apply -f -

helm-dashboard-uninstall:
	@echo $@
	KUBECONFIG="$(KUBECONFIG)" helm uninstall kubernetes-dashboard -n kubernetes-dashboard || true
	KUBECONFIG="$(KUBECONFIG)" kubectl delete ns kubernetes-dashboard --ignore-not-found=true

get-aks-credentials:
	@RG_NAME=$$($(MAKE) --no-print-directory terraform-output-var VAR=RESOURCE_GROUP_NAME 2>/dev/null) ; \
	AKS_NAME=$$($(MAKE) --no-print-directory terraform-output-var VAR=AKS_CLUSTER_NAME 2>/dev/null) ; \
	echo "az aks get-credentials --resource-group $$RG_NAME --name $$AKS_NAME --overwrite-existing" ; \
	az aks get-credentials --resource-group $$RG_NAME --name $$AKS_NAME --overwrite-existing


# ---- Stop/start the dev AKS cluster to cut idle cost ----
# `az aks stop` releases the node VMs and keeps the cluster configuration,
# deployments and secrets; `az aks start` restores them. Dev only: every target
# refuses to run when ENV is not dev or the cluster/resource group looks like prod.
AKS_DEV_RESOURCE_GROUP     ?= rg-db-dev-001
AKS_DEV_CLUSTER_NAME       ?= aks-db-dev-001
AKS_DEV_NAMESPACE          ?= dsl-bot-dev
AKS_START_TIMEOUT_SECONDS  ?= 900
# Set to false to only start the cluster, without the pod/IP/APIM checks (they need the dev kubeconfig and .env.dev).
AKS_START_CHECKS           ?= true

.PHONY: aks-require-dev aks-status-dev aks-stop-dev aks-start-dev aks-check-dev

aks-require-dev:
	@if [ "$(ENV)" != "dev" ]; then \
		echo "ERROR: the aks-*-dev targets only work on dev (got ENV=$(ENV)). Nothing was changed." >&2; \
		exit 1; \
	fi; \
	case "$(AKS_DEV_CLUSTER_NAME) $(AKS_DEV_RESOURCE_GROUP)" in \
		*prod*) echo "ERROR: refusing to touch '$(AKS_DEV_CLUSTER_NAME)' in '$(AKS_DEV_RESOURCE_GROUP)': it looks like prod. Nothing was changed." >&2; exit 1 ;; \
	esac; \
	command -v az >/dev/null 2>&1 || { echo "ERROR: Azure CLI (az) not found." >&2; exit 1; }

aks-status-dev: aks-require-dev
	@az aks show --resource-group "$(AKS_DEV_RESOURCE_GROUP)" --name "$(AKS_DEV_CLUSTER_NAME)" \
		--query "{cluster:name, powerState:powerState.code, provisioningState:provisioningState}" -o table

aks-stop-dev: aks-require-dev
	@POWER=$$(az aks show --resource-group "$(AKS_DEV_RESOURCE_GROUP)" --name "$(AKS_DEV_CLUSTER_NAME)" --query powerState.code -o tsv) || exit 1; \
	if [ "$$POWER" = "Stopped" ]; then \
		echo "$(AKS_DEV_CLUSTER_NAME) is already stopped."; \
	else \
		echo "Stopping $(AKS_DEV_CLUSTER_NAME) in $(AKS_DEV_RESOURCE_GROUP) (takes a few minutes)..."; \
		az aks stop --resource-group "$(AKS_DEV_RESOURCE_GROUP)" --name "$(AKS_DEV_CLUSTER_NAME)" || exit 1; \
	fi
	@$(MAKE) --no-print-directory aks-status-dev

aks-start-dev: aks-require-dev
	@POWER=$$(az aks show --resource-group "$(AKS_DEV_RESOURCE_GROUP)" --name "$(AKS_DEV_CLUSTER_NAME)" --query powerState.code -o tsv) || exit 1; \
	if [ "$$POWER" = "Running" ]; then \
		echo "$(AKS_DEV_CLUSTER_NAME) is already running."; \
	else \
		echo "Starting $(AKS_DEV_CLUSTER_NAME) in $(AKS_DEV_RESOURCE_GROUP) (takes a few minutes)..."; \
		az aks start --resource-group "$(AKS_DEV_RESOURCE_GROUP)" --name "$(AKS_DEV_CLUSTER_NAME)" || exit 1; \
	fi; \
	echo "Waiting until the cluster is Running/Succeeded..."; \
	DEADLINE=$$(( $$(date +%s) + $(AKS_START_TIMEOUT_SECONDS) )); \
	while :; do \
		STATE=$$(az aks show --resource-group "$(AKS_DEV_RESOURCE_GROUP)" --name "$(AKS_DEV_CLUSTER_NAME)" --query "[powerState.code, provisioningState]" -o tsv | tr '\n\t' '  '); \
		case "$$STATE" in "Running Succeeded"*) break ;; esac; \
		if [ $$(date +%s) -ge $$DEADLINE ]; then echo "ERROR: cluster not ready after $(AKS_START_TIMEOUT_SECONDS)s (state: $$STATE)" >&2; exit 1; fi; \
		sleep 15; \
	done
	@$(MAKE) --no-print-directory aks-status-dev
	@if [ "$(AKS_START_CHECKS)" = "true" ]; then \
		$(MAKE) --no-print-directory aks-check-dev; \
	else \
		echo "AKS_START_CHECKS=$(AKS_START_CHECKS): skipping pod, LoadBalancer IP and APIM checks."; \
	fi

# Post-start checks: pods ready, LoadBalancer IP still matches APIM, APIM reaches the backend.
aks-check-dev: aks-require-dev
	@STATE=$$(az aks show --resource-group "$(AKS_DEV_RESOURCE_GROUP)" --name "$(AKS_DEV_CLUSTER_NAME)" --query "[powerState.code, provisioningState]" -o tsv | tr '\n\t' '  ') || exit 1; \
	case "$$STATE" in \
		"Running Succeeded"*) ;; \
		*) echo "ERROR: $(AKS_DEV_CLUSTER_NAME) is not running (power/provisioning state: $$STATE). Start it with 'make aks-start-dev'." >&2; exit 1 ;; \
	esac
	@KUBECONFIG_FILE=$(TF_DIR)/outputs/dev.kubeconfig; \
	test -f "$$KUBECONFIG_FILE" || { echo "ERROR: $$KUBECONFIG_FILE not found. Run 'make kubeconfig-dev' first." >&2; exit 1; }; \
	export KUBECONFIG="$$KUBECONFIG_FILE"; \
	SERVER=$$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}'); \
	EXPECTED=$$(az aks show --resource-group "$(AKS_DEV_RESOURCE_GROUP)" --name "$(AKS_DEV_CLUSTER_NAME)" --query fqdn -o tsv); \
	case "$$SERVER" in \
		*"$$EXPECTED"*) ;; \
		*) echo "ERROR: $$KUBECONFIG_FILE points to $$SERVER, but the cluster's API server is $$EXPECTED. Refresh it with 'make terraform-workspace-dev && make kubeconfig-dev'." >&2; exit 1 ;; \
	esac; \
	echo "Waiting for nodes to be Ready..."; \
	kubectl wait --for=condition=Ready nodes --all --timeout=10m || exit 1; \
	echo "Waiting for the workload identity webhook (API pods can't be created without it)..."; \
	for i in $$(seq 1 40); do \
		[ -n "$$(kubectl get endpoints azure-wi-webhook-webhook-service -n kube-system -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null)" ] && break; \
		sleep 15; \
	done; \
	for DEPLOY in $$(kubectl get deployments -n "$(AKS_DEV_NAMESPACE)" -o name); do \
		if [ "$$(kubectl get "$$DEPLOY" -n "$(AKS_DEV_NAMESPACE)" -o jsonpath='{.status.conditions[?(@.type=="ReplicaFailure")].status}')" = "True" ]; then \
			echo "$$DEPLOY failed to create pods while the cluster was starting; restarting it."; \
			kubectl rollout restart "$$DEPLOY" -n "$(AKS_DEV_NAMESPACE)" || exit 1; \
		fi; \
	done; \
	echo "Waiting for deployments in $(AKS_DEV_NAMESPACE) to be ready..."; \
	for DEPLOY in $$(kubectl get deployments -n "$(AKS_DEV_NAMESPACE)" -o name); do \
		kubectl rollout status "$$DEPLOY" -n "$(AKS_DEV_NAMESPACE)" --timeout=10m || exit 1; \
	done; \
	echo "Backend pods are ready."
	@echo "Checking the LoadBalancer external IP against apim_backend_url..."; \
	TFVARS_FILE=$(TF_DIR)/environments/dev.tfvars; \
	CONFIGURED_URL=$$(sed -n 's/^apim_backend_url[[:space:]]*=[[:space:]]*"\(.*\)".*/\1/p' "$$TFVARS_FILE" 2>/dev/null | tail -1); \
	CURRENT_IP=""; \
	for i in $$(seq 1 20); do \
		CURRENT_IP=$$($(MAKE) --no-print-directory get-aks-external-ip ENV=dev 2>/dev/null) && [ -n "$$CURRENT_IP" ] && break; \
		sleep 15; \
	done; \
	if [ -z "$$CURRENT_IP" ]; then \
		echo "ERROR: the LoadBalancer has no external IP yet. Check: KUBECONFIG=$(TF_DIR)/outputs/dev.kubeconfig kubectl get svc -n $(AKS_DEV_NAMESPACE)" >&2; \
		exit 1; \
	fi; \
	CURRENT_URL="http://$$CURRENT_IP:8000"; \
	if [ -z "$$CONFIGURED_URL" ]; then \
		echo "WARNING: apim_backend_url not found in $$TFVARS_FILE; cannot compare. Current backend URL: $$CURRENT_URL"; \
	elif [ "$$CONFIGURED_URL" != "$$CURRENT_URL" ]; then \
		echo "WARNING: the LoadBalancer IP changed ($$CONFIGURED_URL -> $$CURRENT_URL). APIM still points to the old IP."; \
		$(MAKE) --no-print-directory update-apim-backend-url ENV=dev || exit 1; \
		echo "Updated apim_backend_url in $$TFVARS_FILE. To apply it to APIM, run:"; \
		echo "  make terraform-workspace-dev"; \
		echo "  make terraform-plan-dev     # review: only the APIM backend URL should change"; \
		echo "  make terraform-apply-dev"; \
		echo "Then check again with: make aks-check-dev"; \
		exit 0; \
	else \
		echo "LoadBalancer IP unchanged ($$CURRENT_URL); APIM needs no update."; \
	fi; \
	BACKEND_URL=$$(grep -E '^BACKEND_URL=' .env.dev 2>/dev/null | cut -d'=' -f2- | tr -d '"' | sed 's:/*$$::'); \
	case "$$BACKEND_URL" in \
		""|*localhost*|*127.0.0.1*) echo "BACKEND_URL in .env.dev is not the APIM URL; skipping the APIM health check."; exit 0 ;; \
	esac; \
	echo "Calling $$BACKEND_URL/health through APIM..."; \
	for i in $$(seq 1 10); do \
		if curl -fsS --max-time 20 "$$BACKEND_URL/health"; then echo; echo "Dev backend is reachable through APIM."; exit 0; fi; \
		sleep 15; \
	done; \
	echo "ERROR: $$BACKEND_URL/health did not answer. Check the API pods and APIM." >&2; \
	exit 1


# ---- Self-hosted Langfuse on the prod cluster (DSLBOT-62) ----
# Not exposed outside the cluster: open it with `make langfuse-port-forward-prod`.
# Azure resources (Postgres, storage, node pool) come from Terraform (the `langfuse` block in prod.tfvars).
LANGFUSE_NAMESPACE          ?= langfuse
LANGFUSE_CHART_REPO         ?= https://langfuse.github.io/langfuse-k8s
LANGFUSE_CHART_VERSION      ?= 2.4.0
LANGFUSE_AZURE_AD_CLIENT_ID ?=
LANGFUSE_PORT               ?= 3000
LANGFUSE_KUBECONFIG         := $(TF_DIR)/outputs/prod.kubeconfig
LANGFUSE_TF_OUT              = $(TF) -chdir=$(TF_DIR) output -raw

.PHONY: langfuse-require-prod langfuse-secrets-prod langfuse-clickhouse-prod langfuse-install-prod \
	langfuse-backups-prod langfuse-backup-now-prod langfuse-list-backups-prod langfuse-restore-test-prod \
	langfuse-port-forward-prod langfuse-status-prod

langfuse-require-prod:
	@test -f "$(LANGFUSE_KUBECONFIG)" || { echo "ERROR: $(LANGFUSE_KUBECONFIG) not found. Run 'make kubeconfig-prod' first." >&2; exit 1; }
	@$(TF) -chdir=$(TF_DIR) workspace select prod >/dev/null 2>&1 || { echo "ERROR: Terraform workspace 'prod' not found." >&2; exit 1; }
	@test -n "$$($(LANGFUSE_TF_OUT) langfuse_postgres_host 2>/dev/null)" || \
		{ echo "ERROR: no Langfuse Terraform outputs. Add the langfuse block to prod.tfvars (see prod.tfvars.example), then make terraform-plan-prod / terraform-apply-prod." >&2; exit 1; }

# Creates/updates Secret langfuse-secrets and ConfigMap langfuse-azure. First run needs
# LANGFUSE_AZURE_AD_CLIENT_SECRET in the environment (the Entra app's client secret value).
langfuse-secrets-prod: langfuse-require-prod
	@KUBECONFIG="$(LANGFUSE_KUBECONFIG)" NAMESPACE="$(LANGFUSE_NAMESPACE)" \
	POSTGRES_HOST="$$($(LANGFUSE_TF_OUT) langfuse_postgres_host)" \
	POSTGRES_USER="$$($(LANGFUSE_TF_OUT) langfuse_postgres_user)" \
	POSTGRES_DATABASE="$$($(LANGFUSE_TF_OUT) langfuse_postgres_database)" \
	POSTGRES_PASSWORD="$$($(LANGFUSE_TF_OUT) langfuse_postgres_password)" \
	STORAGE_ACCOUNT_NAME="$$($(LANGFUSE_TF_OUT) langfuse_storage_account_name)" \
	STORAGE_ACCOUNT_KEY="$$($(LANGFUSE_TF_OUT) langfuse_storage_account_key)" \
	BACKUP_CONTAINER="$$($(LANGFUSE_TF_OUT) langfuse_backup_container)" \
	./scripts/langfuse/create-secrets.sh

langfuse-clickhouse-prod: langfuse-require-prod
	@export KUBECONFIG="$(LANGFUSE_KUBECONFIG)"; \
	kubectl apply -f scripts/langfuse/clickhouse.yaml && \
	kubectl rollout status statefulset/langfuse-clickhouse -n $(LANGFUSE_NAMESPACE) --timeout=10m

langfuse-install-prod: langfuse-require-prod
	@test -n "$(LANGFUSE_AZURE_AD_CLIENT_ID)" || { echo "ERROR: set LANGFUSE_AZURE_AD_CLIENT_ID (Entra app's Application (client) ID)." >&2; exit 1; }
	@TENANT_ID=$$(az account show --query tenantId -o tsv) || exit 1; \
	STORAGE_ACCOUNT_NAME="$$($(LANGFUSE_TF_OUT) langfuse_storage_account_name)"; \
	POSTGRES_HOST="$$($(LANGFUSE_TF_OUT) langfuse_postgres_host)"; \
	echo "Installing Langfuse chart $(LANGFUSE_CHART_VERSION) into namespace $(LANGFUSE_NAMESPACE)..."; \
	KUBECONFIG="$(LANGFUSE_KUBECONFIG)" helm upgrade --install langfuse langfuse \
		--repo $(LANGFUSE_CHART_REPO) --version $(LANGFUSE_CHART_VERSION) \
		--namespace $(LANGFUSE_NAMESPACE) \
		--values scripts/langfuse/values-prod.yaml \
		--set-string postgresql.host="$$POSTGRES_HOST" \
		--set-string s3.accessKeyId.value="$$STORAGE_ACCOUNT_NAME" \
		--set-string s3.endpoint="https://$$STORAGE_ACCOUNT_NAME.blob.core.windows.net" \
		--set-string langfuse.auth.providers.azureAd.clientId="$(LANGFUSE_AZURE_AD_CLIENT_ID)" \
		--set-string langfuse.auth.providers.azureAd.tenantId="$$TENANT_ID" \
		--wait --timeout 15m

langfuse-backups-prod: langfuse-require-prod
	@KUBECONFIG="$(LANGFUSE_KUBECONFIG)" kubectl apply -f scripts/langfuse/backup-cronjobs.yaml

# Runs both backup CronJobs now and waits for them.
langfuse-backup-now-prod: langfuse-require-prod
	@export KUBECONFIG="$(LANGFUSE_KUBECONFIG)"; TS=$$(date -u +%Y%m%d%H%M); \
	for J in clickhouse postgres; do \
		kubectl create job "langfuse-$$J-backup-manual-$$TS" --from=cronjob/langfuse-$$J-backup -n $(LANGFUSE_NAMESPACE) || exit 1; \
	done; \
	for J in clickhouse postgres; do \
		kubectl wait --for=condition=complete "job/langfuse-$$J-backup-manual-$$TS" -n $(LANGFUSE_NAMESPACE) --timeout=30m || { kubectl logs "job/langfuse-$$J-backup-manual-$$TS" -n $(LANGFUSE_NAMESPACE) --all-containers; exit 1; }; \
		kubectl logs "job/langfuse-$$J-backup-manual-$$TS" -n $(LANGFUSE_NAMESPACE) --all-containers; \
	done

langfuse-list-backups-prod: langfuse-require-prod
	@az storage blob list --only-show-errors \
		--account-name "$$($(LANGFUSE_TF_OUT) langfuse_storage_account_name)" \
		--account-key "$$($(LANGFUSE_TF_OUT) langfuse_storage_account_key)" \
		--container-name "$$($(LANGFUSE_TF_OUT) langfuse_backup_container)" \
		--query "[?ends_with(name, '.dump') || ends_with(name, '.backup')].{name:name, created:properties.creationTime}" -o table

# Restores a backup into separate test databases, compares row counts, drops them. Live data is not touched.
# make langfuse-restore-test-prod CLICKHOUSE_BACKUP=clickhouse/2026-12-11T0100 POSTGRES_BACKUP=postgres/2026-12-11T0130.dump
langfuse-restore-test-prod: langfuse-require-prod
	@{ test -n "$(CLICKHOUSE_BACKUP)" && test -n "$(POSTGRES_BACKUP)"; } || { echo "ERROR: set CLICKHOUSE_BACKUP and POSTGRES_BACKUP (see make langfuse-list-backups-prod)." >&2; exit 1; }
	@export KUBECONFIG="$(LANGFUSE_KUBECONFIG)"; JOB=langfuse-restore-test-$$(date -u +%Y%m%d%H%M); \
	sed -e "s|__JOB_NAME__|$$JOB|" -e "s|__CLICKHOUSE_BACKUP__|$(CLICKHOUSE_BACKUP)|g" -e "s|__POSTGRES_BACKUP__|$(POSTGRES_BACKUP)|g" \
		scripts/langfuse/restore-test-job.yaml | kubectl apply -f - || exit 1; \
	kubectl wait --for=condition=complete "job/$$JOB" -n $(LANGFUSE_NAMESPACE) --timeout=60m; RC=$$?; \
	kubectl logs "job/$$JOB" -n $(LANGFUSE_NAMESPACE) --all-containers; \
	exit $$RC

langfuse-port-forward-prod: langfuse-require-prod
	@echo "Langfuse UI: http://localhost:$(LANGFUSE_PORT)  (Ctrl+C to stop)"
	@KUBECONFIG="$(LANGFUSE_KUBECONFIG)" kubectl port-forward -n $(LANGFUSE_NAMESPACE) svc/langfuse-web $(LANGFUSE_PORT):3000

langfuse-status-prod: langfuse-require-prod
	@KUBECONFIG="$(LANGFUSE_KUBECONFIG)" kubectl get pods,pvc,cronjobs,jobs -n $(LANGFUSE_NAMESPACE) -o wide


download-user-logs:
	@ENV=$${ENV:-prod} PYTHONPATH=$(shell pwd) python scripts/download_user_logs.py


generate-chatbot-regression-cases:
	@CUSTOMER_NAME=$${CUSTOMER_NAME:?Set CUSTOMER_NAME (e.g. bnf)} ; \
	ENV=$${ENV:-dev} PYTHONPATH=$(shell pwd) python scripts/assessment_data/generate_chatbot_regression_cases.py --customer-name $$CUSTOMER_NAME
