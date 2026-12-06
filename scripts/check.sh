#!/usr/bin/env bash
# =============================================================================
# OM-Cryfio: health check (make check)
# =============================================================================
# Prints one page for a plan, one line per item, each OK, WARN or PROBLEM:
#   1. the two servers answer on the network
#   2. the Kubernetes API, the node and the pods
#   3. the PostgreSQL clusters, WAL archiving and the nightly backups
#   4. the WireGuard tunnel and the replica sync to the cloud bucket
#   5. HTTPS: the backend, the object store and the certificates
#   6. firing alerts
#   7. logs: Loki answers, the collector (Alloy) runs, recent log lines arrive (only when the plan enables Loki)
#
# It only reads, with one exception: it starts a small short-lived pod to test
# the tunnel, and removes it again. Run it from the operator workstation (WSL),
# with the plan's kubeconfig:
#   make check PROFILE=local
#   scripts/check.sh <profile>      (build/<profile>/config.yaml must exist)
#
# Exit status 0 when there is no PROBLEM (warnings are allowed), 1 otherwise.
# Needs: python3 with PyYAML, jq, kubectl, curl, openssl.
# =============================================================================
set -euo pipefail


# -----------------------------------------------------------------------------
# What the checks look for (jq programs, each reads one kubectl JSON answer)
# -----------------------------------------------------------------------------
# Nodes whose Ready condition is not True.
JQ_NODES_NOT_READY='
  .items[]
  | select(([.status.conditions[] | select(.type == "Ready") | .status] | first) != "True")
  | .metadata.name'

# Pods that are waiting, or running with a container that is not ready.
# (Failed and Succeeded pods are job leftovers: the sync check covers them.)
JQ_PODS_BAD='
  .items[]
  | select(.status.phase == "Pending" or .status.phase == "Unknown"
           or (.status.phase == "Running" and ([.status.containerStatuses[]? | .ready] | all | not)))
  | "\(.metadata.namespace)/\(.metadata.name)"'

