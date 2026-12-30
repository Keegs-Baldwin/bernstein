#!/usr/bin/env bash
# Azure infrastructure for Bernstein: resource group, private registry (ACR)
# and AKS cluster.
#
# Usage: scripts/azure.sh <command>
#   up                 create resource group + ACR + AKS, fetch kubeconfig
#   credentials        fetch kubeconfig for the cluster
#   start | stop       start / stop the cluster (stopped = nodes not billed)
#   status             show cluster power state and node count
#   add-member <email> give a teammate Contributor access to the resource group
#   down               delete EVERYTHING (resource group, cluster, registry)
#
# Configuration: scripts/azure.env.
# Requires: az (logged in with `az login`), kubectl.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/azure.env" ]]; then
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/azure.env"
fi

: "${AZ_RESOURCE_GROUP:=bernstein-rg}"
: "${AZ_LOCATION:=spaincentral}"
: "${AZ_AKS_NAME:=bernstein-aks}"
: "${AZ_NODE_SIZE:=Standard_B2als_v2}"
: "${AZ_NODE_MIN:=2}"
: "${AZ_NODE_MAX:=3}"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

require_acr_name() {
  [[ -n "${AZ_ACR_NAME:-}" ]] ||
    die "AZ_ACR_NAME is not set (globally unique, 5-50 alphanumeric chars). See scripts/azure.env."
}

# Fresh subscriptions do not have these resource providers registered yet.
ensure_providers() {
  local ns state
  for ns in Microsoft.ContainerService Microsoft.ContainerRegistry Microsoft.Compute Microsoft.Network; do
    state=$(az provider show -n "$ns" --query registrationState -o tsv)
    if [[ "$state" != "Registered" ]]; then
      log "Registering resource provider $ns (can take a few minutes)"
      az provider register -n "$ns" --wait
    fi
  done
}

cmd_up() {
  require_acr_name
  ensure_providers

  log "Resource group $AZ_RESOURCE_GROUP in $AZ_LOCATION"
  az group create -n "$AZ_RESOURCE_GROUP" -l "$AZ_LOCATION" -o none

  if az acr show -n "$AZ_ACR_NAME" -g "$AZ_RESOURCE_GROUP" -o none 2>/dev/null; then
    log "Registry $AZ_ACR_NAME already exists"
  else
    log "Creating private registry $AZ_ACR_NAME"
    # Admin user disabled: AKS pulls through its managed identity (--attach-acr),
    # humans push with their own Azure identity (az acr login).
    az acr create -n "$AZ_ACR_NAME" -g "$AZ_RESOURCE_GROUP" \
      --sku Basic --admin-enabled false -o none
  fi

  if az aks show -n "$AZ_AKS_NAME" -g "$AZ_RESOURCE_GROUP" -o none 2>/dev/null; then
    log "Cluster $AZ_AKS_NAME already exists"
  else
    log "Creating AKS cluster $AZ_AKS_NAME (5-10 minutes)"
    # - Free tier: control plane is not billed, only the nodes.
    # - Cluster autoscaler between AZ_NODE_MIN and AZ_NODE_MAX nodes.
    # - Azure CNI overlay + Cilium: enforces NetworkPolicies (cannot be
    #   enabled after creation).
    # - No availability zones on purpose: Azure Disks are zonal, so with zones
    #   the PostgreSQL volume could not follow its pod to a node in another
    #   zone (e.g. after a kubectl drain).
    az aks create -n "$AZ_AKS_NAME" -g "$AZ_RESOURCE_GROUP" \
      --tier free \
      --node-vm-size "$AZ_NODE_SIZE" \
      --node-count "$AZ_NODE_MIN" \
      --enable-cluster-autoscaler \
      --min-count "$AZ_NODE_MIN" \
      --max-count "$AZ_NODE_MAX" \
      --network-plugin azure \
      --network-plugin-mode overlay \
      --network-dataplane cilium \
      --network-policy cilium \
      --attach-acr "$AZ_ACR_NAME" \
      --generate-ssh-keys \
      -o none
  fi

  cmd_credentials
  kubectl get nodes -o wide
}

cmd_credentials() {
  log "Fetching kubeconfig for $AZ_AKS_NAME"
  az aks get-credentials -g "$AZ_RESOURCE_GROUP" -n "$AZ_AKS_NAME" --overwrite-existing
}

cmd_start() {
  log "Starting cluster $AZ_AKS_NAME"
  az aks start -g "$AZ_RESOURCE_GROUP" -n "$AZ_AKS_NAME"
}

cmd_stop() {
  log "Stopping cluster $AZ_AKS_NAME"
  az aks stop -g "$AZ_RESOURCE_GROUP" -n "$AZ_AKS_NAME"
}

cmd_status() {
  az aks show -g "$AZ_RESOURCE_GROUP" -n "$AZ_AKS_NAME" \
    --query "{name:name, state:powerState.code, kubernetes:currentKubernetesVersion, nodes:agentPoolProfiles[0].count, size:agentPoolProfiles[0].vmSize}" \
    -o table
}

cmd_add_member() {
  local email="${1:-}" scope
  [[ -n "$email" ]] || die "usage: $0 add-member <email>"
  scope=$(az group show -n "$AZ_RESOURCE_GROUP" --query id -o tsv)
  log "Granting Contributor on $AZ_RESOURCE_GROUP to $email"
  # Contributor covers: az aks get-credentials, start/stop, and ACR push/pull.
  az role assignment create --assignee "$email" --role Contributor --scope "$scope" -o none
}

cmd_down() {
  read -r -p "Delete resource group '$AZ_RESOURCE_GROUP' (cluster AND registry)? Type its name to confirm: " answer
  [[ "$answer" == "$AZ_RESOURCE_GROUP" ]] || die "aborted"
  log "Deleting resource group $AZ_RESOURCE_GROUP"
  az group delete -n "$AZ_RESOURCE_GROUP" --yes
}

command -v az >/dev/null ||
  die "az CLI not found (Debian/Ubuntu: curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash)"

case "${1:-}" in
  up)          cmd_up ;;
  credentials) cmd_credentials ;;
  start)       cmd_start ;;
  stop)        cmd_stop ;;
  status)      cmd_status ;;
  add-member)  shift; cmd_add_member "$@" ;;
  down)        cmd_down ;;
  *)           sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
