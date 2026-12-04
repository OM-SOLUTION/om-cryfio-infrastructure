#!/usr/bin/env bash
# =============================================================================
# OM-Cryfio private site: install k3s
# =============================================================================
# Installs k3s on the private-site server as a single-node cluster, at the
# pinned version (versions.k3s), with Traefik and local-path storage kept.
# Safe to run again: it does nothing if that version is already installed.
#
# Run it ON the server, as a user with sudo, next to k3s-config.yaml:
#   K3S_VERSION=v1.37.2+k3s1 NODE_IP=192.168.56.10 ./install-k3s.sh
# Without NODE_IP it uses the address of the default route, which is right for
# a server with one network card.
# =============================================================================
set -euo pipefail


# -----------------------------------------------------------------------------
# Settings
# -----------------------------------------------------------------------------
K3S_VERSION="${K3S_VERSION:?set K3S_VERSION (versions.k3s in the plan profile)}"

# The server's address: taken from the default route unless given.
NODE_IP="${NODE_IP:-$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')}"

# The network card that holds that address (used for the cluster network).
FLANNEL_IFACE="${FLANNEL_IFACE:-$(ip -o -4 addr show | awk -v ip="$NODE_IP" '$4 ~ "^" ip "/" {print $2; exit}')}"


# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
HERE="$(cd "$(dirname "$0")" && pwd)"

# Run a command as root, without ever asking for a password.
s() {
  sudo -n "$@"
}


# -----------------------------------------------------------------------------
# 1. k3s configuration
# -----------------------------------------------------------------------------
echo "k3s $K3S_VERSION, node address $NODE_IP on $FLANNEL_IFACE"
s install -d -m 755 /etc/rancher/k3s
sed -e "s|\${NODE_IP}|$NODE_IP|g" \
    -e "s|\${FLANNEL_IFACE}|$FLANNEL_IFACE|g" \
    "$HERE/k3s-config.yaml" \
  | s tee /etc/rancher/k3s/config.yaml >/dev/null


# -----------------------------------------------------------------------------
# 2. k3s itself (skipped if this version is already installed)
# -----------------------------------------------------------------------------
if command -v k3s >/dev/null && k3s --version | grep -qF "${K3S_VERSION}"; then
  echo "k3s $K3S_VERSION already installed"
else
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  curl -fsSL https://get.k3s.io -o "$tmp/install.sh"
  echo "installer sha256: $(sha256sum "$tmp/install.sh" | cut -d' ' -f1)"
  s env INSTALL_K3S_VERSION="$K3S_VERSION" sh "$tmp/install.sh"
fi


# -----------------------------------------------------------------------------
# 3. Wait until the node is ready
# -----------------------------------------------------------------------------
# The node object appears a few seconds after the service starts; wait for it,
# then for Ready.
for _ in $(seq 1 60); do
  if s k3s kubectl get nodes --no-headers 2>/dev/null | grep -q .; then
    break
  fi
  sleep 5
done

s k3s kubectl wait --for=condition=Ready node --all --timeout=300s
s k3s kubectl get nodes -o wide
