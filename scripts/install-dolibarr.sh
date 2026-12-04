#!/usr/bin/env bash
# =============================================================================
# OM-Cryfio private site: install Dolibarr on PostgreSQL (one time)
# =============================================================================
# One-time Dolibarr install on PostgreSQL (the image does not install itself
# with PostgreSQL). It drives the install wizard's own pages from inside the
# Dolibarr pod, in the wizard's order:
#   step 1  configuration
#   step 2  tables and data
#   step 5  administrator account (and install.lock in the documents volume)
# The database and administrator passwords come from the pod's environment
# (Secrets), never from this script.
#
# Safe to run again: it does nothing when install.lock already exists.
#   KUBECONFIG=~/.kube/cryfio-local.yaml scripts/install-dolibarr.sh
#
# To open Dolibarr afterwards (it is not exposed publicly):
#   kubectl -n cryfio-admin port-forward svc/dolibarr 8081:80
# then browse to http://localhost:8081
# =============================================================================
set -euo pipefail


# -----------------------------------------------------------------------------
# Settings
# -----------------------------------------------------------------------------
NS="${NS:-cryfio-admin}"
URL_ROOT="${URL_ROOT:-http://localhost:8081}"       # must equal dolibarr.urlRoot in the chart values


# -----------------------------------------------------------------------------
# The install, run inside the Dolibarr pod
# (the image's shell is dash, so the script below uses plain POSIX sh)
# -----------------------------------------------------------------------------
kubectl -n "$NS" exec -i deploy/dolibarr -- sh -s "$URL_ROOT" <<'POD'
set -eu

URL_ROOT="$1"
B=http://localhost/install

if [ -f /var/www/documents/install.lock ]; then
  echo "already installed (install.lock exists)"
  exit 0
fi

# Turn a wizard page into plain text (no scripts, no tags).
text() {
  sed -E 's/<script[^>]*>.*<\/script>//g; s/<[^>]*>/ /g' \
    | tr -s ' \t\n' ' ' \
    | sed -E 's/(\(function|jQuery\().*//'
}

# POST to one wizard page: post <page> [curl options...]
post() {
  p="$1"
  shift
  curl -s -L -X POST "$B/$p" "$@"
}

# Fields every wizard page expects.
L="--data-urlencode testpost=ok --data-urlencode action=set --data-urlencode selectlang=en_US"

# --- step 1: configuration ---------------------------------------------------
echo "== step 1: configuration =="
post step1.php $L \
  --data-urlencode main_dir=/var/www/html \
  --data-urlencode main_data_dir=/var/www/documents \
  --data-urlencode "main_url=$URL_ROOT" \
  --data-urlencode db_name=dolibarr \
  --data-urlencode db_type=pgsql \
  --data-urlencode db_host="$DOLI_DB_HOST" \
  --data-urlencode db_port="$DOLI_DB_HOST_PORT" \
  --data-urlencode db_prefix=llx_ \
  --data-urlencode db_user="$DOLI_DB_USER" \
  --data-urlencode db_pass="$DOLI_DB_PASSWORD" \
  --data-urlencode db_user_root= \
  --data-urlencode db_pass_root= \
  | text | cut -c1-600
echo

# --- step 2: tables and data -------------------------------------------------
echo "== step 2: tables and data (can take a few minutes) =="
post step2.php $L --max-time 900 | text | cut -c1-500
echo

# --- step 5: administrator account -------------------------------------------
echo "== step 5: administrator account and lock =="
post step5.php $L \
  --data-urlencode login=admin \
  --data-urlencode "pass=$DOLI_ADMIN_PASSWORD" \
  --data-urlencode "pass_verif=$DOLI_ADMIN_PASSWORD" \
  --data-urlencode versionfrom=0.0.0 \
  --data-urlencode versionto=auto \
  | text | cut -c1-500
echo

# --- lock ----------------------------------------------------------------------
# The wizard does not write the lock itself. Create it the way the image's own
# start script does, so the install pages cannot be used again, and make the
# configuration file read-only.
touch /var/www/documents/install.lock
chown www-data:www-data /var/www/documents/install.lock
chmod 400 /var/www/documents/install.lock
chmod 400 /var/www/html/conf/conf.php
ls -l /var/www/documents/install.lock | awk '{print $1, $NF}'
POD
