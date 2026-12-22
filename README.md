## Prerequisite
<details>
<summary>Click to expand</summary>

- Docker

- Install Python 3.14.7

- To assess the performance of the RAG Agent, create an account on [Langfuse](https://cloud.langfuse.com/), create a project and generate a new key

</details>

## Configure the Python environment
<details>
<summary>Click to expand</summary>

- Install `uv`: 

```bash
pip install uv==0.12.9
```

- Create virtual environment: 
```bash
uv venv .venv --python 3.14.7
```

- Activate with: 
```bash
source .venv/bin/activate
```

- Install the libraries (including dev): 
```bash
uv pip install -r pyproject.toml --extra dev
```

- Install pre-commit: 
```bash
pre-commit install
```

</details>

## Configure the environment variables
<details>
<summary>Click to expand</summary>

1. Copy `.env.dev.example` to `.env.dev` and `.env.prod.example` to `.env.prod`.
2. Populate only the non-Azure entries (Langfuse keys, frontend URLs, feature toggles, etc.). Keep all `AZURE_*` values exactly as provided in the example files.
3. Later, when you run through the Terraform steps, `make write-output-to-env-{ENV}` rewrites the `AZURE_*` placeholders with the outputs from Terraform, so there’s no need to touch them now.
4. Each time you regenerate `.env.{ENV}` with that command, double-check your non-Azure secrets (e.g., Langfuse keys) because the script resets those fields to the defaults from `.env.{ENV}.example`; you remain responsible for reapplying the real values.

### Agentic search settings

The chatbot supports two retrieval modes, switched by `ENABLE_AGENTIC_SEARCH`:

| Variable | Default | Description |
|----------|---------|-------------|
| `ENABLE_AGENTIC_SEARCH` | `True` | `True` - multi-step agentic RAG (agent rewrites queries, retrieves iteratively, decides when to stop). `False` - single-pass RAG (one translate, embed, retrieve, answer cycle). |
| `AGENTIC_MAX_NUM_RETRIEVALS` | `3` | Maximum Azure AI Search calls per query. |
| `AGENTIC_MAX_NUM_ACTIONS` | `12` | Maximum total tool invocations per agent loop (retrieval + rewrite + stop checks). |
| `AGENTIC_MAX_LATENCY` | `8` | Soft latency budget in seconds (informational). |
| `AGENTIC_MAX_TOKEN_BUDGET` | `10000` | Token budget for the agent loop. |
| `AGENTIC_RECURSION_LIMIT` | `25` | LangGraph recursion limit for the agent graph. |

### Redis session settings

Chat history is persisted in Redis so sessions survive across multiple API pods. Redis runs as an in-cluster service deployed by Helm - no separate Terraform provisioning is needed.

The session is identified by a **`session_id` HTTP cookie** set by `GET /initialize-agent`. The browser and Locust's `HttpUser` send the cookie automatically on every subsequent request, so no `session_id` field is needed in request bodies.

Cookie behaviour is controlled by two explicit `.env.*` variables, not hardcoded per environment:

| Variable | dev (local↔local) | dev (local FE → cloud BE) | prod |
|---|---|---|---|
| `COOKIE_SECURE` | `false` | `true` | `true` |
| `COOKIE_SAMESITE` | `lax` | `none` | `none` |

> `SameSite=None` requires `Secure=True` (browsers reject the cookie otherwise). Use `none`+`true` whenever the frontend and backend are on different origins.

| Variable | Default | Description |
|----------|---------|-------------|
| `REDIS_HOST` | `redis` | Redis hostname - use `redis` for both Docker Compose and Kubernetes (matches the service name). |
| `REDIS_PORT` | `6379` | Redis port. |
| `REDIS_PASSWORD` | *(empty)* | Redis password. Leave empty for local dev; set for prod. |
| `REDIS_SESSION_TTL_SECONDS` | `3600` | How long a session (and its cookie) is kept after the last request (seconds). |

</details>

### Validate the customer registry
<details>
Validate every local customer file, including duplicate IDs, filename matching,
fallback existence, and unique frontend origins and search index names:

```bash
make validate-customer-registry
```

To validate a registry snapshot from another location:

```bash
make validate-customer-registry \
  CUSTOMER_REGISTRY_DIR=/path/to/customer_config \
  FALLBACK_CUSTOMER_ID=default
```

### Azure customer registry

Local development uses `CUSTOMER_REGISTRY_PROVIDER=local` by default and reads
the files in `customer_config/`. Kubernetes sets the provider to `azure` and
uses Managed Identity to read the same dotenv content from Azure Blob Storage.
Azure mode has no local fallback: an unavailable or invalid registry prevents
the API from starting.

The global Terraform workspace creates the manifest container and one container
per customer. The dev and prod workspaces create the API workload identities
and container-scoped reader roles. Terraform derives customer IDs from the
filenames in `customer_config/`, so adding a validated `<customer_id>.env` file
also declares its container.
</details>


## Onboard a new customer
<details>

This is the complete backend registry workflow. It assumes the shared Azure
infrastructure and Kubernetes environments have already been deployed; see
[Terraform](#terraform) and [Helm](#helm) for initial setup instead of repeating
those instructions here.

### 1. Create and validate the customer file

Create `customer_config/<customer_id>.env`, using an existing customer file as
the field reference. The filename stem must equal `CUSTOMER_ID`.

The referenced Azure AI Search index must already exist. Validate the complete
registry before provisioning anything:

```bash
make validate-customer-registry
```

### 2. Create the Azure container

Terraform discovers the new filename and plans a new customer container. Apply
the global workspace first:

```bash
make terraform-plan-global
make terraform-apply-global
```

Review the plan and confirm it creates
`customer-registry-<customer_id>` and its uploader role assignment.

### 3. Grant the APIs read access

The API identities have container-scoped access. Plan and apply every deployed
environment before publishing the new manifest:

```bash
make terraform-plan-dev
make terraform-apply-dev

make terraform-plan-prod
make terraform-apply-prod
```

Each plan should add one `Storage Blob Data Reader` assignment for the new
container. Skip an environment only when it is not deployed.

### 4. Upload the registry

Authenticate as the same Azure identity that applied the global workspace,
then upload. The Make target reads the storage account URL from the global
Terraform output:

```bash
make upload-customer-registry
```

The command validates the local registry, uploads each customer file as
`config.env`, and publishes `customers.json` last. It deliberately does not
create containers.

Both the Terraform apply and upload are required. Terraform owns container and
RBAC lifecycle; the upload command owns registry content. Keeping those roles
separate prevents an application script from creating unmanaged infrastructure.

### 5. Restart the API deployments

Once the Azure registry implementation itself has been deployed, onboarding a
customer does **not** require a new application version, container image build,
image push, or Helm upgrade. The customer configuration is external data in
Blob Storage, not part of the running image.

The registry is loaded only at process startup. Restart each deployed API after
the upload so the existing application version reads the updated manifest:

```bash
KUBECONFIG=scripts/terraform/azure/outputs/dev.kubeconfig \
  kubectl rollout restart deployment/dsl-bot-backend-dev-api -n dsl-bot-dev

KUBECONFIG=scripts/terraform/azure/outputs/prod.kubeconfig \
  kubectl rollout restart deployment/dsl-bot-backend-prod-api -n dsl-bot-prod
```

Confirm each rollout succeeds before considering onboarding complete:

```bash
KUBECONFIG=scripts/terraform/azure/outputs/dev.kubeconfig \
  kubectl rollout status deployment/dsl-bot-backend-dev-api \
  -n dsl-bot-dev --timeout=5m

KUBECONFIG=scripts/terraform/azure/outputs/prod.kubeconfig \
  kubectl rollout status deployment/dsl-bot-backend-prod-api \
  -n dsl-bot-prod --timeout=5m
```

</details>

## ETL pipeline for Azure Search
<details>
<summary>Click to expand</summary>

- The ETL pipeline which takes care of crawling and indexing has been moved to a new repository called the [dsl_bot_etl](h).

- To ensure that the index is correctly created, the logs must be checked according to the process described in [create-update-crawl-jobs](hhttps://github.com/dsl-unibe-ch/dsl_bot_etl/blob/main/README.MD#create-update-crawl-jobs) section of the [dsl_bot_etl](https://github.com/dsl-unibe-ch/dsl_bot_etl) repository.

- Naming Convention of the Indexes: An index is named after the customer such as `index_{CUSTOMER_NAME}`. 

The list of customers can be found in `app/agent/utils.py` under the `customer_name_root_url_mapping` dict.

</details>

## Assessment datasets

There are three assessment datasets in Langfuse: a human-annotated dataset based on reviewed Content Testing answers, an AI-generated question–answer dataset based on the customer's knowledge base, and a regression dataset based on user logs to test scope, language and retrieval behaviour.

Keep dataset files directly in `tests/data/<CUSTOMER_NAME>/` (downloaded user logs are stored separately as described below); they remain excluded from Git. Run the commands from the repository root with the virtual environment activated. Configure `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_API_KEY` (secret key), and `LANGFUSE_HOST` in `.env.dev` for uploads.

An upload makes the Langfuse dataset match the local file: re-uploading updates items instead of duplicating them, and items no longer in the file are deleted, together with their results in earlier experiment runs.

### 1. Human-annotated dataset

<details>
<summary>Click to expand</summary>

Manually curate the original Content Testing Excel and save the reviewed file as `tests/data/<CUSTOMER_NAME>/curated_content_testing_chatbot.xlsx`.

```bash
make upload-human-annotations CUSTOMER_NAME=bnf
```

This saves `tests/data/<CUSTOMER_NAME>/human_annotations.json` and uploads the questions and expected answers to `<CUSTOMER_NAME>_human_annotated` on Langfuse. This dataset is used by `test_correctness_experiment[human_annotated]`.

Keep only questions with a real expected answer in the curated workbook. Leave out questions whose expected answer is a template, a review comment, or depends on the current date (e.g. "which courses run next week"); they can never be scored.

</details>

### 2. AI-generated dataset

<details>
<summary>Click to expand</summary>

Copy `processed_data.xlsx` from the relevant ETL run into `tests/data/<CUSTOMER_NAME>/`. 

```bash
# Generate and save locally
make generate-assessment-dataset CUSTOMER_NAME=bnf
```

This command uses an LLM to generate questions and expected answers from the documents in `processed_data.xlsx`. The results are saved locally for review: `tests/data/<CUSTOMER_NAME>/generated_answerable_questions.jsonl`. Each entry contains `question`, `groundtruth_answer`, `supporting_sentences`, and `supporting_sources`, linking passages to document IDs, titles, and URLs. 

```bash
# Upload the saved dataset after review
make upload-ai-assessment-dataset CUSTOMER_NAME=bnf
```

Uploads to the Langfuse dataset:`<CUSTOMER_NAME>_answerable_questions` with `input.question`, `expected_output.groundtruth_answer`, and metadata containing `customer_name` and `supporting_sources`. This dataset is used by `test_correctness_experiment[answerable]`. See [Run the tests](#run-the-tests) for test execution instructions.

</details>

### 3. Regression dataset

<details>
<summary>Click to expand</summary>

Download the user logs first (see [Download production user logs](#download-production-user-logs)). The input file is `tests/data/downloaded_prod_logs/<CUSTOMER_NAME>.xlsx`. 

```bash
ENV=dev make generate-chatbot-regression-cases CUSTOMER_NAME=bnf
```

This command uses an LLM to generate behavioural test cases from the logged interactions, covering scope, language and retrieval. It saves `tests/data/<CUSTOMER_NAME>/regression_cases.jsonl` and automatically uploads the cases to the Langfuse dataset `<CUSTOMER_NAME>_regression_cases`.

This dataset is used by `test_regression_experiment`. Until user data exists, the dataset is missing and the test is skipped. See [Run the tests](#run-the-tests) for test execution instructions.

</details>

## Download production user logs

<details>
<summary>Click to expand</summary>

Downloads chatbot interaction logs from Azure Blob Storage (production by default), filters to production payloads, and splits the results into one Excel file per customer under `tests/data/downloaded_prod_logs/`.

These Excel files are the input for `generate-chatbot-regression-cases`.

### Run

```bash
make download-user-logs
# or explicitly for a specific environment:
ENV=prod make download-user-logs
```

### What it produces

- `tests/data/downloaded_prod_logs/<CUSTOMER_NAME>.xlsx` — one file per customer, containing the raw chatbot interaction records from prod.

### Prerequisites

- `AZURE_STORAGE_ACCOUNT_PRIMARY_CONNECTION_STRING` and `AZURE_CONTAINER_STORAGE_NAME` must be set in `.env.prod` (populated automatically by `make write-output-to-env-prod`).

</details>

## Deploy
<details>

Routine deployments of a new backend version. First-time infrastructure setup is described in [Terraform](#terraform) and [Helm](#helm).

### Deploy a new version to dev

Prerequisites: PIM group activated, `make az-login`, Docker running, `scripts/terraform/azure/outputs/dev.kubeconfig` exists (`make kubeconfig-dev`).

1. **Bump `version` in `pyproject.toml`.** `make push-image-dev` skips the push when the tag `{VERSION}-dev` already exists, so without a bump dev keeps running the old image.
2. **Select the dev Terraform workspace:** `make terraform-workspace-dev`. `helm-upgrade` reads the registry identity, registry URL and APIM IP from the *currently selected* workspace.
3. **Check `.env.dev`.** `helm-upgrade` copies it into the Kubernetes secret, so these values go live:
   - `BACKEND_URL` is the dev APIM URL, not `http://localhost:8000` (see [Testing → Gotchas](#gotchas));
   - `COOKIE_SECURE=true` and `COOKIE_SAMESITE=none`, otherwise a local frontend gets `401` from `/invoke-agent` (see [Redis session settings](#redis-session-settings)).
4. **Build and push the image:**
   ```bash
   make build-image-dev
   make push-image-dev        # output must say "pushing...", not "skipping push"
   ```
5. **Upgrade the release:** `make helm-upgrade-dev`
6. **Point APIM at the (possibly new) LoadBalancer IP:**
   ```bash
   make update-apim-backend-url ENV=dev
   make terraform-plan-dev    # review: only the expected APIM changes
   make terraform-apply-dev
   ```
7. **Test:** levels 1, 3 and 4 in [Testing](#testing).

Never run `make terraform-apply-global` as part of a deploy. The global workspace holds resources shared with prod (container registry, storage account, Key Vault). `make terraform-apply-{ENV}` applies the saved `{ENV}.plan` with `-auto-approve`; always create a fresh plan right before applying, and delete old `*.plan` files in `scripts/terraform/azure/`.

### Promote to prod

Only after dev has passed. Run the same steps with `prod` (`make terraform-workspace-prod`, check `.env.prod`, `make build-image-prod`, `make push-image-prod`, `make helm-upgrade-prod`, APIM update with `ENV=prod`), then test with level 5 in [Testing](#testing).

The prod frontend is deployed by merging to `main` in `dsl_bot_frontend` (GitHub Pages). If a release changes the API the frontend uses, merge the frontend right after the prod backend is up, then run level 5.

### Roll back

```bash
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig helm history dsl-bot-backend-{ENV} -n dsl-bot-{ENV}
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig helm rollback dsl-bot-backend-{ENV} -n dsl-bot-{ENV}
make update-apim-backend-url ENV={ENV} && make terraform-plan-{ENV}   # review, then make terraform-apply-{ENV}
```

### Stop and start the dev cluster

To reduce costs, stop the dev cluster when you are done developing, and start it again before you use it. The dev AKS cluster (`aks-db-dev-001` in `rg-db-dev-001`) runs two nodes. `az aks stop` releases the node VMs and keeps the cluster configuration, deployments and secrets. 

Prerequisites: PIM group activated, `make az-login`. For the checks after a start you also need `scripts/terraform/azure/outputs/dev.kubeconfig` (`make kubeconfig-dev`) and `.env.dev` with `BACKEND_URL` set to the dev APIM URL.

```bash
make aks-status-dev   # power state and provisioning state
make aks-stop-dev     # stop the cluster (a few minutes)
make aks-start-dev    # start it and run the checks below
make aks-check-dev    # only the checks, e.g. after updating APIM
```

`make aks-start-dev` waits until the cluster is `Running`, then:

1. waits until the nodes and all deployments in `dsl-bot-dev` are ready;
2. compares the LoadBalancer external IP with `apim_backend_url` in `dev.tfvars`. If the IP changed, it runs `make update-apim-backend-url ENV=dev` and prints the Terraform commands that apply the change to APIM (`make terraform-workspace-dev`, `make terraform-plan-dev`, `make terraform-apply-dev`). It does not apply Terraform itself;
3. calls `{BACKEND_URL}/health` through APIM.

Use `make aks-start-dev AKS_START_CHECKS=false` to start the cluster without the checks.

The targets only work on dev. With `ENV=prod`, or a cluster or resource group name containing `prod`, they stop with an error before calling Azure.

**Limits:**

- The load balancer and its public IP are not released. They keep costing a little while the cluster is stopped.
- Azure keeps a stopped cluster's state for up to 12 months. After that, the state can't be recovered and the cluster must be recreated with Terraform and Helm.
- Wait 15–30 minutes after a stop before starting again (Azure recommendation).
- A stopped cluster accepts only start or delete. Stop/start doesn't change the Terraform configuration, but the user pool autoscaler (`min_count = 1`, `max_count = 2`) can come back with a different node count. Check `make terraform-plan-dev` after a start before applying anything.
- In regions short of capacity, a start can fail. Retry later.
- Never use these targets for prod.
</details>

## Langfuse (self-hosted)
<details>

Langfuse v4 runs on the **prod** AKS cluster (dev is stopped outside working hours), so traces and evaluations stay in Azure. One instance holds two projects: `dev` and `prod`.

### What runs where

| Part | Where | Defined in |
|---|---|---|
| Langfuse web + worker, Valkey (Redis, `noeviction`) | namespace `langfuse`, node pool `langfuse` (D4s_v5) | official chart 2.4.0, [`scripts/langfuse/values-prod.yaml`](scripts/langfuse/values-prod.yaml) |
| ClickHouse, single node, 50 GiB disk | same node pool | [`scripts/langfuse/clickhouse.yaml`](scripts/langfuse/clickhouse.yaml) (our own; not the chart's alpha operator) |
| Postgres Flexible Server B1ms, 32 GB | private subnet in the prod VNet, no public endpoint | Terraform module `langfuse` |
| Blob storage: events, media, exports and backups | storage account `langfuse.storage_account_name` in `prod.tfvars` | Terraform module `langfuse` |
| Nightly backups (ClickHouse 01:00 UTC, Postgres 01:30 UTC) | CronJobs in `langfuse` | [`scripts/langfuse/backup-cronjobs.yaml`](scripts/langfuse/backup-cronjobs.yaml) |

- **Not exposed:** there is no ingress or public IP. Langfuse opens through `kubectl port-forward` at `http://localhost:3000`.
- **Login:** with your UniBE Microsoft account (Entra ID, the same login as the Azure portal); Langfuse has no passwords of its own. To get in, a person needs all three: prod cluster access (to run the port-forward), assignment to the Entra app (setup step 1), and an invitation to the Langfuse organisation with a role (organisation settings → members). The first person to log in creates the organisation and becomes its owner.
- **Secrets:** Kubernetes secrets created by `make langfuse-secrets-prod`, never in git. Moving them to Key Vault is DSLBOT-22.
- **Retention:** all trace data is kept; nothing is deleted automatically (per-project retention is an Enterprise feature in self-hosted Langfuse). Backups older than `langfuse.backup_retention_days` (30) are deleted by a storage lifecycle rule.
- **Telemetry** to Langfuse is switched off.

### First-time setup

Prerequisites: PIM group activated, `make az-login`, `make terraform-workspace-prod`, `make kubeconfig-prod`, `helm`, `kubectl`.

1. **Register an Entra ID app** (Azure portal → App registrations → New registration):
   - Name: `UniBE - DSL - Baas - langfuse-prod`. Supported account types: this organisational directory only.
   - Redirect URI, platform **Web**: `http://localhost:3000/api/auth/callback/azure-ad`
   - Certificates & secrets → New client secret. Copy the secret's **Value** (not its ID).
   - Enterprise applications → `UniBE - DSL - Baas - langfuse-prod` → Properties → **Assignment required = Yes**, then Users and groups → add the people who may use Langfuse. Anyone not assigned is refused at login.
   - Note the **Application (client) ID**.
2. **Add the Langfuse settings to `scripts/terraform/azure/environments/prod.tfvars`.** Copy the `langfuse` node pool and the `Langfuse` block from [`prod.tfvars.example`](scripts/terraform/azure/environments/prod.tfvars.example). Storage account and Postgres server names must be globally unique. 
3. **Create the Azure resources:**
   ```bash
   make terraform-init          # once: installs the pinned hashicorp/random provider
   make terraform-plan-prod     # review: only additions (node pool, subnet, NSG, DNS zone, Postgres, storage); nothing destroyed or replaced
   make terraform-apply-prod
   make terraform-output-prod        # usual post-apply step; the Langfuse targets read Terraform directly and don't need it
   make write-output-to-env-prod     # usual post-apply step; resets non-AZURE values in .env.prod, so do step 7 afterwards
   ```
4. **Create the Kubernetes secrets** (first time with the Entra client secret):
   ```bash
   LANGFUSE_AZURE_AD_CLIENT_SECRET='<client secret value>' make langfuse-secrets-prod
   ```
   Re-running is safe. Generated values (salt, encryption key, NextAuth secret, ClickHouse password) are kept, because changing salt or encryption key breaks existing API keys and encrypted data.
5. **Deploy ClickHouse, Langfuse and the backups:**
   ```bash
   make langfuse-clickhouse-prod
   make langfuse-install-prod LANGFUSE_AZURE_AD_CLIENT_ID=<application (client) id> 
   make langfuse-backups-prod
   make langfuse-status-prod    # all pods Running, PVCs Bound
   ```
6. **Log in and create the projects:** `make langfuse-port-forward-prod`, open `http://localhost:3000`, sign in with Entra ID. The first user creates the organisation, then the projects `dev` and `prod`. Create API keys in each project's settings.
7. **Point the bot at it.** `make write-output-to-env-{ENV}` resets the Langfuse keys to the placeholders in `.env.{ENV}.example` (the hosts below are already the defaults there), so re-enter the keys after every run.
   - **Prod AKS backend:** in `.env.prod` set `LANGFUSE_HOST=http://langfuse-web.langfuse.svc.cluster.local:3000` and the `prod` project's keys (`LANGFUSE_PUBLIC_KEY`, `LANGFUSE_API_KEY`), then `make helm-upgrade-prod`. The address only works inside the prod cluster.
   - **Dev (local machine):** pytest and the assessment scripts run on your machine and reach Langfuse through the port-forward:
     1. `make kubeconfig-prod` (once; needs prod cluster access).
     2. `make langfuse-port-forward-prod` and leave it running in its own terminal.
     3. In `.env.dev` set `LANGFUSE_HOST=http://localhost:3000` and the `dev` project's keys.
     4. Run `make unit-tests CUSTOMER_NAME=<customer>` (starts the dev containers itself), or `make compose-up-dev` and then an assessment-data target.
   - **Running a script with `ENV=prod` from your machine:** leave `.env.prod` as it is (the prod backend needs the in-cluster address). Start the prod containers with `make compose-up-prod`, then put the local address in front of that one command only: `LANGFUSE_HOST=http://localhost:3000 make generate-chatbot-regression-cases ENV=prod CUSTOMER_NAME=<customer>`. It reaches the same `prod` project through the port-forward; environment variables take precedence over `.env.prod`.
   - **Dev AKS cluster:** cannot reach Langfuse (different cluster, not exposed). Test dev with the local steps above.
8. **Check:** with the port-forward running, `make unit-tests CUSTOMER_NAME=<customer>` prints a `Langfuse experiment:` link, and the run appears in the `dev` project.

### Daily use

```bash
make langfuse-port-forward-prod   # UI at http://localhost:3000, Ctrl+C to stop
make langfuse-status-prod
```

### Backups and restore

```bash
make langfuse-backup-now-prod       # run both backups now
make langfuse-list-backups-prod     # clickhouse/<timestamp>/.backup and postgres/<timestamp>.dump
```

**Restore test (safe, live data untouched).** This restores into separate test databases, prints live and restored row counts, then drops the test databases. Run it after setup and after upgrades:

```bash
make langfuse-restore-test-prod CLICKHOUSE_BACKUP=clickhouse/2026-12-11T0100 POSTGRES_BACKUP=postgres/2026-12-11T0130.dump
```

Use the paths from `langfuse-list-backups-prod`, without the trailing `/.backup` for ClickHouse.

**Real restore (replaces live data; only after an incident):**

1. Stop writes: `kubectl scale deployment langfuse-web langfuse-worker -n langfuse --replicas=0` (with `KUBECONFIG=scripts/terraform/azure/outputs/prod.kubeconfig`).
2. ClickHouse: `kubectl exec -it langfuse-clickhouse-0 -n langfuse -- clickhouse-client --password "$CH_PASSWORD"`, then `DROP DATABASE default SYNC;` and `RESTORE DATABASE default FROM AzureBlobStorage('<connection string>', 'langfuse-backups', 'clickhouse/<timestamp>');`. The connection string uses the storage account name and key (`terraform output -raw langfuse_storage_account_key`).
3. Postgres: run a pod with `postgres:16-alpine` in the `langfuse` namespace and `pg_restore --clean --if-exists --no-owner --no-acl -d langfuse <dump>`. Alternatively use the server's built-in point-in-time restore (7 days) in the Azure portal, which creates a new server; then update `postgresql.host` and re-run `make langfuse-install-prod`.
4. Start again: `make langfuse-install-prod LANGFUSE_AZURE_AD_CLIENT_ID=...`, which restores the replica counts.

### Upgrades

1. Take a backup: `make langfuse-backup-now-prod`.
2. Read the [chart](https://github.com/langfuse/langfuse-k8s/releases) and [Langfuse](https://github.com/langfuse/langfuse/releases) release notes for breaking changes and the minimum ClickHouse version.
3. Change `LANGFUSE_CHART_VERSION` in the `Makefile` (pinned, never `latest`), then `make langfuse-install-prod LANGFUSE_AZURE_AD_CLIENT_ID=...`. Database migrations run on start.
4. ClickHouse upgrade: change the image tag in `clickhouse.yaml`, `backup-cronjobs.yaml` and `restore-test-job.yaml` together, then `make langfuse-clickhouse-prod` and `make langfuse-backups-prod`.
5. Run the restore test.

### Limits

- Single node for ClickHouse, Valkey and Langfuse: a node or disk failure means downtime until it is replaced; backups are at most one day old.
- If the Entra client secret expires, login fails: create a new secret, then `LANGFUSE_AZURE_AD_CLIENT_SECRET=... make langfuse-secrets-prod` and restart: `kubectl rollout restart deployment -n langfuse`.
- `langfuse-*` targets select the `prod` Terraform workspace.

</details>

## Terraform
<details>
<summary>Description</summary>

The `terraform` setup is separated on three levels.
1. `global` contains the resources for `container_registry`, `storage_account` and `keyvault` under a global resource group.
2. `dev` and `prod` each have their own resource groups containing respective `openai`, `network_aks` and `search_services` resources.
3. `dev-node` and `prod-node` each have a kubernetes cluster intended for usage in `dev` and `prod` environments respectively.

The reason for this three-level separation is to have some common resources shared between `dev` and `prod` environments under `global` which cannot be destroyed. The `global` resources should be created before `dev` and `prod`.
</details>
<details>
<summary>Setup</summary>

- Install Terraform
  - Windows: Run from Powershell as admin
    ```bash
    choco install terraform
    choco install azure-cli
    Invoke-WebRequest -Uri https://aka.ms/installazurecliwindows -OutFile .\AzureCLI.msi; Start-Process msiexec.exe -Wait -ArgumentList '/I AzureCLI.msi /quiet'; rm .\AzureCLI.msi
    ```
  - Mac:
    ```bash
    brew install tfenv
    tfenv install 1.16.0
    tfenv use 1.16.0
    terraform version
    brew update && brew install azure-cli

    ```
- Under the folder `scripts/terraform/azure/environments/`, create `dev.tfvars`, `prod.tfvars` and `global.tfvars` using the templates `dev.tfvars.example`, `prod.tfvars.example` and `global.tfvars.example` respectively.
- Create a new ssh key for the Kubernetes VM
  ```bash
  ssh-keygen -t rsa -b 4096 -f aks_admin -C "aks-admin"
  ```
- Copy the public ssh key with `cat ~/.ssh/aks_admin.pub` and assign it to `aks_admin_ssh_public_keys` in `scripts/terraform/azure/environments/dev.tfvars` and `scripts/terraform/azure/environments/prod.tfvars`.
- Login: Select the subscription id.
  ```bash
  make az-login
  ```
- Set subscription: The subscription selected while login in is set again explicitly.
  ```bash
  make az-set-subscription
  ```
- Register the Azure resource providers used by the terraform modules. This is required at least once per subscription (new/empty subscriptions do not have these registered by default, which otherwise causes `MissingSubscriptionRegistration` errors on `apply`).
  ```bash
  make az-register-providers
  ```
- Create `.env.dev` and/or `.env.prod` files with the environment variables (see section [Configure the environment variables](#configure-the-environment-variables))
- Replace `"your-azure-subscription_id"` in `{ENV}.tfvars` with the actual subscription ID you are using—this should match the subscription that the command `make az-set-subscription` returned. This ensures Terraform uses the correct Azure subscription for resource creation.
- API access is routed through APIM; only requests coming from APIM's public outbound IP addresses are allowed to reach the AKS, and requests coming from other IPs get blocked by the NSG. You can optionally use `aks_api_destination_port` to restrict which port(s) are open: `"*"` opens all ports (default), a specific port like `"8000"`, or a port range like `"30000-32767"`.
- Initialise terraform
  ```bash
  make terraform-init
  ```
- Validate terraform
  ```bash
  make terraform-validate
  ```
</details>

<details>
<summary>Provisioning the `global` environment</summary>

- Provisioning the `global` environment (should precede `dev` and `prod` provisioning)
  - Create or select workspace (if already created)
    ```bash
    make terraform-workspace-global
    ```
  - Create a plan (plans are output and stored as `scripts/terraform/azure/global.plan`)
    ```bash
    make terraform-plan-global
    ```
  - Apply the plan created above
    ```bash
    make terraform-apply-global
    ```
  - Extract Output (The output is used to populate the `dev|prod` .env files)
    ```bash
    make terraform-output-global
    ```
  - Save secrets on Storage container account [Optional]
    ```bash
    make write-secrets-to-container-global
    ```
  - Destroy resources
    - For `global` environment destroying is not possible by design. Therefore, following command will echo an error.
      ```bash
      make terraform-destroy-global
      ```
</details>

<details>
<summary>Provisioning the `dev` environment</summary>

 - Provisioning the `dev` environment
   - Go to Azure portal -> PIM -> Groups -> Activate `PIM_Azure_mg-dsl-informationskiosk-owner`
   - Run `az logout` and `make az-login` to refresh credentials
   - Create or select workspace (if already created)
        ```bash
        make terraform-workspace-dev
        ```
   - <a id="terraform-plan-dev"></a> **Create a plan.** Plans are output and stored as `scripts/terraform/azure/dev.plan`.
        ```bash
        make terraform-plan-dev
        ```
   - <a id="terraform-apply-dev"></a> **Apply the plan** created above (dev)
        ```bash
        make terraform-apply-dev
        ```
        **Note** that the execution of the apply command might take approximately 1 hour, as the Azure API Management process requires some time to be created.
   - **Configure Kubernetes Dashboard** by following [Kubernetes Dashboard](#kubernetes-dashboard)
   - <a id="terraform-output-dev"></a> **Extract Output (dev)**
    The output is used to populate the `.env.dev` file.
        ```bash
        make terraform-output-dev
        ```
   - <a id="write-output-to-env-dev"></a> **Update the `.env.dev` file (dev)**
        ```bash
        make write-output-to-env-dev
        ```
   - In `.env.dev`, populate only the non-Azure entries (Langfuse keys, frontend URLs, feature toggles, etc.)
   - <a id="write-secrets-to-container-dev"></a> **Save secrets** on Storage container account [Optional] (dev)
        ```bash
        make write-secrets-to-container-dev
        ```
   - Follow the Deployment process as described in [Helm](#helm)
      ### First Time Only Deployment Dev
      If you are deploying for the first time with Helm, the Helm chart creates the API service as LoadBalancer. Azure then assigns an `EXTERNAL_IP` to the service `dsl-bot-backend-{ENV}-api`. This LoadBalancer `EXTERNAL_IP` is extracted with `make get-aks-external-ip` to be used by the API Management resource to generate the `APIM_URL`. The `APIM_URL` is then saved as the `BACKEND_URL`. To finish the setting up of the API Management resource, the following steps need to be completed.
      - Update the APIM backend URL: 
      **NOTE** The name of the `apim_name` defined in `{ENV}.tfvars` **must** be unique in Azure, otherwise the deployment will fail.
          ```bash
          make update-apim-backend-url ENV=dev
          ```          
      - Run the commands for [plan](#terraform-plan-dev), [apply](#terraform-apply-dev) and [output](#terraform-output-dev) respectively and wait for one minute for the deployment to finish.
      - Run the command for [writing the output to the env file](#write-output-to-env-dev). This will copy the `APIM_URL` into the `BACKEND_URL` in the `.env.{ENV}` file. The updated  `BACKEND_URL` can then be used inside the app and for any `e2e` tests. 
      - Run the command for [writing the secrets to the container](#write-secrets-to-container-dev).
      - Ensure that the index is correctly populated by using the steps mentioned in [ETL](#etl-pipeline-for-azure-search). 
   - **Destroy resources**: Some resources such as OpenAI and APIM are soft deleted due to UniBE Policies. As part of the destroy processess, we purge these resources. The destroy command uses the `PURGE_LOCATION=SwitzerlandNorth` by default. If the resources are in a different location, the `PURGE_LOCATION` needs to be set explicitly.
        ```bash
        make terraform-destroy-dev
        ```
      **Note** that the execution of the destroy command might take approximately 1 hour, as the Azure API Management process requires some time to be destroyed.
</details>


<details>
<summary>Provisioning the `prod` environment</summary>

 - Provisioning the `prod` environment
   - Go to Azure portal -> PIM -> Groups -> Activate `PIM_Azure_mg-dsl-informationskiosk-owner`
   - Run `az logout` and `make az-login` to refresh credentials
   - Create or select workspace (if already created)
        ```bash
        make terraform-workspace-prod
        ```
   - <a id="terraform-plan-prod"></a> **Create a plan.** Plans are output and stored as `scripts/terraform/azure/prod.plan`.
        ```bash
        make terraform-plan-prod
        ```
   - <a id="terraform-apply-prod"></a> **Apply the plan** created above (prod)
        ```bash
        make terraform-apply-prod
        ```
        **Note** that the execution of the apply command might take approximately 1 hour, as the Azure API Management process requires some time to be created.
   - **Configure Kubernetes Dashboard** by following [Kubernetes Dashboard](#kubernetes-dashboard)
   - <a id="terraform-output-prod"></a> **Extract Output (prod)**
    The output is used to populate the `.env.prod` file.
        ```bash
        make terraform-output-prod
        ```
   - <a id="write-output-to-env-prod"></a> **Update the `.env.prod` file (prod)**
        ```bash
        make write-output-to-env-prod
        ```
   - In `.env.prod`, populate only the non-Azure entries (Langfuse keys, frontend URLs, feature toggles, etc.)
   - <a id="write-secrets-to-container-prod"></a> **Save secrets** on Storage container account [Optional] (prod)
        ```bash
        make write-secrets-to-container-prod
        ```
   - Follow the Deployment process as described in [Helm](#helm)
      ### First Time Only Deployment Prod
      If you are deploying for the first time with Helm, the Helm chart creates the API service as LoadBalancer. Azure then assigns an `EXTERNAL_IP` to the service `dsl-bot-backend-{ENV}-api`. This LoadBalancer `EXTERNAL_IP` is extracted with `make get-aks-external-ip` to be used by the API Management resource to generate the `APIM_URL`. The `APIM_URL` is then saved as the `BACKEND_URL`. To finish the setting up of the API Management resource, the following steps need to be completed.
      - Update the APIM backend URL: 
      **NOTE** The name of the `apim_name` defined in `{ENV}.tfvars` **must** be unique in Azure, otherwise the deployment will fail.
          ```bash
          make update-apim-backend-url ENV=prod
          ```
          
      - Run the commands for [plan](#terraform-plan-prod), [apply](#terraform-apply-prod) and [output](#terraform-output-prod) respectively and wait for one minute for the deployment to finish.
      - Run the command for [writing the output to the env file](#write-output-to-env-prod). This will copy the `APIM_URL` into the `BACKEND_URL` in the `.env.{ENV}` file. The updated  `BACKEND_URL` can then be used inside the app and for any `e2e` tests. 
      - Run the command for [writing the secrets to the container](#write-secrets-to-container-prod).
      - The search index needs to be populated and to do so follow the instructions explained in [ETL](#etl-pipeline-for-azure-search).
   - **Destroy resources**: Some resources such as OpenAI and APIM are soft deleted due to UniBE Policies. As part of the destroy processess, we purge these resources. The destroy command uses the `PURGE_LOCATION=SwitzerlandNorth` by default. If the resources are in a different location, the `PURGE_LOCATION` needs to be set explicitly.
        
        ```bash
        make terraform-destroy-prod
        ```
      **Note** that the execution of the destroy command might take approximately 1 hour, as the Azure API Management process requires some time to be destroyed.
</details>

<details>
<summary>Additional utility commands (optional)</summary>

 - Rewrite Terraform configuration files to a canonical format and style.
    ```bash
    make terraform-fmt
    ```
 - Output the value of a single variable, For example:
    ```bash
    make terraform-output-var VAR=AZURE_OPENAI_ENDPOINT
    ```
</details>

## Kubernetes Dashboard
<details>
<summary>Click to expand</summary>

- Prerequisites:
     - Install Helm
        - Windows : Run from Powershell as admin
            ```bash
            choco install kubernetes-helm
            ```
        - Mac : 
            ```
            brew install helm
            ```
            
- Login: Select the subscription id.
    ```bash 
    make az-login
    ```

- Set subscription: The subscription selected while login in is set again explicitly.
    ```bash
    make az-set-subscription
    ```

- Configure the local kubectl to connect to the AKS cluster:
    ```bash
    make get-aks-credentials
    ```

- Install the dashboard:
    ```bash
    make helm-dashboard-install
    ```

- Port-forward to access the dashboard locally:
    ```bash
    make helm-dashboard-port
    ```
    - Open https://localhost:8443 in the browser

- Login to the dashboard:

    - Create a ServiceAccount named `dashboard-admin` in the `kubernetes-dashboard` namespace and give it cluster-admin privileges:
    ```bash
    make create-dashboard-admin-service-account-and-cluster-role-binding
    ```
    - Generate a token:
    ```bash
    kubectl -n kubernetes-dashboard create token dashboard-admin
    ```
    - Copy and paste the token into the dashboard login page https://localhost:8443

- Check the status of the dashboard:
    ```bash
    make helm-dashboard-status
    ```

- Uninstall the dashboard:
    ```bash
    make helm-dashboard-uninstall
    ```

</details>

## Infrastructure and Deployment

<details>

### Resource groups
- Dev: `rg-kb-dev-001` (see `scripts/terraform/azure/environments/dev.tfvars`)
- Prod: `rg-kb-prod-001` (see `scripts/terraform/azure/environments/prod.tfvars`)
- Global: `rg-kb-global-001` (see `scripts/terraform/azure/environments/global.tfvars`)

### Naming convention
- Pattern: `<abbr>-kb-<env>-<nnn>` where:
  - `<abbr>`: service abbreviation (e.g., `rg` resource group, `kv` key vault, `ss` search service, `ao` Azure OpenAI, `sa` storage account, `acr` container registry)
  - `<env>`: `dev` or `prod`
  - `<nnn>`: incremental numeric suffix, zero-padded (e.g., `001`)

Examples
- Resource group: `rg-kb-dev-001`
- Key Vault: `kv-kb-dev-001`
- Search Service: `ss-kb-dev-001`
- Storage Account: `kioskbotsadev001` (global uniqueness constraints apply; uses `sa` plus env and suffix)
- Container Registry: `kioskbotcrdev001` (global uniqueness constraints apply)

### Tags
Common tags are applied via a shared local map and passed to modules:
- In `{ENV}.tfvars`, set `environment = "dev|prod"` and optionally `owner`.
- These are injected into resources by Terraform automatically through module inputs.
- If you need resource-specific extra tags, you can still set resource-level tags in the module; they will override common tags on key conflicts.

</details>


## Helm
<details>
<summary>Click to expand</summary>

This Helm chart deploys the KioskBot backend application to Kubernetes, including Kafka, the API service, the Kafka consumer, and Redis (session store). Here's the flow:
```
Template Files + Values Files → Helm Renders → Final YAML → Kubernetes API → Running Pods
```

### Prerequisites

- Kubernetes cluster already deployed (see section [Terraform](#terraform))
- `kubectl` installed
    - Windows : Run from Powershell as admin
        ```bash
        choco install kubernetes-cli
        ```
    - Mac :  
        ```bash
        brew install kubectl@1.34.1
        ```
- `helm` CLI installed
    - Windows : Run from Powershell as admin
        ```bash
        choco install kubernetes-helm
        ```
    - Mac :  
        ```bash
        brew install helm@4.0.1
        ```
- Docker images built and pushed to Azure Container Registry (see section [Docker](#docker))

### First Time Setup

1. **Generate kubeconfig** from Terraform:
    ```bash
    # Dev environment
    make kubeconfig-dev

    # Prod environment
    make kubeconfig-prod
    ```
    This creates `scripts/terraform/azure/outputs/{ENV}.kubeconfig`

2. **Create Kubernetes namespaces and secrets**

    Before deploying, create Kubernetes namespaces and secrets from the environment file:

    ```bash
    # Dev environment
    make k8s-create-namespace-dev
    make k8s-create-secrets-dev

    # Prod environment
    make k8s-create-namespace-prod
    make k8s-create-secrets-prod
    ```

3. **Deploy with Helm**

    Deploy the app on the cluster:
    ```bash
    # Dev environment
    make helm-install-dev

    # Prod environment
    make helm-install-prod
    ```

    > **Note:** After deployment, Kafka may take 2-3 minutes to fully initialize. During this time, API and consumer pods may show `CrashLoopBackOff` or `Error` status while waiting for Kafka to become available. This is expected behavior and the pods will automatically recover once Kafka is ready.


### Updating the Deployment with a new version of the app

1. **Update the application version in `pyproject.toml`:**
   ```toml
   version = "0.2.0"  # e.g., increment from 0.1.0
   ```

2. **(Optional) Update chart metadata in `scripts/helm/Chart.yaml`:**
   - **`appVersion`**: Update to match `pyproject.toml` for documentation purposes (e.g., `"0.2.0"`)
   - **`version`**: Only increment when you modify the Helm chart templates themselves (e.g., adding new deployments, changing resource limits in templates), not for application version updates
   
   Example:
   ```yaml
   apiVersion: v2
   name: dsl-bot-backend
   description: A Helm chart for KioskBot Backend Application
   type: application
   version: 0.1.0        # Chart version - increment only for template changes
   appVersion: "0.2.0"   # Application version - sync with pyproject.toml
   ```

3. **Update `.env.{ENV}`** with any new secrets or configuration changes (e.g., `REDIS_PASSWORD`, Langfuse keys).

4. **Build and push the new Docker image:**

   ```bash
   make build-image-{ENV}
   make push-image-{ENV}
   ```

5. **Upgrade the Helm release:**

   ```bash
   make helm-upgrade-{ENV}
   ```

   This also re-syncs the Kubernetes secret from `.env.{ENV}` automatically.

6. **Update APIM backend URL (always required after helm upgrade):**

   Every Helm upgrade may assign a new `EXTERNAL_IP` to the LoadBalancer service. APIM must be updated to point to the new IP, otherwise requests will fail.

   ```bash
   make update-apim-backend-url ENV={ENV}
   make terraform-plan-{ENV}
   make terraform-apply-{ENV}
   ```

   > **Note:** Skip step 6 only if you have verified that the LoadBalancer `EXTERNAL_IP` has not changed (e.g., a config-only upgrade with no service recreation).

The Makefile automatically reads the version from `pyproject.toml` and sets the image tag to `{VERSION}-{ENV}` (e.g., `0.2.0-dev`).

**What gets updated:**
- Both `api` and `kafka-consumer` use the same image, so both get updated together
- The Kubernetes secret is re-synced from `.env.{ENV}` on every `helm-upgrade`
- Kafka uses the official Apache Kafka image and won't change unless you modify `values-{ENV}.yaml`
- APIM backend URL must be re-pointed to the (potentially new) LoadBalancer IP via Terraform after every upgrade

### Updating Only Specific Components

**To update just Kafka version:**
```bash
# Edit scripts/helm/values-{ENV}.yaml
kafka:
  image:
    tag: "4.2.0"  # e.g., change from 4.1.0

# Apply the change
make helm-upgrade-{ENV}
```

**To update configuration (resources, replicas, etc.):**
```bash
# Edit scripts/helm/values-{ENV}.yaml
api:
  replicaCount: 3  # Scale from 1 to 3

# Apply the change
make helm-upgrade-{ENV}
```

### Rolling Back a Deployment

**1. View release history:**
```bash
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  helm history dsl-bot-backend-{ENV} -n dsl-bot-{ENV}
```

This shows all revisions with their status:
```
REVISION  STATUS      DESCRIPTION
1         superseded  Install complete
2         superseded  Upgrade complete
3         deployed    Upgrade complete
```

**2. Roll back to previous version:**
```bash
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  helm rollback dsl-bot-backend-{ENV} -n dsl-bot-{ENV}
```

**3. Roll back to specific revision number (e.g., 2):**
```bash
# Roll back to revision 2 specifically
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  helm rollback dsl-bot-backend-{ENV} 2 -n dsl-bot-{ENV}
```

### Upgrade vs Install

- **`helm install`** - Deploy for the first time (use `make helm-install-{ENV}`)
- **`helm upgrade`** - Update existing deployment (use `make helm-upgrade-{ENV}`)
- **`helm rollback`** - Revert to a previous version

### Uninstalling

**Uninstall the Helm release:**
```bash
# Dev
make helm-uninstall-dev

# Prod
make helm-uninstall-prod
```

**To completely clean up (optional):**
```bash
# Delete the secret too
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  kubectl delete secret dsl-bot-backend-{ENV}-secrets -n dsl-bot-{ENV}

# Delete the namespace (removes ALL resources in dsl-bot-{ENV} namespace)
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  kubectl delete namespace dsl-bot-{ENV}
```

### Troubleshooting

#### Check Pod Status
```bash
az aks get-credentials \
  --resource-group $(make terraform-output-var ENV=dev VAR=RESOURCE_GROUP_NAME) \
  --name $(make terraform-output-var ENV=dev VAR=AKS_CLUSTER_NAME) \
  --overwrite-existing

kubectl get pods -n dsl-bot-{ENV}
```

#### View Logs
```bash
# API logs
kubectl logs -n dsl-bot-{ENV} -l app.kubernetes.io/component=api

# Kafka logs
kubectl logs -n dsl-bot-{ENV} -l app.kubernetes.io/component=kafka

# Consumer logs
kubectl logs -n dsl-bot-{ENV} -l app.kubernetes.io/component=kafka-consumer
```

#### Check Services
```bash
kubectl get svc -n dsl-bot-{ENV}
```

#### Check Autoscaling Status

**View HPA status:**
```bash
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  kubectl get hpa -n dsl-bot-{ENV}
```

This shows current CPU/memory usage and replica count of all `dsl-bot-backend-{ENV}-api` pods:
```
NAME                       TARGETS                               MINPODS   MAXPODS   REPLICAS
dsl-bot-backend-{ENV}-api   cpu: 45%/70%, memory: 22%/80%        1         3         1
```

**View detailed HPA information:**
```bash
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  kubectl describe hpa dsl-bot-backend-{ENV}-api -n dsl-bot-{ENV}
```

> **Note:** Metrics may show `<unknown>` for the first 1-2 minutes after deployment while the metrics-server collects data.

#### Update Secrets

`make helm-upgrade-{ENV}` copies `.env.{ENV}` into the secret `dsl-bot-backend-{ENV}-secrets` on every run. To change only configuration (no new image), update `.env.{ENV}`, then sync the secret and restart the API:
```bash
KC=scripts/terraform/azure/outputs/{ENV}.kubeconfig
KUBECONFIG=$KC kubectl create secret generic dsl-bot-backend-{ENV}-secrets \
  --from-env-file=.env.{ENV} -n dsl-bot-{ENV} --dry-run=client -o yaml | KUBECONFIG=$KC kubectl apply -f -
KUBECONFIG=$KC kubectl rollout restart deployment/dsl-bot-backend-{ENV}-api -n dsl-bot-{ENV}
KUBECONFIG=$KC kubectl rollout status deployment/dsl-bot-backend-{ENV}-api -n dsl-bot-{ENV}
```
A restart alone does not pick up changes in `.env.{ENV}`: the pods read the Kubernetes secret, not the file.

#### View Secrets

**List all secrets in namespace:**
```bash
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  kubectl get secrets -n dsl-bot-{ENV}
```

**View secret details (base64 encoded):**
```bash
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  kubectl get secret dsl-bot-backend-{ENV}-secrets -n dsl-bot-{ENV} -o yaml
```

**Decode and view actual secret values:**
```bash
# All secrets decoded
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  kubectl get secret dsl-bot-backend-{ENV}-secrets -n dsl-bot-{ENV} -o json | \
  jq -r '.data | to_entries[] | "\(.key)=\(.value | @base64d)"'

# Single secret value
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  kubectl get secret dsl-bot-backend-{ENV}-secrets -n dsl-bot-{ENV} -o jsonpath='{.data.AZURE_OPENAI_API_KEY}' | base64 -d

# Pretty print all secrets
KUBECONFIG=scripts/terraform/azure/outputs/{ENV}.kubeconfig \
  kubectl get secret dsl-bot-backend-{ENV}-secrets -n dsl-bot-{ENV} -o json | \
  jq -r '.data | to_entries[] | "\(.key)=\(.value | @base64d)"' | sort
```

#### Preview Rendered YAML

To see what Helm will generate before deploying:

```bash
# Preview all templates
helm template dsl-bot-backend-{ENV} ./scripts/helm \
  --values ./scripts/helm/values-{ENV}.yaml \
  --set api.image.repository="your-registry.azurecr.io/dsl-bot-backend-api" \
  --set api.image.tag="{VERSION}-{ENV}" \
  --set kafkaConsumer.image.repository="your-registry.azurecr.io/dsl-bot-backend-api" \
  --set kafkaConsumer.image.tag="{VERSION}-{ENV}"

# Preview specific template
helm template dsl-bot-backend-{ENV} ./scripts/helm \
  --values ./scripts/helm/values-{ENV}.yaml \
  --show-only templates/api-deployment.yaml
```

</details>

## Docker

<details>
<summary>Click to expand</summary>

- The Docker Compose stack starts four services: `kafka`, `dsl-bot-backend-api`, `kafka-consumer`, and `redis`. Redis is required by the API for session storage — the API container will wait for Redis to be healthy before starting.

- Before building the docker image: 
    - update the image version in `pyproject.toml` under the `[project]` section as `version = "x.y.z"`.  

- Build the docker image:
    - For dev containers
        ```bash 
        make build-image-dev
        ```
    - For prod containers
        ```bash 
        make build-image-prod
        ```
- Run the Docker Compose service with the image version specified in `pyproject.toml`:
    - For dev containers
        ```bash 
        make compose-up-dev
        ```
    - For prod containers
        ```bash 
        make compose-up-prod
        ```

- Stop the Docker Compose service with the image version specified in `pyproject.toml`:
    - For dev containers
        ```bash 
        make compose-down-dev
        ```
    - For prod containers
        ```bash 
        make compose-down-prod
        ```

- Push the Docker image to Azure Container Registry (use username and password from the Access keys of the container registry):
    - For dev containers
        ```bash 
        make push-image-dev
        ```
    - For prod containers
        ```bash 
        make push-image-prod
        ```

</details>

## Testing
<details>
Pick the level that matches what you changed. Each level adds more real infrastructure.

| # | What | Frontend | Backend | Needs Azure | Command |
|---|------|----------|---------|-------------|---------|
| 1 | Fast checks | mocked | mocked | no | see [Fast checks](#1-fast-checks-no-azure) |
| 2 | Answer quality (Langfuse) | – | local container | yes (OpenAI, Search, Langfuse) | `make unit-tests CUSTOMER_NAME=bnf` |
| 3 | E2E, everything local | local | local container | yes (OpenAI, Search) | `make e2e-local2local ENV=dev` |
| 4 | E2E against **dev** | local | dev (AKS via APIM) | yes | `make e2e-local2remote ENV=dev` |
| 5 | E2E against **prod** | prod (GitHub Pages) | prod (AKS via APIM) | yes | `make e2e-remote2remote ENV=prod FRONTEND_URL=https://baas.dsl.unibe.ch` |
| 6 | Load | – | local or dev | yes | `make load-tests-dev` |

There is **no separate dev frontend deployment**. Dev is tested with a local frontend (level 4). Prod is tested with the deployed prod frontend (level 5). A local frontend cannot call the prod backend: the prod APIM only allows the origin `https://baas.dsl.unibe.ch` (CORS).

Before every deploy, run levels 1, 3 and 4 against dev. After a prod deploy, run level 5.

### Prerequisites (levels 2–6)

- `.env.dev` / `.env.prod` exist (see [Configure the environment variables](#configure-the-environment-variables)) and `BACKEND_URL` points at the right backend:
  - levels 4–6 for dev: the dev APIM URL, `https://apim-db-dev-001.azure-api.net/api`;
  - level 3 sets it to `http://localhost:8000` itself (see [Gotchas](#gotchas)).
- Docker is running.
- **Kafka must run locally even when testing a remote backend.** The test process imports the app, which connects to Kafka on import:
  ```bash
  make compose-up-dev      # or start only Kafka: docker compose --project-name dsl-bot-backend-dev up -d kafka
  ```
- `pnpm` is installed (the E2E targets start the frontend with it).
- Playwright's Chromium: `.venv/bin/python -m playwright install chromium` (level 3 does this for you).

### Options for the E2E targets (levels 3–5)

| Variable | Default | Meaning |
|----------|---------|---------|
| `E2E_CUSTOMER_ID` | `bnf` | Registry customer ID. The frontend is opened with `?customer_id=<id>`. |
| `FE_BRANCH` | `main` | Frontend branch the E2E targets clone from GitHub into `.tmp/e2e-frontend`. To test an unmerged frontend branch, push it first (pushing a feature branch does **not** deploy) and pass `FE_BRANCH=<branch>`. Not used by level 5. |
| `INTERACTIVE_LOGIN` | `true` | Opens a visible browser and waits for **you** to complete the Microsoft login (`bnf` requires login). With `false`, login-required tests are skipped. |
| `E2E_LOGIN_TIMEOUT_SECONDS` | `60` | How long the test waits for you to log in. |

Use `bnf` for E2E. `default` is a synthetic customer without a search index: sessions start, but every question fails with "index 'index_default' was not found".

When the backend returns an error during E2E, the request and response are saved in `tests/e2e/contract-snapshots/` for debugging.

---

### 1. Fast checks (no Azure)

Run on every change; they take seconds.

**Backend** API and customer-registry tests:
```bash
.venv/bin/pytest --noconftest tests/unit/test_customer_resolution_api.py \
  tests/unit/test_customer_registry.py tests/unit/test_customer_registry_provider.py
```
`--noconftest` skips `tests/conftest.py`, which imports the chatbot and therefore needs Kafka.

**Frontend** (in `dsl_bot_frontend`), Playwright with a mocked backend:
```bash
pnpm exec playwright test
pnpm check
```

### 2. Answer quality (Langfuse experiments)

Builds and starts the local containers, then runs the `langfuse`-marked tests. Results appear in Langfuse under **Experiments**.

Needs `make langfuse-port-forward-prod` running in another terminal, and `.env.dev` with `LANGFUSE_HOST=http://localhost:3000` and the `dev` project's keys (see [Langfuse → First-time setup, step 7](#first-time-setup)). `make unit-tests` starts the dev containers itself.
```bash
make unit-tests CUSTOMER_NAME=bnf                         # all suites
make unit-tests CUSTOMER_NAME=bnf SUITE=human_annotated   # one suite
```
The suites are the tests themselves: `pytest --collect-only -m langfuse tests/unit/` lists them. Correctness suites are declared in `CORRECTNESS_SUITES` in `tests/dataset_config.py`, each with its dataset and pass threshold (`None` = measure only, never fail).

Each run is named `<commit>[-dirty]-<UTC time>`, so a run belongs to one commit; `-dirty` means uncommitted changes were tested. To measure a change, commit it, run the suite, and compare the run with the previous one in Langfuse.

The Langfuse datasets must exist first (see [Assessment datasets](#assessment-datasets)):
- `make upload-human-annotations CUSTOMER_NAME=bnf`
- `make upload-ai-assessment-dataset CUSTOMER_NAME=bnf`
- `make generate-chatbot-regression-cases CUSTOMER_NAME=bnf` (needs user data)

To read a dataset or a run as an Excel file (saved under `tests/data/langfuse_datasets/` and `tests/data/langfuse_experiments/`, both excluded from Git):
```bash
make download-langfuse-dataset DATASET=bnf_human_annotated
make download-langfuse-experiment EXPERIMENT=<run name, e.g. 3a4cb6f-2026-12-17T13-35-44>
```

### 3. E2E: local frontend + local backend

```bash
make e2e-local2local ENV=dev                         # frontend from main
make e2e-local2local ENV=dev FE_BRANCH=DSLBOT-53     # an unmerged frontend branch
```
This target:
1. sets `BACKEND_URL=http://localhost:8000` in `.env.dev` (**permanently**, see [Gotchas](#gotchas));
2. clones the frontend (`FE_BRANCH`) and points it at the local backend;
3. builds and starts the backend containers;
4. starts the frontend on `http://localhost:5173`;
5. runs `tests/e2e/` with `?customer_id=$(E2E_CUSTOMER_ID)`.

The local backend still uses Azure OpenAI and Azure AI Search from `.env.dev`.

To stop a frontend left running after a failed test: `make stop-fe-local`.

### 4. E2E: local frontend + dev backend (main pre-prod check)

Deploy the backend to dev first (see [Helm](#helm)). This target only **tests**; it does not deploy anything.
```bash
# BACKEND_URL in .env.dev must be the dev APIM URL, not localhost
make e2e-local2remote ENV=dev
make e2e-local2remote ENV=dev FE_BRANCH=DSLBOT-53    # test a frontend branch against dev
```
The dev APIM allows the origin `http://localhost:5173`, so the local frontend can call the dev backend.

**Manual browser check against dev** (no Makefile, using your own frontend checkout):
```bash
cd ../dsl_bot_frontend
echo "PUBLIC_API=https://apim-db-dev-001.azure-api.net/api" > .env
pnpm dev --port 5173
```
Open `http://localhost:5173/?customer_id=bnf`: log in, ask a question, send feedback, log out and in again (the URL keeps `?customer_id=bnf`). `?customer_id=nope` and a URL without `customer_id` must show "der Kunde konnte nicht ermittelt werden" with copyable error details.

**Backend smoke test with curl:**
```bash
API=https://apim-db-dev-001.azure-api.net/api
curl -s -c c.txt "$API/initialize-agent?customer_id=bnf" | jq                         # 200, customer_name "bnf"
curl -s -o /dev/null -w '%{http_code}\n' "$API/initialize-agent?customer_id=nope"      # 404
curl -s -o /dev/null -w '%{http_code}\n' "$API/initialize-agent"                       # 422
curl -s "$API/customers/bnf/config" | jq                                               # only public fields
curl -s -b c.txt -X POST "$API/invoke-agent" -H 'Content-Type: application/json' \
  -d '{"text":"What is the email address of the BNF?"}' | jq .output
curl -s -b c.txt -X POST "$API/send-feedback" -H 'Content-Type: application/json' \
  -d '{"rating":1,"comments":"smoke test"}' | jq
```

### 5. E2E: prod frontend + prod backend

Run after a prod deploy. Nothing is deployed by this target.
```bash
make e2e-remote2remote ENV=prod FRONTEND_URL=https://baas.dsl.unibe.ch
```
The tests open the customer's registered `FRONTEND_ORIGIN` (for `bnf`: `https://baas.dsl.unibe.ch`) with `?customer_id=bnf`, using `BACKEND_URL` from `.env.prod`. The same curl smoke test works with `API=<prod APIM URL>`.

### 6. Load tests

Uses `BACKEND_URL` from `.env.dev` (local container or dev APIM), 10 users for 3 minutes:
```bash
make load-tests-dev        # then open http://localhost:8089 and start the test
```
Failures rising after a while are expected: APIM rate limits (`apim_*_rate_limit_calls` in `{ENV}.tfvars`) reset every minute.

Inspect scaling in dev afterwards:
```bash
KUBECONFIG=scripts/terraform/azure/outputs/dev.kubeconfig kubectl get hpa -n dsl-bot-dev
KUBECONFIG=scripts/terraform/azure/outputs/dev.kubeconfig kubectl get events -n dsl-bot-dev --sort-by='.lastTimestamp' | tail -30
```

---

### Gotchas

- **`e2e-local2local` rewrites `BACKEND_URL` in `.env.dev` to `http://localhost:8000` and does not restore it.** Afterwards, `e2e-local2remote` and `load-tests-dev` would silently test your local backend, and `helm-upgrade-dev` would copy the value into the dev Kubernetes secret. Before level 4, level 6 or a deploy, set `BACKEND_URL` in `.env.dev` back to the dev APIM URL by hand. Get the value with:
  ```bash
  make terraform-workspace-dev && make terraform-output-var VAR=BACKEND_URL
  ```
  Do **not** use `make write-output-to-env-dev` for this: it rebuilds `.env.dev` from `.env.dev.example` and resets non-Azure values such as the Langfuse keys.
- The E2E targets test the frontend **from GitHub** (`FE_BRANCH`), not your local `dsl_bot_frontend` checkout. Unpushed frontend changes are not tested.
- A local frontend cannot test the prod backend (prod APIM CORS allows only `https://baas.dsl.unibe.ch`).
- `default` has no search index; use `bnf` for anything that asks a question.

</details>

## Run the demo
<details>
<summary>Click to expand</summary>


- Go to the root of this project and activate the virtual environment:

```bash 
source .venv/bin/activate
```

- Run the demo. `CUSTOMER_NAME` is required and must be a registry customer ID whose search index exists (e.g. `bnf`; `default` has no index):
```bash
make run-demo CUSTOMER_NAME=bnf
```

</details>


## Interact with the API
<details>
<summary>Click to expand</summary>

Session identity is managed entirely via a **`session_id` cookie** set by the backend.
The browser (or `curl --cookie-jar`) stores and re-sends the cookie automatically, so
no `session_id` field is needed in request bodies.

- Start the docker containers: 
```bash
make compose-up-dev
```

- Start a session (the backend sets a `session_id` cookie in the response):
```bash
curl -s -c cookies.txt "http://127.0.0.1:8000/initialize-agent?customer_id=default" | jq .
```

curl -s -c cookies.txt "https://apim-db-dev-001.azure-api.net/api/initialize-agent?customer_id=bnf" | jq .
curl -s -b cookies.txt -X POST "https://apim-db-dev-001.azure-api.net/api/invoke-agent" -H "Content-Type: application/json" -d '{"text":"What is the email address of the BNF?"}' | jq .

- Start a session for a specific customer (e.g. bnf). There is no fallback: an unknown `customer_id` returns 404, an inactive one 403:
```bash
curl -s -c cookies.txt "http://127.0.0.1:8000/initialize-agent?customer_id=bnf" | jq .
```

- Get a customer's public, frontend-safe configuration:
```bash
curl -s "http://127.0.0.1:8000/customers/bnf/config" | jq .
```

- Interact with the Agent (cookie is sent automatically via `-b cookies.txt`):
```bash
curl -s -b cookies.txt -X POST "http://127.0.0.1:8000/invoke-agent" -H "Content-Type: application/json" -d '{"text":"What is the email address of the BNF?"}' | jq .
```

```bash
curl -s -b cookies.txt -X POST "http://127.0.0.1:8000/invoke-agent" -H "Content-Type: application/json" -d '{"text":"Where it is located?"}' | jq .
```

- Send feedback:
```bash
curl -s -b cookies.txt -X POST "http://127.0.0.1:8000/send-feedback" -H "Content-Type: application/json" -d '{"rating":1,"comments":"Works well"}' | jq .
```

</details>


## Release process
<details>
<summary>Create a new release</summary>

1. **Freeze the main branch**: Notify the team that the main branch is frozen. No merges are allowed until the release is complete.
2. **Update version**: Update the version number in pyproject.toml. We use major.minor.patch versioning.
3. **Provision the Infrastructure for Dev Environment**: 
    1. If the infrastructure is not already present, follow the steps mentioned in [Terraform](#terraform) and in [Helm](#helm)
    2. Ensure that the index is correctly populated by using the steps mentioned in [ETL](#etl-pipeline-for-azure-search) Pipeline for Azure Search
4. **Local Tests** (see [Testing](#testing)): levels 1 (fast checks), 2 (answer quality), 3 (E2E local frontend + local backend) and 6 (load, local backend).
5. **Remote Tests**: deploy to dev ([Deploy a new version to dev](#deploy-a-new-version-to-dev)), then levels 4 (E2E local frontend + dev backend) and 6 (load, dev backend).
6. **Handle test results**:
    1. If tests fail: Fix issues locally, then repeat steps 3–6.
    2. If tests pass: Go ahead with the prod release. 
7. **Prod**: [Promote to prod](#promote-to-prod), then level 5 (E2E prod frontend + prod backend).
8. **Create the Github Release**: Create a new release on GitHub with the same version as in `pyproject.toml`. Note that the `Generate Release Notes` workflow will generate the release notes after the new release is created.
9. **Destroy the dev environment using Terraform instructions.**
10. **Unfreeze the main branch**: Inform the team that the main branch is unfrozen and merges can resume.


</details>

## Kafka
<details>
<summary>Click to expand</summary>

- Kafka is used to stream chatbot logs in JSON format, which are then persisted to Azure Blob Storage. The target container for these logs is specified by the `AZURE_CONTAINER_STORAGE_NAME` environment variable.

- Each log entry produced by `/invoke-agent` includes two ISO-8601 timestamps:
  - `request_received_at` — when the backend received the user's message (equivalent to when the user clicked send)
  - `response_generated_at` — when the agent finished generating the answer

- The Kafka broker and Kafka consumer are both defined as services in the Docker Compose file. To start these services, follow the instructions in the [Docker](#docker) section.

- To inspect messages in the Kafka broker queue, run:

```bash
docker exec -it dsl-bot-backend-dev-kafka-1 /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server localhost:9094 --topic chatbot_logs --from-beginning
```

</details>

## Others
<details>
<summary>Click to expand</summary>

- Name the branch with the name of the ticket you are working on. For instance, if you are working on the `KB-3` ticket, name the branch `KB-3`:

```bash 
git checkout -b KB-3
```

- When committing changes to your branch, use the key in your commit message to link those commits to the development panel in your Jira work item. For example: 

```bash
git commit -m "KB-3 <summary of commit>"
```

</details>
