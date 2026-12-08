#!/usr/bin/env bash
# Deploys clidp onto the shared platform as a deployment stack into rg-clidp-run:
#   1. builds the API and web images with `az acr build` on the shared registry
#   2. reuses (or, on the very first deploy, generates) the app secrets so sessions stay valid
#   3. deploys infra/main.bicep (storage, Cosmos DB serverless, 3 Container Apps, seed job, hub RBAC, budget)
#   4. registers the Content Understanding model defaults on the shared hub account
#   5. runs the one-time seed job (custom analyzers + demo users/processes) on the first deploy
# Safe to re-run: secrets are read back from Azure, never regenerated.
#
# Needs: `az login` (Owner on the subscription), git, curl, openssl, and the platform values:
#   PLATFORM_ACR, PLATFORM_ACR_RESOURCE_GROUP, PLATFORM_CONTAINER_APP_ENV_ID
# Optional:
#   AZURE_SUBSCRIPTION_ID  passed as --subscription to every az call (never runs `az account set`)
#   API_IMAGE / WEB_IMAGE  full image references; skips the corresponding build
#   SEED=auto|always|skip  auto (default) seeds only if the seed job never succeeded
#   HUB_ACCOUNT, HUB_RESOURCE_GROUP, CU_ENDPOINT  override the shared Foundry hub defaults below
set -euo pipefail
cd "$(dirname "$0")/.."

export PYTHONUTF8=1 PYTHONIOENCODING=utf-8  # az streams build logs with non-cp1252 characters; avoids a crash on Windows
SUB="${AZURE_SUBSCRIPTION_ID:-}"
az() { command az "$@" ${SUB:+--subscription "$SUB"}; }

req() { sed -n "s/^$1: *//p" .platform/request.yaml | head -1 | tr -d '"' | tr -d '\r'; }
APP="$(req app)"; CLASS="$(req class)"; OWNER="$(req owner)"; LOCATION="${LOCATION:-$(req location)}"
if [ "$CLASS" = "run" ]; then LIFECYCLE="$(req review_on)"; TAG_NAME=reviewOn; else LIFECYCLE="$(req expires_on)"; TAG_NAME=expiresOn; fi
RG="rg-${APP}-${CLASS}"; STACK="stack-${APP}-${CLASS}"
SEED="${SEED:-auto}"
HUB_ACCOUNT="${HUB_ACCOUNT:-aif-hub-eastus2-35a54}"
HUB_RESOURCE_GROUP="${HUB_RESOURCE_GROUP:-rg-hub-eastus2}"
CU_ENDPOINT="${CU_ENDPOINT:-https://${HUB_ACCOUNT}.services.ai.azure.com/}"
CU_API_VERSION="2025-11-01"   # the version apps/api/app/cu/client.py uses
CU_MODEL_DEPLOYMENT="gpt-4.1-mini"
BUDGET_EMAIL="${BUDGET_EMAIL:-$OWNER}"

# `az containerapp` (secrets, seed job) comes from an extension.
if ! az extension show --name containerapp >/dev/null 2>&1; then
  PIP_REQUIRE_VIRTUALENV=0 command az extension add --name containerapp --yes --only-show-errors
fi

for v in PLATFORM_ACR PLATFORM_ACR_RESOURCE_GROUP PLATFORM_CONTAINER_APP_ENV_ID; do
  [ -n "${!v:-}" ] || { echo "missing $v" >&2; exit 1; }
done
[ -n "$LIFECYCLE" ] || { echo "$TAG_NAME is missing from .platform/request.yaml" >&2; exit 1; }
if [ "$CLASS" != "run" ] && [[ "$(date -u +%F)" > "$LIFECYCLE" ]]; then
  echo "$APP ($CLASS) expired on $LIFECYCLE; extend expires_on or remove the app" >&2; exit 1
fi

# The platform creates and tags this group; create it only when it is missing (for example for a proof).
if [ "$(az group exists --name "$RG")" != "true" ]; then
  az group create --name "$RG" --location "$LOCATION" --output none \
    --tags app="$APP" class="$CLASS" owner="$OWNER" "$TAG_NAME=$LIFECYCLE" managedBy=bicep SecurityControl=Ignore
fi

# ---- 1. images ----------------------------------------------------------------------------------
if git diff --quiet HEAD 2>/dev/null && [ -z "$(git ls-files --others --exclude-standard 2>/dev/null)" ]; then
  TAG="$(git rev-parse --short HEAD)"
else
  TAG="$(git rev-parse --short HEAD 2>/dev/null || echo local)-$(date -u +%Y%m%d%H%M%S)"
