#!/usr/bin/env bash
# Sets up the self-hosted cloud-site server, and is safe to run again: packages, no sleep, the WireGuard server,
# the firewall, and Garage serving S3 only on the WireGuard address, with the replica bucket and the private
# site's access key (read and write on that bucket only). Secrets are generated on the server and kept in
# root-only files; nothing secret is printed.
# Run it ON the cloud-site server, as a user with sudo, from a folder holding this script, compose.yaml and
# wireguard-server.conf.tftpl (copied from cloud-site/contract/).
set -euo pipefail

TUNNEL_ADDRESS="${TUNNEL_ADDRESS:-10.99.0.1/29}"   # cloud.wireguard.tunnel_cidr, first address
WG_PORT="${WG_PORT:-51820}"                         # cloud.wireguard.port
LAN_CIDR="${LAN_CIDR:-192.168.1.0/24}"              # where the private site's tunnel arrives from
BUCKET="${BUCKET:-om-cryfio-replica}"               # cloud.bucket.name
KEY_NAME="${KEY_NAME:-cryfio-private-site}"
CAPACITY="${CAPACITY:-300G}"                        # space Garage may use on this server
PEER_PUBLIC_KEY="${PEER_PUBLIC_KEY:-}"              # the private site's WireGuard public key (optional)
PEER_ADDRESS="${PEER_ADDRESS:-10.99.0.2/32}"        # the private site's tunnel address

HERE="$(cd "$(dirname "$0")" && pwd)"
TUNNEL_IP="${TUNNEL_ADDRESS%/*}"
s() { sudo -n "$@"; }
g() { s docker exec garage /garage "$@" 2>&1 | grep -v -E 'INFO|negotiating|Connection established'; }
log() { printf '== %s\n' "$*"; }

log "packages"
s env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -q \
  docker.io docker-compose-v2 wireguard-tools ufw openssl >/dev/null

log "never sleep"
s systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1

log "WireGuard server wg0 ($TUNNEL_ADDRESS, UDP $WG_PORT)"
s install -d -m 700 /etc/wireguard
s test -f /etc/wireguard/server.key || wg genkey | s tee /etc/wireguard/server.key >/dev/null
s chmod 600 /etc/wireguard/server.key
s sh -c 'wg pubkey < /etc/wireguard/server.key > /etc/wireguard/server.pub'
sed -e "s|\${server_address}|$TUNNEL_ADDRESS|" -e "s|\${listen_port}|$WG_PORT|" \
    -e "s|\${private_key_file}|/etc/wireguard/server.key|" "$HERE/wireguard-server.conf.tftpl" \
  | s tee /etc/wireguard/wg0.conf.new >/dev/null
if ! s cmp -s /etc/wireguard/wg0.conf.new /etc/wireguard/wg0.conf 2>/dev/null; then
  s install -m 600 /etc/wireguard/wg0.conf.new /etc/wireguard/wg0.conf
  s systemctl enable wg-quick@wg0 >/dev/null 2>&1; s systemctl restart wg-quick@wg0
fi
s rm -f /etc/wireguard/wg0.conf.new
s systemctl enable --now wg-quick@wg0 >/dev/null 2>&1
if [ -n "$PEER_PUBLIC_KEY" ]; then
  printf '%s\n' "# The private site (only peer)." "[Peer]" "PublicKey = $PEER_PUBLIC_KEY" "AllowedIPs = $PEER_ADDRESS" \
    | s tee /etc/wireguard/wg0-peers.conf >/dev/null
  s chmod 600 /etc/wireguard/wg0-peers.conf
  s wg addconf wg0 /etc/wireguard/wg0-peers.conf
  echo "peer: ${PEER_PUBLIC_KEY} ($PEER_ADDRESS)"
fi

log "firewall"
s ufw allow 22/tcp >/dev/null
s ufw allow from "$LAN_CIDR" to any port "$WG_PORT" proto udp comment 'WireGuard from LAN' >/dev/null
s ufw allow in on wg0 to "$TUNNEL_IP" port 3900 proto tcp comment 'Garage S3 over WireGuard' >/dev/null
s ufw --force enable >/dev/null

log "Garage configuration (S3 on $TUNNEL_IP:3900 only)"
s install -d -m 700 /var/lib/garage /var/lib/garage/meta /var/lib/garage/data /etc/cryfio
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
printf '%s\n' '[Unit]' 'After=wg-quick@wg0.service' 'Wants=wg-quick@wg0.service' \
  | s tee /etc/systemd/system/docker.service.d/10-after-wireguard.conf >/dev/null
s systemctl daemon-reload
s docker compose -f /opt/cryfio/garage/compose.yaml up -d --quiet-pull 2>&1 | grep -v -E '^ *Container .* (Running|Started)' || true
for _ in $(seq 1 30); do g status >/dev/null 2>&1 && break; sleep 2; done

log "layout, bucket $BUCKET and key $KEY_NAME"
if g status | grep -q 'NO ROLE ASSIGNED'; then
  nid=$(g status | awk '/^[0-9a-f]{16} /{print $1; exit}')
  ver=$(( $(g layout show | awk '/Current cluster layout version:/{print $NF}') + 1 ))
  g layout assign -z dc1 -c "$CAPACITY" "$nid" >/dev/null
  g layout apply --version "$ver" >/dev/null
fi
g bucket info "$BUCKET" >/dev/null 2>&1 || g bucket create "$BUCKET" >/dev/null
if ! s test -f /etc/cryfio/garage-replica-key.txt; then
  s sh -c "umask 077; docker exec garage /garage key create $KEY_NAME 2>/dev/null > /etc/cryfio/garage-replica-key.txt"
fi
g bucket allow --read --write "$BUCKET" --key "$KEY_NAME" >/dev/null

log "result"
echo "WireGuard public key: $(s cat /etc/wireguard/server.pub)"
echo "S3 endpoint:          http://$TUNNEL_IP:3900 (region garage, path-style)"
echo "bucket:               $BUCKET"
echo "access key id:        $(s awk '/Key ID/{print $NF}' /etc/cryfio/garage-replica-key.txt) (secret in /etc/cryfio/garage-replica-key.txt)"
