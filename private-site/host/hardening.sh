#!/usr/bin/env bash
# =============================================================================
# OM-Cryfio: server hardening
# =============================================================================
# Secures a server. Safe to run again. It:
#   1. installs pending updates and keeps automatic security updates on
#   2. sets SSH to key login only, with no root login
#
# The SSH change is validated before it is applied, and existing sessions stay
# open. Check that a NEW key login works before closing your session.
# The k3s firewall rules are added with the k3s network policies (phase 3),
# not here.
#
# Run it ON the server, as a user with sudo.
# =============================================================================
set -euo pipefail


# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
# Run a command as root, without ever asking for a password.
s() {
  sudo -n "$@"
}


# -----------------------------------------------------------------------------
# 1. Updates
# -----------------------------------------------------------------------------
s env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 update -q >/dev/null
s env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 \
  -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
  full-upgrade -y -q >/dev/null
s env DEBIAN_FRONTEND=noninteractive apt-get install -y -q unattended-upgrades >/dev/null

if [ -f /var/run/reboot-required ]; then
  echo "a reboot is required"
fi


# -----------------------------------------------------------------------------
# 2. SSH: key login only
# -----------------------------------------------------------------------------
# Named 01-... because sshd keeps the FIRST value it reads, and Ubuntu may ship
# 50-cloud-init.conf.
SSHD_CONF=/etc/ssh/sshd_config.d/01-cryfio-hardening.conf

printf '%s\n' \
  "# OM-Cryfio: key-only SSH" \
  "PasswordAuthentication no" \
  "KbdInteractiveAuthentication no" \
  "PermitRootLogin no" \
  | s tee "$SSHD_CONF.new" >/dev/null
s mv "$SSHD_CONF.new" "$SSHD_CONF"

# Apply only if sshd accepts the new config; otherwise remove it again.
if s sshd -t; then
  s systemctl reload ssh 2>/dev/null || s systemctl restart ssh
else
  s rm -f "$SSHD_CONF"
  echo "SSH config invalid, change removed" >&2
  exit 1
fi

s sshd -T | grep -E '^(passwordauthentication|permitrootlogin) '