fi
build() { # name dockerfile [build-args...]
  local name="$1" file="$2"; shift 2
  local args=(); for a in "$@"; do args+=(--build-arg "$a"); done
  # A clean tree has a stable tag (the git SHA): reuse the image if the registry already has it.
  if [[ "$TAG" != *-* ]] && az acr repository show --name "$PLATFORM_ACR" --image "$name:$TAG" >/dev/null 2>&1; then
    echo "Image $name:$TAG already in $PLATFORM_ACR; skipping build" >&2; return 0
  fi
  echo "Building $PLATFORM_ACR.azurecr.io/$name:$TAG" >&2
  # --no-logs: streaming the Next.js build log crashes az on Windows consoles (cp1252); poll the run instead.
  local run status
  run="$(az acr build --registry "$PLATFORM_ACR" --image "$name:$TAG" --file "$file" "${args[@]}" --no-logs \
    --query runId -o tsv . | tr -d '\r')"
  [ -n "$run" ] || { echo "could not queue the image build for $name" >&2; exit 1; }
  for _ in $(seq 1 120); do
    status="$(az acr task show-run --registry "$PLATFORM_ACR" --run-id "$run" --query status -o tsv | tr -d '\r')"
    case "$status" in
      Succeeded) echo "  $name build $run: Succeeded" >&2; return 0 ;;
      Failed|Canceled|Error|Timeout) echo "image build $run for $name: $status (az acr task logs -r $PLATFORM_ACR --run-id $run)" >&2; exit 1 ;;
    esac
    sleep 10
  done
  echo "image build $run for $name did not finish in time" >&2; exit 1
}
if [ -z "${API_IMAGE:-}" ]; then
  build "${APP}-api" apps/api/Dockerfile INSTALL_AZURE_CLI=false
  API_IMAGE="$PLATFORM_ACR.azurecr.io/${APP}-api:$TAG"
fi
if [ -z "${WEB_IMAGE:-}" ]; then
  # The browser only talks to the web app's own /api-proxy route (same origin), so the build-time value is the proxy prefix.
  build "${APP}-web" apps/web/Dockerfile NEXT_PUBLIC_API_BASE_URL=/api-proxy
  WEB_IMAGE="$PLATFORM_ACR.azurecr.io/${APP}-web:$TAG"
fi

# ---- 2. stable secrets --------------------------------------------------------------------------
API_APP="ca-${APP}-api"; SEED_JOB="job-${APP}-seed"
app_secret() { az containerapp secret list --name "$API_APP" --resource-group "$RG" --show-values \
  --query "[?name=='$1'].value | [0]" -o tsv 2>/dev/null | tr -d '\r' || true; }
job_secret() { az containerapp job secret list --name "$SEED_JOB" --resource-group "$RG" --show-values \
  --query "[?name=='$1'].value | [0]" -o tsv 2>/dev/null | tr -d '\r' || true; }
gen_pw() { openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 20; }
# Secrets are generated only when the app does not exist yet. If the app exists but a secret cannot be read
# (transient az error), stop instead of silently generating a new one (a new JWT secret logs everyone out).
APP_EXISTS="$(az containerapp show --name "$API_APP" --resource-group "$RG" --query name -o tsv 2>/dev/null | tr -d '\r' || true)"
keep_or_gen() { # existing-value generator-function
  if [ -n "$1" ] && [ "$1" != "None" ]; then printf '%s' "$1"; return 0; fi
  if [ -n "$APP_EXISTS" ]; then echo "$API_APP exists but a secret could not be read; refusing to regenerate it. Retry." >&2; exit 1; fi
  "$2"
}
gen_hex() { openssl rand -hex 32; }
JWT_SECRET="$(keep_or_gen "$(app_secret jwt-secret)" gen_hex)"
SERVICE_API_TOKEN="$(keep_or_gen "$(app_secret service-api-token)" gen_hex)"
EXISTING_ADMIN_PW="$(job_secret demo-it-admin-password)"
DEMO_IT_ADMIN_PASSWORD="$(keep_or_gen "$EXISTING_ADMIN_PW" gen_pw)"
DEMO_REVIEWER_PASSWORD="$(keep_or_gen "$(job_secret demo-reviewer-password)" gen_pw)"
DEMO_END_USER_PASSWORD="$(keep_or_gen "$(job_secret demo-end-user-password)" gen_pw)"
FIRST_DEPLOY=false
if [ -z "$EXISTING_ADMIN_PW" ] || [ "$EXISTING_ADMIN_PW" = "None" ]; then FIRST_DEPLOY=true; fi

