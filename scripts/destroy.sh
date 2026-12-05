#!/usr/bin/env bash
# Tears the app down: deletes the deployment stack and everything it created, INCLUDING the storage account
# (uploaded documents, job queue) and the Cosmos DB account (all processes, jobs, users). That data is gone.
# A resource group the platform created is left for the platform: remove apps/<app>.yaml there to delete it.
# A group this repo created itself is deleted too.
# Custom analyzers on the shared hub's Content Understanding account (clidp_*, idp_*) are not touched.
#   scripts/destroy.sh --dry-run   lists what would be deleted
set -euo pipefail
cd "$(dirname "$0")/.."
SUB="${AZURE_SUBSCRIPTION_ID:-}"
az() { command az "$@" ${SUB:+--subscription "$SUB"}; }
req() { sed -n "s/^$1: *//p" .platform/request.yaml | head -1 | tr -d '"' | tr -d '\r'; }
APP="$(req app)"; CLASS="$(req class)"
RG="rg-${APP}-${CLASS}"; STACK="stack-${APP}-${CLASS}"
if [ "${1:-}" = "--dry-run" ]; then
  echo "Would delete stack $STACK (action-on-unmanage deleteAll) in $RG, including:"
  az stack group show --name "$STACK" --resource-group "$RG" --query "resources[].id" -o tsv
  exit 0
fi
az stack group delete --name "$STACK" --resource-group "$RG" --action-on-unmanage deleteAll --yes
if [ "$(az group show --name "$RG" --query tags.managedBy -o tsv 2>/dev/null)" = "opentofu" ]; then
  echo "$RG is managed by the platform repo; remove apps/$APP.yaml there to delete it."
else
  az group delete --name "$RG" --yes
fi
