#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/tags.sh
source scripts/azure.env
ACR="${AZ_ACR_NAME}.azurecr.io"

az acr login --name "$AZ_ACR_NAME"

echo "poll:$POLL_TAG worker:$WORKER_TAG result:$RESULT_TAG"

# Build the three images
docker build -t "$ACR/poll:$POLL_TAG" ./poll-application/poll
docker build -t "$ACR/worker:$WORKER_TAG" ./poll-application/worker
docker build -t "$ACR/result:$RESULT_TAG" ./poll-application/result

# Push the images to Azure
docker push "$ACR/poll:$POLL_TAG"
docker push "$ACR/worker:$WORKER_TAG"
docker push "$ACR/result:$RESULT_TAG"
