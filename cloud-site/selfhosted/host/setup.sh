#!/usr/bin/env bash
# =============================================================================
# OM-Cryfio self-hosted cloud site: server setup
# =============================================================================
# Sets up the self-hosted cloud-site server. Safe to run again. It installs:
#   1. packages and disables sleep
#   2. the WireGuard server (wg0)
#   3. the firewall
#   4. Garage, serving S3 only on the WireGuard address
#   5. the replica bucket and the private site's access key (read and write on
#      that bucket only)
#
# Secrets are generated on the server and kept in root-only files. Nothing
# secret is printed.
#
# Run it ON the cloud-site server, as a user with sudo, from a folder holding
# this script, compose.yaml and wireguard-server.conf.tftpl (copied from
# cloud-site/contract/).
# =============================================================================
set -euo pipefail


# -----------------------------------------------------------------------------
# Settings (each can be overridden from the environment)
# -----------------------------------------------------------------------------
TUNNEL_ADDRESS="${TUNNEL_ADDRESS:-10.99.0.1/29}"   # cloud.wireguard.tunnel_cidr, first address
WG_PORT="${WG_PORT:-51820}"                         # cloud.wireguard.port
LAN_CIDR="${LAN_CIDR:-192.168.1.0/24}"              # where the private site's tunnel arrives from
SSH_CIDR="${SSH_CIDR:-$LAN_CIDR}"                  # the only network allowed to open SSH connections
BUCKET="${BUCKET:-om-cryfio-replica}"               # cloud.bucket.name
KEY_NAME="${KEY_NAME:-cryfio-private-site}"         # name of the S3 access key
CAPACITY="${CAPACITY:-300G}"                        # space Garage may use on this server
PEER_PUBLIC_KEY="${PEER_PUBLIC_KEY:-}"              # the private site's WireGuard public key (optional)
PEER_ADDRESS="${PEER_ADDRESS:-10.99.0.2/32}"        # the private site's tunnel address


# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
HERE="$(cd "$(dirname "$0")" && pwd)"
TUNNEL_IP="${TUNNEL_ADDRESS%/*}"    # the address without its /mask

# Run a command as root, without ever asking for a password.
s() {
  sudo -n "$@"
}

# Run the Garage command line inside the container, hiding its log noise.
g() {
  s docker exec garage /garage "$@" 2>&1 | grep -v -E 'INFO|negotiating|Connection established'
}

# Print a section title.
log() {
  printf '== %s\n' "$*"
}


# -----------------------------------------------------------------------------
# 1. Packages and power
# -----------------------------------------------------------------------------
log "packages"
s env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -q \
  docker.io docker-compose-v2 wireguard-tools ufw openssl >/dev/null

log "never sleep"
s systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1


# -----------------------------------------------------------------------------
# 2. WireGuard server
# -----------------------------------------------------------------------------
log "WireGuard server wg0 ($TUNNEL_ADDRESS, UDP $WG_PORT)"

# Key pair: the private key is created once and never leaves the server.
s install -d -m 700 /etc/wireguard
if ! s test -f /etc/wireguard/server.key; then
  wg genkey | s tee /etc/wireguard/server.key >/dev/null
fi
s chmod 600 /etc/wireguard/server.key
s sh -c 'wg pubkey < /etc/wireguard/server.key > /etc/wireguard/server.pub'

# Interface config: fill the template, and restart only if it changed.
sed -e "s|\${server_address}|$TUNNEL_ADDRESS|" \
    -e "s|\${listen_port}|$WG_PORT|" \
    -e "s|\${private_key_file}|/etc/wireguard/server.key|" \
    "$HERE/wireguard-server.conf.tftpl" \
  | s tee /etc/wireguard/wg0.conf.new >/dev/null

if ! s cmp -s /etc/wireguard/wg0.conf.new /etc/wireguard/wg0.conf 2>/dev/null; then
  s install -m 600 /etc/wireguard/wg0.conf.new /etc/wireguard/wg0.conf
  s systemctl enable wg-quick@wg0 >/dev/null 2>&1
  s systemctl restart wg-quick@wg0
fi
s rm -f /etc/wireguard/wg0.conf.new
s systemctl enable --now wg-quick@wg0 >/dev/null 2>&1

# Peer (the private site): kept in its own file so re-running never loses it.
if [ -n "$PEER_PUBLIC_KEY" ]; then
  printf '%s\n' \
    "# The private site (only peer)." \
    "[Peer]" \
    "PublicKey = $PEER_PUBLIC_KEY" \
    "AllowedIPs = $PEER_ADDRESS" \
    | s tee /etc/wireguard/wg0-peers.conf >/dev/null
  s chmod 600 /etc/wireguard/wg0-peers.conf
  s wg addconf wg0 /etc/wireguard/wg0-peers.conf

  # addconf only adds. Remove every other key from the running tunnel, so a replaced key stops working now
  # and not only after the next restart.
  for old_key in $(s wg show wg0 peers); do
    if [ "$old_key" != "$PEER_PUBLIC_KEY" ]; then
      s wg set wg0 peer "$old_key" remove
      echo "removed old peer: $old_key"
    fi
  done
  echo "peer: ${PEER_PUBLIC_KEY} ($PEER_ADDRESS)"
fi