# One line per PostgreSQL cluster: namespace, name, state, ready, wanted, WAL archiving.
JQ_CLUSTERS='
  .items[]
  | [.metadata.namespace, .metadata.name, (.status.phase // "unknown"),
     (.status.readyInstances // 0), .spec.instances,
     (((.status.conditions // []) | map(select(.type == "ContinuousArchiving")) | first | .status) // "unknown")]
  | @tsv'

# One line per expected database ($expected: "namespace/name ..."), whether or not it has any backup:
# namespace, name, state of its newest backup, end time of its newest completed backup.
JQ_BACKUPS='
  .items as $all
  | $expected | split(" ")[] | split("/") as [$ns, $name]
  | [$all[] | select(.metadata.namespace == $ns and .spec.cluster.name == $name)]
  | sort_by(.metadata.creationTimestamp) as $b
  | [$ns, $name, ($b[-1].status.phase // "unknown"),
     ([$b[] | select(.status.phase == "completed")] | .[-1].status.stoppedAt // "-")]
  | @tsv'

# Certificates that are not Ready.
JQ_CERTS_NOT_READY='
  .items[]
  | select(([.status.conditions[]? | select(.type == "Ready") | .status] | first) != "True")
  | "\(.metadata.namespace)/\(.metadata.name)"'

# Names of the alerts firing in Prometheus.
JQ_FIRING='[.data.alerts[] | select(.state == "firing") | .labels.alertname] | unique | .[]'

# Alloy pods that are running with every container ready.
JQ_ALLOY_READY='[.items[] | select(.status.phase == "Running" and ([.status.containerStatuses[]? | .ready] | all))] | length'

# The databases the chart creates (namespace/name): each one must exist and have a completed backup.
EXPECTED_DATABASES="cryfio-data/cryfio-db cryfio-admin/dolibarr-db"

# How old things may be before they are a problem.
MAX_BACKUP_AGE_HOURS=36     # a backup is taken every night
MAX_SYNC_AGE_HOURS=2        # the sync runs every 30 minutes (same limit as the CryfioSyncStale alert)
MIN_CERT_DAYS=14            # same limit as the CryfioCertificateExpiring alert
MAX_LOG_AGE_MINUTES=30      # some component of the cluster logs more often than this


# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
OK_COUNT=0
WARN_COUNT=0
PROBLEM_COUNT=0

# Read one value from the plan's merged config: cfg cloud.provider (empty if missing).
cfg() {
  python3 -I -c '
import sys, yaml
node = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
for part in sys.argv[2].split("."):
    node = node.get(part) if isinstance(node, dict) else None
print("" if node is None else node)
' "$CONFIG" "$1"
}

# kubectl with a time limit, so a dead server never hangs the page.
kc() {
  kubectl --request-timeout=20s "$@"
}

# Is a TCP port open? tcp_open <host> <port>
tcp_open() {
  timeout 4 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

# Whole hours since a time such as 2026-11-29T03:00:12Z.
hours_since() {
  echo $(( ( $(date +%s) - $(date -d "$1" +%s) ) / 3600 ))
}

# Print one line and count it: report ok|warn|problem <item> <detail>
report() {
  local label
  case "$1" in
    ok)
      OK_COUNT=$((OK_COUNT + 1))
      label="OK"
      ;;
    warn)
      WARN_COUNT=$((WARN_COUNT + 1))
      label="WARN"
      ;;
    *)
      PROBLEM_COUNT=$((PROBLEM_COUNT + 1))
      label="PROBLEM"
      ;;
  esac
  printf '  %-8s %-30s %s\n' "$label" "$2" "$3"
}

# Print a section title.
section() {
  printf '\n%s\n' "$1"
}


# -----------------------------------------------------------------------------
# 1. Servers
# -----------------------------------------------------------------------------
check_servers() {
  section "Servers"

  # The cloud server's SSH port: only for the self-hosted cloud site, which is on the local network.
  if [ "$PROVIDER" != "selfhosted" ]; then
    report warn "cloud server" "not checked: SSH is not reachable from here for the $PROVIDER cloud site"
  elif [ -z "$CLOUD_HOST" ]; then
    report warn "cloud server" "cloud.wireguard.server_endpoint is not set in the plan"
  elif tcp_open "$CLOUD_HOST" 22; then
    report ok "cloud server" "$CLOUD_HOST answers (SSH port)"
  else
    report problem "cloud server" "$CLOUD_HOST does not answer: switched off or network down"
  fi

  # The private server's Kubernetes API port.
  if [ -z "$NODE_IP" ]; then
    report warn "private server" "private_site.node_ip is not set in the plan"
  elif tcp_open "$NODE_IP" 6443; then
    report ok "private server" "$NODE_IP answers (Kubernetes API port)"
  else
    report problem "private server" "$NODE_IP does not answer: switched off or network down"
  fi
}


# -----------------------------------------------------------------------------
# 2. Kubernetes: API, node, pods
# -----------------------------------------------------------------------------
# Returns 1 when the API does not answer, so the caller can skip the other cluster checks.
check_cluster() {
  section "Kubernetes"
  local nodes total not_ready pods bad

  if ! nodes=$(kc get nodes -o json 2>/dev/null); then
    report problem "Kubernetes API" "does not answer (kubeconfig $KUBECONFIG)"
    return 1
  fi
  report ok "Kubernetes API" "answers"

  total=$(jq '.items | length' <<<"$nodes")
  not_ready=$(jq -r "$JQ_NODES_NOT_READY" <<<"$nodes")
  if [ -z "$not_ready" ]; then
    report ok "nodes ready" "$total of $total"
  else
    report problem "nodes ready" "not ready: $(echo "$not_ready" | tr '\n' ' ')"
  fi

  pods=$(kc get pods -A -o json)
  total=$(jq '.items | length' <<<"$pods")
  bad=$(jq -r "$JQ_PODS_BAD" <<<"$pods")
  if [ -z "$bad" ]; then
    report ok "pods healthy" "no waiting or not-ready pod ($total pods)"
  else
    report problem "pods healthy" "$(echo "$bad" | wc -l) not ready: $(echo "$bad" | tr '\n' ' ')"
  fi
}


# -----------------------------------------------------------------------------
# 3. PostgreSQL: clusters, WAL archiving, nightly backups
# -----------------------------------------------------------------------------
# Each cluster: healthy and archiving. Every expected database must be among them.
check_database_clusters() {
  local clusters ns name state ready want archiving db

  if ! clusters=$(kc get clusters.postgresql.cnpg.io -A -o json 2>/dev/null); then
    report problem "PostgreSQL clusters" "cannot be read (is the CloudNativePG operator installed?)"
    return 0
  fi

  while IFS=$'\t' read -r ns name state ready want archiving; do
    if [ "$state" = "Cluster in healthy state" ] && [ "$ready" = "$want" ]; then
      report ok "database $name" "$ready of $want instances, $state"
    else
      report problem "database $name" "$ready of $want instances, $state"
    fi

    case "$archiving" in
      True)
        report ok "WAL archiving $name" "working"
        ;;
      False)
        report problem "WAL archiving $name" "failing: point-in-time restore is at risk"
        ;;
      *)
        report warn "WAL archiving $name" "state not reported by the operator"
        ;;
    esac
  done < <(jq -r "$JQ_CLUSTERS" <<<"$clusters")

  for db in $EXPECTED_DATABASES; do
    if ! jq -e --arg db "$db" 'any(.items[]; "\(.metadata.namespace)/\(.metadata.name)" == $db)' \
          <<<"$clusters" >/dev/null; then
      report problem "database ${db#*/}" "no such PostgreSQL cluster in ${db%/*}"
    fi
  done
}


# Each expected database has a recent completed backup. Read on its own, so it runs even if the clusters cannot be read.
check_backups() {
  local backups ns name newest last_done age

  if ! backups=$(kc get backups.postgresql.cnpg.io -A -o json 2>/dev/null); then
    report problem "backups" "the list of backups cannot be read"
    return 0
  fi

  while IFS=$'\t' read -r ns name newest last_done; do
    if [ "$last_done" = "-" ]; then
      report problem "backup $name" "no completed backup yet"
      continue
    fi
    age=$(hours_since "$last_done")
    if [ "$age" -gt "$MAX_BACKUP_AGE_HOURS" ]; then
      report problem "backup $name" "last completed backup is $age hours old (limit $MAX_BACKUP_AGE_HOURS)"
    elif [ "$newest" = "failed" ]; then
      report problem "backup $name" "the newest backup failed (last completed: $age hours ago)"
    else
      report ok "backup $name" "last completed backup $age hours ago"
    fi
  done < <(jq -r --arg expected "$EXPECTED_DATABASES" "$JQ_BACKUPS" <<<"$backups")
}


check_databases() {
  section "PostgreSQL"
  check_database_clusters
  check_backups
}


# -----------------------------------------------------------------------------
# 4. Tunnel and replica sync
# -----------------------------------------------------------------------------
check_tunnel() {
  section "Tunnel and replica"
  local pod out

  # A short-lived pod asks Garage on the cloud server for its front page. Any HTTP answer, even an
  # error, proves the whole path works: pod, node routes, WireGuard, firewall, Garage.
  if [ "$PROVIDER" != "selfhosted" ] || [ -z "$TUNNEL_IP" ] || [ -z "$BUSYBOX_IMAGE" ]; then
    report warn "WireGuard tunnel" "not checked for this plan (needs the self-hosted cloud site and versions.busybox_image)"
  else
    pod="cryfio-check-tunnel-$$"
    # (plain kubectl, not kc: its 20 second limit would cut the pod's output short)
    out=$(kubectl -n cryfio-ops run "$pod" --rm -i --restart=Never --quiet \
            --pod-running-timeout=90s --image="$BUSYBOX_IMAGE" --command -- \
            wget -q -T 5 -O /dev/null "http://$TUNNEL_IP:3900" </dev/null 2>&1 \
          | grep -v '^Warning' || true)
    kc -n cryfio-ops delete pod "$pod" --ignore-not-found >/dev/null 2>&1 || true

    if echo "$out" | grep -q "server returned error"; then
      report ok "WireGuard tunnel" "Garage on the cloud server answers at $TUNNEL_IP:3900"
    elif [ -z "$out" ]; then
      report ok "WireGuard tunnel" "Garage on the cloud server answers at $TUNNEL_IP:3900"
    elif echo "$out" | grep -q "wget:"; then
      report problem "WireGuard tunnel" "no answer from $TUNNEL_IP:3900 (tunnel down, or cloud server off)"
    else
      report warn "WireGuard tunnel" "test pod did not run: $(echo "$out" | head -n 1)"
    fi
  fi

  # The replica sync: last successful run.
  local suspended last age
  if ! kc -n cryfio-ops get cronjob s3-sync >/dev/null 2>&1; then
    report warn "replica sync" "CronJob s3-sync not found"
    return 0
  fi
  suspended=$(kc -n cryfio-ops get cronjob s3-sync -o jsonpath='{.spec.suspend}')
  last=$(kc -n cryfio-ops get cronjob s3-sync -o jsonpath='{.status.lastSuccessfulTime}')
  if [ "$suspended" = "true" ]; then
    report warn "replica sync" "suspended (normal only on a replacement server during recovery)"
  elif [ -z "$last" ]; then
    report problem "replica sync" "has never succeeded"
  else
    age=$(hours_since "$last")
    if [ "$age" -gt "$MAX_SYNC_AGE_HOURS" ]; then
      report problem "replica sync" "last success $age hours ago (limit $MAX_SYNC_AGE_HOURS)"
    else
      report ok "replica sync" "last success $age hours ago"
    fi
  fi
}


# -----------------------------------------------------------------------------
# 5. HTTPS: backend, object store, certificates
# -----------------------------------------------------------------------------
check_https() {
  section "HTTPS"
  local api_host s3_host code certs total bad end days

  api_host="$API_NAME.$DOMAIN"
  s3_host="$S3_NAME.$DOMAIN"

  if [ -z "$NODE_IP" ]; then
    report warn "api / s3 answers" "private_site.node_ip is not set in the plan"
  else
    # --resolve sends the request to the server's address, so no hosts-file entry is needed.
    # The real backend answers on /actuator/health, the stub on /health.
    local path
    for path in /actuator/health /health; do
      code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$api_host:443:$NODE_IP" "https://$api_host$path" || true)
      if [ "$code" = "200" ]; then
        break
      fi
    done
    if [ "$code" = "200" ]; then
      report ok "backend health" "https://$api_host$path answers HTTP 200"
    else
      report problem "backend health" "https://$api_host answers HTTP $code (expected 200)"
    fi

    code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$s3_host:443:$NODE_IP" "https://$s3_host/" || true)
    if [ "$code" = "000" ]; then
      report problem "object store" "https://$s3_host does not answer"
    else
      report ok "object store" "https://$s3_host answers HTTP $code (an error code is normal without credentials)"
    fi

    # The certificate really served on port 443.
    end=$(echo | timeout 10 openssl s_client -connect "$NODE_IP:443" -servername "$api_host" 2>/dev/null \
            | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2 || true)
    if [ -z "$end" ]; then
      report warn "served certificate" "could not be read"
    else
      days=$(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
      if [ "$days" -ge "$MIN_CERT_DAYS" ]; then
        report ok "served certificate" "valid for $days more days"
      else
        report problem "served certificate" "expires in $days days (limit $MIN_CERT_DAYS)"
      fi
    fi
  fi

  # The certificates cert-manager manages.
  if ! certs=$(kc get certificates.cert-manager.io -A -o json 2>/dev/null); then
    report warn "certificates" "cannot be read (is cert-manager installed?)"
    return 0
  fi
  total=$(jq '.items | length' <<<"$certs")
  bad=$(jq -r "$JQ_CERTS_NOT_READY" <<<"$certs")
  if [ -z "$bad" ]; then
    report ok "certificates" "$total of $total ready"
  else
    report problem "certificates" "not ready: $(echo "$bad" | tr '\n' ' ')"
  fi
}


# -----------------------------------------------------------------------------
# 6. Alerts
# -----------------------------------------------------------------------------
check_alerts() {
  section "Alerts"
  local raw firing ours others

  # Prometheus has no shell and is not exposed: ask it through the Kubernetes API proxy.
  if ! raw=$(kc get --raw "/api/v1/namespaces/monitoring/services/kps-kube-prometheus-stack-prometheus:9090/proxy/api/v1/alerts" 2>/dev/null); then
    report warn "alerts" "Prometheus cannot be read (monitoring not installed, or not running)"
    return 0
  fi

  firing=$(jq -r "$JQ_FIRING" <<<"$raw")
  ours=$(echo "$firing" | grep '^Cryfio' || true)
  others=$(echo "$firing" | grep -v -E '^(Cryfio|Watchdog|InfoInhibitor)' | grep . || true)

  if [ -z "$ours" ]; then
    report ok "OM-Cryfio alerts" "none firing"
  else
    report problem "OM-Cryfio alerts" "firing: $(echo "$ours" | tr '\n' ' ')"
  fi
  if [ -n "$others" ]; then
    report warn "other alerts" "firing: $(echo "$others" | tr '\n' ' ')"
  fi
}


# -----------------------------------------------------------------------------
# 7. Logs (Loki and Alloy, AR-19)
# -----------------------------------------------------------------------------
check_logs() {
  # Only when the plan installs Loki (private_site.monitoring.enabled and loki_enabled).
  if [ "$MONITORING_ENABLED" != "True" ] || [ "$LOKI_ENABLED" != "True" ]; then
    return 0
  fi
  section "Logs"
  local loki="/api/v1/namespaces/monitoring/services/loki:3100/proxy" answer pods ready since lines latest

  # Loki has no shell and is not exposed: ask it through the Kubernetes API proxy, like Prometheus.
  answer=$(kc get --raw "$loki/ready" 2>/dev/null || true)
  if [ "$answer" = "ready" ]; then
    report ok "Loki" "ready"
  else
    report problem "Loki" "does not answer ready (not running, or its network policy blocks the check)"
  fi

  # The collector: one Alloy pod with every container ready.
  if pods=$(kc -n monitoring get pods -l app.kubernetes.io/name=alloy -o json 2>/dev/null); then
    ready=$(jq "$JQ_ALLOY_READY" <<<"$pods")
  else
    ready=0
  fi
  if [ "$ready" -ge 1 ]; then
    report ok "log collector" "Alloy running"
  else
    report problem "log collector" "no ready Alloy pod: no new logs reach Loki"
  fi

  # Logs are arriving: any line of any namespace within the last MAX_LOG_AGE_MINUTES.
  since="$(date -d "$MAX_LOG_AGE_MINUTES minutes ago" +%s)000000000"
  if lines=$(kc get --raw "$loki/loki/api/v1/query_range?query=%7Bnamespace%3D~%22.%2B%22%7D&limit=1&direction=backward&start=$since" 2>/dev/null); then
    latest=$(jq -r '.data.result[0].stream.namespace // empty' <<<"$lines" 2>/dev/null || true)
    if [ -n "$latest" ]; then
      report ok "log lines arriving" "a line from $latest in the last $MAX_LOG_AGE_MINUTES minutes"
    else
      report warn "log lines arriving" "no line in the last $MAX_LOG_AGE_MINUTES minutes (normal just after a start)"
    fi
  else
    report warn "log lines arriving" "Loki could not be queried"
  fi
}


# -----------------------------------------------------------------------------
# Run everything
# -----------------------------------------------------------------------------
main() {
  PROFILE="${1:?usage: check.sh <profile>}"
  cd "$(dirname "$0")/.."
  CONFIG="build/$PROFILE/config.yaml"
  if [ ! -f "$CONFIG" ]; then
    echo "$CONFIG not found: run 'make plan PROFILE=$PROFILE' first" >&2
    exit 2
  fi

  # kubectl and friends live in the operator's ~/.local/bin.
  export PATH="$HOME/.local/bin:$PATH"

  # What the plan says.
  PROVIDER="$(cfg cloud.provider)"
  CLOUD_HOST="$(cfg cloud.wireguard.server_endpoint)"
  CLOUD_HOST="${CLOUD_HOST%%:*}"
  NODE_IP="$(cfg private_site.node_ip)"
  MONITORING_ENABLED="$(cfg private_site.monitoring.enabled)"
  LOKI_ENABLED="$(cfg private_site.monitoring.loki_enabled)"
  DOMAIN="$(cfg domain)"
  API_NAME="$(cfg hosts.api)"
  S3_NAME="$(cfg hosts.s3)"
  BUSYBOX_IMAGE="$(cfg versions.busybox_image)"
  # The cloud server's address inside the tunnel: the first address of the tunnel range.
  TUNNEL_IP="$(python3 -I -c 'import ipaddress, sys; print(next(ipaddress.ip_network(sys.argv[1]).hosts()))' "$(cfg cloud.wireguard.tunnel_cidr)" 2>/dev/null || true)"
  KUBECONFIG="$(cfg private_site.kubeconfig)"
  KUBECONFIG="${KUBECONFIG/#\~/$HOME}"
  export KUBECONFIG

  printf 'OM-Cryfio check, plan "%s", %s\n' "$PROFILE" "$(date '+%Y-%m-%d %H:%M')"

  check_servers
  if check_cluster; then
    check_databases
    check_tunnel
    check_https
    check_alerts
    check_logs
  else
    printf '\n  The other cluster checks were skipped: the cluster is not reachable.\n'
  fi

  printf '\nSummary: %s OK, %s WARN, %s PROBLEM\n' "$OK_COUNT" "$WARN_COUNT" "$PROBLEM_COUNT"
  if [ "$PROBLEM_COUNT" -gt 0 ]; then
    exit 1
  fi
}

# Run only when executed, not when sourced (so the checks can be tested on their own).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
