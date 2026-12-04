#!/usr/bin/env bash
# =============================================================================
# OM-Cryfio: restore the encrypted files from the cloud bucket
# =============================================================================
# Copies the encrypted files from the cloud bucket (folder files/) back into the
# private site's object store, then checks that both sides match. Used on a
# replacement server whose store is empty.
#
# It only ever READS from the cloud bucket. The replica sync must stay suspended
# until this has finished (a recovery plan does that by itself, see
# recovery.enabled).
#
# Needs KUBECONFIG, and the Secrets cloud-s3 (cryfio-ops) and backend-env
# (cryfio-app).
# =============================================================================
set -euo pipefail


# -----------------------------------------------------------------------------
# Settings
# -----------------------------------------------------------------------------
NS=cryfio-ops
IMG="${RCLONE_IMAGE:?set RCLONE_IMAGE to versions.rclone_image of the plan}"
ENDPOINT="${CLOUD_ENDPOINT:?set CLOUD_ENDPOINT (s3.endpoint_url of the cloud contract)}"
CBUCKET="${CLOUD_BUCKET:-om-cryfio-replica}"        # the cloud bucket
PBUCKET="${PRIVATE_BUCKET:-om-cryfio-files}"        # the private site's bucket


# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
# Read one value of a Kubernetes Secret: b <namespace> <secret> <key>
b() {
  kubectl -n "$1" get secret "$2" -o jsonpath="{.data.$3}" | base64 -d
}


# -----------------------------------------------------------------------------
# 1. What the temporary pod runs: copy, compare, report the size
# -----------------------------------------------------------------------------
RESTORE_CMD="rclone copy cloud:$CBUCKET/files priv:$PBUCKET --s3-no-check-bucket --transfers 4 --contimeout=10s --low-level-retries=3"
RESTORE_CMD="$RESTORE_CMD && rclone check cloud:$CBUCKET/files priv:$PBUCKET --one-way 2>&1"   # no pipe: a mismatch must fail
RESTORE_CMD="$RESTORE_CMD && rclone size priv:$PBUCKET"


# -----------------------------------------------------------------------------
# 2. Run it in a temporary pod (rclone has one remote per bucket: cloud, priv)
# -----------------------------------------------------------------------------
kubectl -n $NS delete pod restore-files --ignore-not-found >/dev/null

kubectl -n $NS run restore-files --rm -i --restart=Never --quiet --pod-running-timeout=5m --image="$IMG" \
  --env="RCLONE_CONFIG_CLOUD_TYPE=s3" \
  --env="RCLONE_CONFIG_CLOUD_PROVIDER=Other" \
  --env="RCLONE_CONFIG_CLOUD_ENDPOINT=$ENDPOINT" \
  --env="RCLONE_CONFIG_CLOUD_REGION=garage" \
  --env="RCLONE_CONFIG_CLOUD_FORCE_PATH_STYLE=true" \
  --env="RCLONE_CONFIG_CLOUD_ACCESS_KEY_ID=$(b $NS cloud-s3 ACCESS_KEY_ID)" \
  --env="RCLONE_CONFIG_CLOUD_SECRET_ACCESS_KEY=$(b $NS cloud-s3 ACCESS_SECRET_KEY)" \
  --env="RCLONE_CONFIG_PRIV_TYPE=s3" \
  --env="RCLONE_CONFIG_PRIV_PROVIDER=Other" \
  --env="RCLONE_CONFIG_PRIV_ENDPOINT=http://garage.cryfio-data.svc.cluster.local:3900" \
  --env="RCLONE_CONFIG_PRIV_REGION=garage" \
  --env="RCLONE_CONFIG_PRIV_FORCE_PATH_STYLE=true" \
  --env="RCLONE_CONFIG_PRIV_ACCESS_KEY_ID=$(b cryfio-app backend-env GARAGE_ACCESS_KEY)" \
  --env="RCLONE_CONFIG_PRIV_SECRET_ACCESS_KEY=$(b cryfio-app backend-env GARAGE_SECRET_KEY)" \
  --command -- sh -c "$RESTORE_CMD" \
  < /dev/null 2>&1 \
  | grep -v Warning
