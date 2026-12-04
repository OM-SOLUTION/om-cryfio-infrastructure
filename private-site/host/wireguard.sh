#!/usr/bin/env bash
# =============================================================================
# OM-Cryfio private site: WireGuard tunnel to the cloud site
# =============================================================================
# Sets up the private site's end of the WireGuard tunnel ON the private-site
# server (decision of 2026-11-28: WireGuard runs on the host, not as a pod).
# Safe to run again.
#
# - The private key is generated on this server and never leaves it.
# - Only the cloud-site server's tunnel address is routed into the tunnel, so
#   pods reach the bucket through the server's routes and nothing else changes.
# - The tunnel starts before k3s at boot.
#
# Run it ON the server, as a user with sudo:
#   SERVER_PUBLIC_KEY=... SERVER_ENDPOINT=192.168.1.44:51820 ./wireguard.sh
# It prints this server's public key, which the cloud site needs
# (PEER_PUBLIC_KEY for its setup.sh).
# =============================================================================
set -euo pipefail


# -----------------------------------------------------------------------------
# Settings (each can be overridden from the environment)
# -----------------------------------------------------------------------------
SERVER_PUBLIC_KEY="${SERVER_PUBLIC_KEY:-}"           # wireguard.server_public_key from the cloud contract
SERVER_ENDPOINT="${SERVER_ENDPOINT:-}"               # wireguard.server_endpoint (address:port)
CLIENT_ADDRESS="${CLIENT_ADDRESS:-10.99.0.2/32}"     # this server's tunnel address
CLOUD_NETWORK="${CLOUD_NETWORK:-10.99.0.1/32}"       # wireguard.cloud_network_cidr: what goes into the tunnel


# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
# Run a command as root, without ever asking for a password.
s() {
  sudo -n "$@"
}


# -----------------------------------------------------------------------------
# 1. Package and key pair
# -----------------------------------------------------------------------------
s env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -q wireguard-tools >/dev/null

# The private key is created once and never leaves the server.
s install -d -m 700 /etc/wireguard
if ! s test -f /etc/wireguard/client.key; then
  wg genkey | s tee /etc/wireguard/client.key >/dev/null
fi
s chmod 600 /etc/wireguard/client.key
echo "this server's public key: $(s sh -c 'wg pubkey < /etc/wireguard/client.key')"

# Without the cloud site's key and address the tunnel cannot be configured yet.
if [ -z "$SERVER_PUBLIC_KEY" ] || [ -z "$SERVER_ENDPOINT" ]; then
  echo "SERVER_PUBLIC_KEY and SERVER_ENDPOINT not set: key prepared, tunnel not configured yet"
  exit 0
fi


# -----------------------------------------------------------------------------
# 2. Tunnel configuration (restart only if it changed)
# -----------------------------------------------------------------------------
# The text between EOF markers is the file's content, so it stays at column 0.
s tee /etc/wireguard/wg0.conf.new >/dev/null <<EOF
# OM-Cryfio private site: WireGuard tunnel to the cloud site. Only $CLOUD_NETWORK is routed through it.
[Interface]
Address = $CLIENT_ADDRESS
PostUp = wg set %i private-key /etc/wireguard/client.key

[Peer]
PublicKey = $SERVER_PUBLIC_KEY
Endpoint = $SERVER_ENDPOINT
AllowedIPs = $CLOUD_NETWORK
PersistentKeepalive = 25
EOF

if ! s cmp -s /etc/wireguard/wg0.conf.new /etc/wireguard/wg0.conf 2>/dev/null; then
  s install -m 600 /etc/wireguard/wg0.conf.new /etc/wireguard/wg0.conf
  s systemctl enable wg-quick@wg0 >/dev/null 2>&1
  s systemctl restart wg-quick@wg0
fi
s rm -f /etc/wireguard/wg0.conf.new
s systemctl enable --now wg-quick@wg0 >/dev/null 2>&1


# -----------------------------------------------------------------------------
# 3. Fail closed
# -----------------------------------------------------------------------------
# A low-priority blackhole route for the tunnel range. While the tunnel is up
# its own, more specific route wins; when it is down, traffic for the cloud site
# is dropped here instead of leaving by the default route.
s tee /etc/systemd/system/cryfio-tunnel-blackhole.service >/dev/null <<'EOF'
[Unit]
Description=OM-Cryfio: drop cloud-site traffic when the WireGuard tunnel is down
Before=wg-quick@wg0.service
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/ip route replace blackhole 10.99.0.0/29 metric 4000

[Install]
WantedBy=multi-user.target
EOF
s systemctl daemon-reload
s systemctl enable --now cryfio-tunnel-blackhole.service >/dev/null 2>&1


# -----------------------------------------------------------------------------
# 4. Start order: k3s after the tunnel
# -----------------------------------------------------------------------------
# So the database's log archiving has a path from the start.
s install -d -m 755 /etc/systemd/system/k3s.service.d
printf '%s\n' \
  '[Unit]' \
  'After=wg-quick@wg0.service' \
  'Wants=wg-quick@wg0.service' \
  | s tee /etc/systemd/system/k3s.service.d/10-after-wireguard.conf >/dev/null
s systemctl daemon-reload


# -----------------------------------------------------------------------------
# Result
# -----------------------------------------------------------------------------
s wg show wg0 | grep -E 'interface|peer|endpoint|allowed ips|latest handshake' || true
