#!/usr/bin/env bash
# =============================================================================
# OM-Cryfio private site: prepare the object store (Garage)
# =============================================================================
# Prepares the private site's object store (Garage) after the first deployment:
# creates the bucket for the users' encrypted files and imports the two access
# keys from the plan's encrypted secrets: the backend's (read and write) and the
# sync job's (read only). Safe to run again.
#
# Needs KUBECONFIG pointing at the cluster and the age key for sops.
#   usage: scripts/init-garage.sh <profile>
# =============================================================================
set -euo pipefail


# -----------------------------------------------------------------------------
# Settings
# -----------------------------------------------------------------------------
PROFILE="${1:?usage: init-garage.sh <profile>}"
BUCKET="${BUCKET:-om-cryfio-files}"

cd "$(dirname "$0")/.."
SECRETS="secrets/$PROFILE/app.enc.yaml"


# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
# Run the Garage command line inside its pod, hiding its log noise.
g() {
  kubectl -n cryfio-data exec garage-0 -c garage -- /garage "$@" 2>&1 \
    | grep -v -E ' INFO | WARN ' || true
}

# Import one access key from the encrypted secrets and give it its permissions.
#   $1 = key name
#   $2 = name of the key id in the secrets file
#   $3 = name of the key secret in the secrets file
#   $4 = permission flags for the bucket
import_key() {
  local ak sk
  ak=$(sops decrypt --extract "[\"$2\"]" "$SECRETS")
  sk=$(sops decrypt --extract "[\"$3\"]" "$SECRETS")

  if ! kubectl -n cryfio-data exec garage-0 -c garage -- /garage key info "$ak" >/dev/null 2>&1; then
    kubectl -n cryfio-data exec garage-0 -c garage -- /garage key import --yes -n "$1" "$ak" "$sk" >/dev/null 2>&1
  fi

  g bucket allow $4 "$BUCKET" --key "$ak" >/dev/null
  echo "key $1: imported, permissions $4"
}


# -----------------------------------------------------------------------------
# 1. Bucket
# -----------------------------------------------------------------------------
kubectl -n cryfio-data wait --for=condition=Ready pod/garage-0 --timeout=300s >/dev/null

if ! kubectl -n cryfio-data exec garage-0 -c garage -- /garage bucket info "$BUCKET" >/dev/null 2>&1; then
  kubectl -n cryfio-data exec garage-0 -c garage -- /garage bucket create "$BUCKET" >/dev/null 2>&1
fi


# -----------------------------------------------------------------------------
# 2. Access keys
# -----------------------------------------------------------------------------
import_key cryfio-backend garage_backend_access_key garage_backend_secret_key "--read --write"
import_key cryfio-sync sync_access_key sync_secret_key "--read"

echo "bucket $BUCKET ready"
