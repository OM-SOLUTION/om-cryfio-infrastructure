#!/usr/bin/env bash
# Secures a server, and is safe to run again: installs pending updates, keeps automatic security updates on, and
# sets SSH to key login only with no root login. The SSH change is validated before it is applied and existing
# sessions stay open. Check that a NEW key login works before closing your session.
# The k3s firewall rules are added with the k3s network policies (phase 3), not here.
set -euo pipefail
s() { sudo -n "$@"; }

s env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 update -q >/dev/null
s env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 \
  -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade -y -q >/dev/null
s env DEBIAN_FRONTEND=noninteractive apt-get install -y -q unattended-upgrades >/dev/null
[ -f /var/run/reboot-required ] && echo "a reboot is required"

# Named 01-... because sshd keeps the FIRST value it reads, and Ubuntu may ship 50-cloud-init.conf.
f=/etc/ssh/sshd_config.d/01-cryfio-hardening.conf
printf '%s\n' "# OM-Cryfio: key-only SSH" "PasswordAuthentication no" "KbdInteractiveAuthentication no" "PermitRootLogin no" \
  | s tee "$f.new" >/dev/null
s mv "$f.new" "$f"
if s sshd -t; then
  s systemctl reload ssh 2>/dev/null || s systemctl restart ssh
else
  s rm -f "$f"; echo "SSH config invalid, change removed" >&2; exit 1
fi
s sshd -T | grep -E '^(passwordauthentication|permitrootlogin) '