# -----------------------------------------------------------------------------
# 3. Firewall (everything incoming is denied except these rules)
# -----------------------------------------------------------------------------
log "firewall"

# SSH only from the administrator's network. Never lock out the person running this: stop if their own SSH
# session comes from outside that network.
if [ -n "${SSH_CONNECTION:-}" ]; then
  client_ip="${SSH_CONNECTION%% *}"
  if ! python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) in ipaddress.ip_network(sys.argv[2]) else 1)' \
         "$client_ip" "$SSH_CIDR"; then
    echo "your SSH session comes from $client_ip, outside SSH_CIDR=$SSH_CIDR: firewall left unchanged" >&2
    exit 1
  fi
fi
s ufw allow from "$SSH_CIDR" to any port 22 proto tcp comment 'SSH from the admin network' >/dev/null
# Remove the earlier rule that allowed SSH from every address (nothing happens if it is not there).
s ufw delete allow 22/tcp >/dev/null 2>&1 || true

s ufw allow from "$LAN_CIDR" to any port "$WG_PORT" proto udp comment 'WireGuard from LAN' >/dev/null
s ufw allow in on wg0 to "$TUNNEL_IP" port 3900 proto tcp comment 'Garage S3 over WireGuard' >/dev/null
s ufw --force enable >/dev/null


# -----------------------------------------------------------------------------
# 4. Garage: configuration and container
# -----------------------------------------------------------------------------
log "Garage configuration (S3 on $TUNNEL_IP:3900 only)"
s install -d -m 700 /var/lib/garage /var/lib/garage/meta /var/lib/garage/data /etc/cryfio

# Written only if missing, so the generated secrets never change on a re-run.
# The text between EOF markers is the file's content, so it stays at column 0.
if ! s test -f /etc/garage.toml; then
  s sh -c "umask 077; cat > /etc/garage.toml" <<EOF
# OM-Cryfio self-hosted cloud site: Garage (single node). S3 only on the WireGuard address.
metadata_dir = "/var/lib/garage/meta"
data_dir = "/var/lib/garage/data"
db_engine = "sqlite"
replication_factor = 1
rpc_bind_addr = "127.0.0.1:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "$(openssl rand -hex 32)"

[s3_api]
s3_region = "garage"
api_bind_addr = "$TUNNEL_IP:3900"
root_domain = ".s3.garage.localhost"

[admin]
api_bind_addr = "127.0.0.1:3903"
admin_token = "$(openssl rand -base64 32)"
metrics_token = "$(openssl rand -base64 32)"
EOF
fi
s chmod 600 /etc/garage.toml

log "Garage container (starts after WireGuard at boot)"
s install -d -m 755 /opt/cryfio/garage /etc/systemd/system/docker.service.d
s install -m 644 "$HERE/compose.yaml" /opt/cryfio/garage/compose.yaml

# Docker (and so Garage) must start after WireGuard: its address only exists once wg0 is up.
printf '%s\n' \
  '[Unit]' \
  'After=wg-quick@wg0.service' \
  'Wants=wg-quick@wg0.service' \
  | s tee /etc/systemd/system/docker.service.d/10-after-wireguard.conf >/dev/null
s systemctl daemon-reload

s docker compose -f /opt/cryfio/garage/compose.yaml up -d --quiet-pull 2>&1 \
  | grep -v -E '^ *Container .* (Running|Started)' || true

# Wait up to 60 seconds for Garage to answer.
for _ in $(seq 1 30); do
  if g status >/dev/null 2>&1; then
    break
  fi
  sleep 2
done


# -----------------------------------------------------------------------------
# 5. Garage: storage layout, bucket and access key
# -----------------------------------------------------------------------------
log "layout, bucket $BUCKET and key $KEY_NAME"

# Layout: give this node its role and capacity (only the first time).
if g status | grep -q 'NO ROLE ASSIGNED'; then
  node_id=$(g status | awk '/^[0-9a-f]{16} /{print $1; exit}')
  version=$(( $(g layout show | awk '/Current cluster layout version:/{print $NF}') + 1 ))
  g layout assign -z dc1 -c "$CAPACITY" "$node_id" >/dev/null
  g layout apply --version "$version" >/dev/null
fi

# Bucket: created only if it does not exist.
if ! g bucket info "$BUCKET" >/dev/null 2>&1; then
  g bucket create "$BUCKET" >/dev/null
fi

# Access key: created once. Garage shows its secret only at creation, so it goes
# straight into a root-only file.
if ! s test -f /etc/cryfio/garage-replica-key.txt; then
  s sh -c "umask 077; docker exec garage /garage key create $KEY_NAME 2>/dev/null > /etc/cryfio/garage-replica-key.txt"
fi

# Permission: this key may read and write this bucket only.
g bucket allow --read --write "$BUCKET" --key "$KEY_NAME" >/dev/null


# -----------------------------------------------------------------------------
# Result (values to copy into the private site's setup)
# -----------------------------------------------------------------------------
log "result"
echo "WireGuard public key: $(s cat /etc/wireguard/server.pub)"
echo "S3 endpoint:          http://$TUNNEL_IP:3900 (region garage, path-style)"
echo "bucket:               $BUCKET"
echo "access key id:        $(s awk '/Key ID/{print $NF}' /etc/cryfio/garage-replica-key.txt) (secret in /etc/cryfio/garage-replica-key.txt)"
