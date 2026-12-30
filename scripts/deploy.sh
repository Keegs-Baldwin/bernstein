#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

# Passwords: exported variables first, then the .env file (not committed)
if [[ -f .env ]]; then
  exported_postgres=${POSTGRES_PASSWORD:-}
  exported_redis=${REDIS_PASSWORD:-}
  source .env
  POSTGRES_PASSWORD=${exported_postgres:-${POSTGRES_PASSWORD:-}}
  REDIS_PASSWORD=${exported_redis:-${REDIS_PASSWORD:-}}
fi
: "${POSTGRES_PASSWORD:?is not set: export it or put it in .env (see README)}"
: "${REDIS_PASSWORD:?is not set: export it or put it in .env (see README)}"

source scripts/azure.env
ACR="${AZ_ACR_NAME}.azurecr.io"
source scripts/tags.sh

# Create or update a Secret, but never change the value of an existing one:
# Redis reads its password only at startup and Postgres stores it in its
# database, so a different value would break the running app.
apply_secret() {
  local name=$1 key=$2 value=$3 current
  current=$(kubectl get secret "$name" -n bernstein -o jsonpath="{.data.$key}" 2>/dev/null | base64 -d || true)
  if [[ -n "$current" && "$current" != "$value" ]]; then
    echo "error: secret $name already exists with a different $key." >&2
    echo "Use the password of the current deployment (see README to change it)." >&2
    exit 1
  fi
  kubectl create secret generic "$name" --namespace bernstein \
    --from-literal="$key=$value" \
    --dry-run=client -o yaml | kubectl apply -f -
}

# Create namespace and secrets
kubectl apply -f k8s/namespace.yaml
apply_secret postgres-secret POSTGRES_PASSWORD "$POSTGRES_PASSWORD"
apply_secret redis-secret REDIS_PASSWORD "$REDIS_PASSWORD"

# Build and push images
bash scripts/build-push.sh

# Deploy with the correct image tags
kubectl kustomize k8s \
  | sed "s|\${ACR}|${ACR}|g; s|\${POLL_TAG}|${POLL_TAG}|g; s|\${WORKER_TAG}|${WORKER_TAG}|g; s|\${RESULT_TAG}|${RESULT_TAG}|g" \
  | kubectl apply -f -

for app in poll worker result; do
  kubectl rollout status "deployment/$app" \
    -n bernstein --timeout=180s
done

# Wait for Azure to give each LoadBalancer Service its public IP (up to 5 min)
urls=()
for svc in poll result; do
  ip=""
  for _ in $(seq 60); do
    ip=$(kubectl get service "$svc" -n bernstein -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
    [[ -n "$ip" ]] && break
    echo "Waiting for the public IP of $svc..."
    sleep 5
  done
  urls+=("$svc: http://${ip:-<still pending, check: kubectl get services -n bernstein>}/")
done

echo
printf '%s\n' "${urls[@]}"