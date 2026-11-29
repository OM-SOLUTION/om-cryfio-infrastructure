#!/usr/bin/env bash
# =============================================================================
# OM-Cryfio: never sleep
# =============================================================================
# Stops a physical server from sleeping or suspending, so it stays online at
# all times. On a virtual machine or a cloud server it does nothing (the host
# decides there). Safe to run again.
#
# Run it ON the server, as a user with sudo.
# =============================================================================
set -euo pipefail

if systemd-detect-virt --quiet; then
  echo "virtual machine ($(systemd-detect-virt)): nothing to do"
  exit 0
fi

sudo -n systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
