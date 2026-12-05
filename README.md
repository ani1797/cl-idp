# Canada Life IDP

Canada Life IDP (Intelligent Document Processing) is a monorepo with a
FastAPI backend, a Next.js frontend, and local Azure-compatible emulators
for development. The frontend implements the "Canada Life IDP Platform"
design system — see `docs/spec/design-system.md`.

## Repository layout

- `apps/api` — uv-managed FastAPI backend (trigger/query API) and the queue
  worker (`app/worker`, run as `python -m app.worker.main`)
- `apps/web` — Next.js App Router frontend with Tailwind + shadcn/ui
- `packages/shared` — generated OpenAPI TypeScript client, shared by `apps/web`
- `infra` — Bicep for the Azure deployment on the shared platform
  (see [Run on the platform](#run-on-the-platform)); `infra/grafana` only holds
  the dashboards the local Docker Compose stack provisions
- `scripts` — `deploy.sh` / `destroy.sh` for the platform deployment

See [`docs/ENV.md`](./docs/ENV.md) for every environment variable each app
reads, in local dev, Docker Compose, and Azure production.

## Quickstart

### Option 1: Dev Container

1. Open the repository in VS Code.
2. Reopen in the provided dev container.
3. Ensure Content Understanding settings are available either in
   `apps/api/.env` or a repo-root `.env` copied from `.env.example` and
   filled in with real `CU_*` values. If your Azure AI resource has
   `disableLocalAuth=true`, make sure you are already signed in with
   `az login`; the containerized workflow below reuses that host Azure CLI
   session by mounting `~/.azure` read-only into the API/worker containers.
4. After the post-create step finishes, run:

   ```bash
   docker compose up -d
   ```

### Option 2: Local machine

1. Install Docker, Python 3.12+, `uv`, Node.js 24+, and npm.
2. Provide Content Understanding configuration:

   ```bash
   # If you already have apps/api/.env with real values, keep using it.
   # Otherwise:
   cp .env.example .env
   ```

   Before starting the API, replace the blank `CU_ENDPOINT` and
   `CU_MODEL_DEPLOYMENT` values in `.env`. Leave `CU_API_KEY` blank if
   you will authenticate with `az login` instead.

3. Start local dependencies:

   ```bash
   docker compose up -d
   ```

   This default command intentionally starts only the local dependency
   services (MongoDB, Cosmos DB Emulator, Azurite, Mailpit). MongoDB is the
   default datastore (`DB_BACKEND=mongo`); the Cosmos DB Emulator is kept
   running alongside it as a config-selectable fallback (`DB_BACKEND=cosmos`).
   This remains the recommended setup for the existing host-process
   API/worker/web workflow below.

## Run the API

```bash
cd apps/api
uv sync --dev
uv run uvicorn app.main:app --reload --port 8000
```

Health check:

```bash
curl http://localhost:8000/healthz
```

## Run the worker

This is required for uploads to progress from `queued`/`running` to a
terminal state.

```bash
cd apps/api
uv run python -m app.worker.main
```

## Run the web app

```bash
cd apps/web
npm install
npm run dev
```

Open <http://localhost:3000>.

## Optional: run the full stack in Docker Compose

Use the opt-in `app` profile when you want API, worker, and web containerized
alongside the existing emulators:

```bash
cp .env.example .env
```

Populate `CU_ENDPOINT` and `CU_MODEL_DEPLOYMENT` in the repo-root `.env`
(or `apps/api/.env`). Then choose one CU auth path:

- **Recommended for local dev / this repo's current Azure resource**:
  run `az login` on the host first. The Compose `app` profile mounts the
  host's `~/.azure` directory read-only into the API and worker containers and
  installs Azure CLI in the image so `DefaultAzureCredential` /
  `AzureCliCredential` inside the containers can reuse that login.
- API keys are not supported: the app authenticates to Content Understanding
  with Entra ID only (`az login` locally, a managed identity on Azure).

Then build and start the full stack:

```bash
docker compose --profile app up -d --build
docker compose ps
curl http://localhost:8000/healthz
curl -I http://localhost:3000/
```

A one-shot `seed` container runs automatically on every `up` (after `api`
is healthy and `worker` has started): it trains/updates the custom Content
Understanding analyzers and seeds the three demo business processes (see
`DEMO.md` section 2 for exactly what gets created). It's idempotent —
existing processes/jobs are reused rather than duplicated — so you can
safely run `docker compose --profile app up -d` again at any time. Watch
its progress with `docker compose logs -f seed`; it can take several
minutes the first time since it trains real analyzers against Azure AI
Content Understanding.

Open <http://localhost:3000>.

Notes:

- `NEXT_PUBLIC_API_BASE_URL` and `WEB_ORIGIN` stay host-facing
  (`http://localhost:8000` / `http://localhost:3000`) even in containers,
  because the browser still connects from the host machine.
- The API/worker/seed containers mount `${HOME}/.azure` read-only and copy
  it into the container's writable Azure CLI config directory at startup.
  If `az login` works on the host but CU auth fails in containers, verify
  that the mount exists and that the container user is still `root` with
  home directory `/root`.
- The web image bakes `NEXT_PUBLIC_API_BASE_URL` in at build time. If you
  change it, rebuild with `docker compose --profile app up -d --build`.
- Stop the containerized app stack with `docker compose --profile app down`.
- In CI/production you would normally use a service principal via
  `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET`, and `AZURE_TENANT_ID` rather than
  mounting a host Azure CLI session.

## Run on the platform

The Azure deployment runs on the shared MCAP platform (Container Apps
consumption environment, shared registry and Foundry hub). One command builds and
deploys everything into the platform-created resource group `rg-clidp-run`:

```bash
export AZURE_SUBSCRIPTION_ID=<subscription id>          # optional; passed to every az call
export PLATFORM_ACR=<shared registry name>
export PLATFORM_ACR_RESOURCE_GROUP=<its resource group>
export PLATFORM_CONTAINER_APP_ENV_ID=<resource id of the shared Container Apps environment>
scripts/deploy.sh
```

Needs `az login` (Owner on the subscription), git, curl and openssl; the script installs
the `containerapp` az extension if it is missing.

What it creates (Bicep deployment stack `stack-clidp-run`, see `infra/`):

| Resource | Notes |
| --- | --- |
| `ca-clidp-web` | Next.js, **external ingress**, 0.25 vCPU / 0.5 Gi, min 1 replica. The only public endpoint; proxies `/api-proxy/*` to the API server-side. |
| `ca-clidp-api` | FastAPI, **internal ingress**, 0.5 vCPU / 1 Gi, min 1 replica. |
| `ca-clidp-worker` | Same image as the API (`python -m app.worker.main`), 0.5 vCPU / 1 Gi, scales 0 to 3 on the `jobs` storage queue (KEDA, managed identity); 300 s termination grace, SIGTERM finishes the in-flight message. |
| `job-clidp-seed` | Manual Container Apps job: trains the custom analyzers (`clidp_*`) and seeds demo users, processes and sample documents. Run once (first deploy); `SEED=always scripts/deploy.sh` reruns it. |
| Storage account | Standard_LRS, shared-key access off. Blob container `documents` (7-day soft delete) and queue `jobs`. |
| Cosmos DB for NoSQL | Serverless, local auth off. Database `enterprise-idp` with `processes`, `jobs`, `users` created by Bicep; the app uses `DB_BACKEND=cosmos` with `COSMOS_ENDPOINT` and its managed identity (Cosmos DB Built-in Data Contributor). |
| `id-clidp-run` | One user-assigned identity: AcrPull on the shared registry, Blob/Queue Data Contributor on the storage account, Cosmos data role, and Cognitive Services User + Contributor on the shared hub account (`aif-hub-eastus2-35a54`). |
| Budget | $40 per month on the resource group, alerts at 80 % actual and 100 % forecast. |

Not used: Key Vault, Managed Grafana, Communication Services email, private endpoints/VNet, the Functions
worker, per-app Log Analytics/App Insights. Review-notification email is off (`SMTP_HOST` is unset, the worker
logs that it skips it). The Foundry judge is off (`JUDGE_ENABLED=false`).

Behaviour worth knowing:

- **Secrets.** `JWT_SECRET` and `SERVICE_API_TOKEN` are generated once and read back from the Container App secrets on every
  later deploy (a new `JWT_SECRET` would log everyone out). The three demo logins are generated on the first deploy and
  printed once; read them again with
  `az containerapp job secret list -n job-clidp-seed -g rg-clidp-run --show-values`.
- **Content Understanding.** Uses the shared hub account with Entra auth only. `deploy.sh` merges the model mapping
  (`gpt-4.1`, `gpt-4.1-mini`, `text-embedding-3-large`) into the account's `/contentunderstanding/defaults` and prints the result.
  Custom analyzers are prefixed (`CU_ANALYZER_PREFIX=clidp_`; CU analyzer IDs cannot contain `-`) and the API only lists custom
  analyzers with that prefix, so other apps on the same account do not show up.
- **Public network access.** Storage and Cosmos DB are reachable over the public internet and protected by Entra RBAC only.
  The resources carry `SecurityControl=Ignore`, which the MCAP tenant automation needs to leave public access on; the
  platform request (`.platform/request.yaml`) sets `security_control_ignore: true` for the same reason.
- **Data.** Storage and Cosmos live in the stack: `scripts/destroy.sh` **deletes them with all uploaded documents and
  results**. `scripts/destroy.sh --dry-run` lists what would go. The shared hub account's analyzers are not removed.
- **Idempotent.** `scripts/deploy.sh` can be re-run at any time; images are rebuilt only when the tree changed (the tag is the git SHA).
- **Cost.** Roughly $24 per month: web (always on) + API (always on) at consumption prices, worker only while jobs run,
  Cosmos serverless and storage at demo volumes, and Content Understanding pay-per-page on top (the dominant, usage-driven part).
