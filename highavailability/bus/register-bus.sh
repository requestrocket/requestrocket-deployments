#!/usr/bin/env bash
# Tell the control plane where Redis is. Run this once, and again if the URL changes.
# The data plane instances read the URL back on their next sync.
set -euo pipefail

cd "$(dirname "$0")"

if [ ! -f bus.env ]; then
  echo "Copy bus.env.example to bus.env and fill it in"
  exit 1
fi

set -a
# shellcheck disable=SC1091
source bus.env
set +a

if [ ! -f secrets/api_key ]; then
  echo "Put the bus deployment token in secrets/api_key"
  exit 1
fi

: "${CONTROL_PLANE:?CONTROL_PLANE is required}"
: "${CLIENT_ID:?CLIENT_ID is required}"
: "${DEPLOYMENT_ID:?DEPLOYMENT_ID is required}"
: "${REDIS_URL:?REDIS_URL is required}"

BUS_KEY="$(tr -d '[:space:]' < secrets/api_key)"

curl -sf -X POST \
  "${CONTROL_PLANE}/api/clients/${CLIENT_ID}/deployments/${DEPLOYMENT_ID}/sync" \
  -H "Authorization: ${BUS_KEY}" \
  -H "Content-Type: application/json" \
  -H "requestrocket-edge-version: 1" \
  -d "{\"deploymentReportedUrl\":\"${REDIS_URL}\",\"deploymentReportedVersion\":\"bus\"}"

echo
echo "Bus registered at ${REDIS_URL}"