# ---- 3. stack -----------------------------------------------------------------------------------
PARAMS="$(mktemp)"; trap 'rm -f "$PARAMS"' EXIT
cat > "$PARAMS" <<JSON
{
  "\$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
  "contentVersion": "1.0.0.0",
  "parameters": {
    "appName": {"value": "$APP"},
    "appClass": {"value": "$CLASS"},
    "owner": {"value": "$OWNER"},
    "lifecycleDate": {"value": "$LIFECYCLE"},
    "apiImage": {"value": "$API_IMAGE"},
    "webImage": {"value": "$WEB_IMAGE"},
    "acrName": {"value": "$PLATFORM_ACR"},
    "acrResourceGroup": {"value": "$PLATFORM_ACR_RESOURCE_GROUP"},
    "containerAppEnvironmentId": {"value": "$PLATFORM_CONTAINER_APP_ENV_ID"},
    "hubAccountName": {"value": "$HUB_ACCOUNT"},
    "hubResourceGroup": {"value": "$HUB_RESOURCE_GROUP"},
    "cuEndpoint": {"value": "$CU_ENDPOINT"},
    "cuModelDeployment": {"value": "$CU_MODEL_DEPLOYMENT"},
    "jwtSecret": {"value": "$JWT_SECRET"},
    "serviceApiToken": {"value": "$SERVICE_API_TOKEN"},
    "demoItAdminEmail": {"value": "it-admin@${APP}.example.com"},
    "demoReviewerEmail": {"value": "reviewer@${APP}.example.com"},
    "demoEndUserEmail": {"value": "end-user@${APP}.example.com"},
    "demoItAdminPassword": {"value": "$DEMO_IT_ADMIN_PASSWORD"},
    "demoReviewerPassword": {"value": "$DEMO_REVIEWER_PASSWORD"},
    "demoEndUserPassword": {"value": "$DEMO_END_USER_PASSWORD"},
    "budgetContactEmail": {"value": "$BUDGET_EMAIL"}
  }
}
JSON
PARAMS_PATH="$PARAMS"; if command -v cygpath >/dev/null 2>&1; then PARAMS_PATH="$(cygpath -m "$PARAMS")"; fi  # native az on Windows
az stack group create --name "$STACK" --resource-group "$RG" \
  --template-file infra/main.bicep --parameters "@$PARAMS_PATH" \
  --action-on-unmanage deleteAll --deny-settings-mode none --yes --output none
WEB_URL="$(az stack group show --name "$STACK" --resource-group "$RG" --query "outputs.webUrl.value" -o tsv | tr -d '\r')"

# ---- 4. Content Understanding model defaults on the shared hub account ---------------------------
# CU needs a model-name -> deployment mapping per account (PATCH /contentunderstanding/defaults). The account is
# shared by every app on the hub; merge-patch only adds/updates these keys and leaves the others alone.
CU_URL="${CU_ENDPOINT%/}/contentunderstanding/defaults?api-version=$CU_API_VERSION"
cu_token() { az account get-access-token --resource https://cognitiveservices.azure.com --query accessToken -o tsv | tr -d '\r'; }
set_cu_defaults() {
  local body out
  out="$(mktemp)"
  body='{"modelDeployments":{"gpt-4.1":"gpt-4.1","gpt-4.1-mini":"gpt-4.1-mini","text-embedding-3-large":"text-embedding-3-large"}}'
  # The Cognitive Services Contributor assignment can take a few minutes to reach the data plane.
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    code="$(curl -s -o "$out" -w '%{http_code}' -X PATCH "$CU_URL" \
      -H "Authorization: Bearer $(cu_token)" -H 'Content-Type: application/merge-patch+json' -d "$body")"
    if [ "$code" = "200" ]; then echo "CU defaults registered: $(cat "$out")"; rm -f "$out"; return 0; fi
    echo "CU defaults PATCH returned HTTP $code (attempt $attempt): $(cat "$out")" >&2; sleep 30
  done
  rm -f "$out"; return 1
}
set_cu_defaults
echo "CU defaults now: $(curl -s -H "Authorization: Bearer $(cu_token)" "$CU_URL")"

# ---- 5. one-time seed ---------------------------------------------------------------------------
run_seed=false
case "$SEED" in
  always) run_seed=true ;;
  skip) ;;
  auto)
    ok_count="$(az containerapp job execution list --name "$SEED_JOB" --resource-group "$RG" \
      --query "length([?properties.status=='Succeeded'])" -o tsv 2>/dev/null | tr -d '\r' || echo 0)"
    if [ "${ok_count:-0}" = "0" ]; then run_seed=true; fi ;;
esac
if [ "$run_seed" = true ]; then
  echo "Starting the seed job (trains analyzers, creates demo users/processes, runs the sample documents)..."
  EXEC="$(az containerapp job start --name "$SEED_JOB" --resource-group "$RG" --query name -o tsv | tr -d '\r')"
  for _ in $(seq 1 120); do
    STATUS="$(az containerapp job execution show --name "$SEED_JOB" --resource-group "$RG" --job-execution-name "$EXEC" \
      --query properties.status -o tsv | tr -d '\r')"
    echo "  seed job $EXEC: $STATUS"
    case "$STATUS" in
      Succeeded) break ;;
      Failed|Stopped|Degraded) echo "seed job $STATUS; see its console logs in the shared Log Analytics workspace (ContainerAppConsoleLogs_CL)" >&2; exit 1 ;;
    esac
    sleep 30
  done
fi

echo
echo "Web: $WEB_URL"
if [ "$FIRST_DEPLOY" = true ]; then
  echo
  echo "Demo logins (printed once, generated on this first deploy; kept as secrets on $SEED_JOB):"
  echo "  IT Admin  it-admin@${APP}.example.com   $DEMO_IT_ADMIN_PASSWORD"
  echo "  Reviewer  reviewer@${APP}.example.com   $DEMO_REVIEWER_PASSWORD"
  echo "  End User  end-user@${APP}.example.com   $DEMO_END_USER_PASSWORD"
  echo "Read them again later with: az containerapp job secret list -n $SEED_JOB -g $RG --show-values"
fi
