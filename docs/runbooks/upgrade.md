# Upgrade

The routine for keeping the platform current, and how to move each part to a newer version. Everything is pinned
(`versions:` in `config.example.yaml`, images by digest), so nothing changes by itself.

## Check (monthly, and before every deployment)

1. `make plan PROFILE=<name>` to write the merged config, then `scripts/verify-images.sh build/<name>/config.yaml`. It checks that every
   pinned chart, image and the k3s release still exist and that every digest still matches (drilled: 12 of 12 passed on 2026-11-28).
   It checks existence and integrity, not freshness.
2. Look for newer versions from the official sources: k3s `https://update.k3s.io/v1-release/channels` (stable), chart indexes
   (`charts.jetstack.io`, `cloudnative-pg.github.io/charts`, `prometheus-community.github.io/helm-charts`, `garagehq.deuxfleurs.fr/_helm`, `grafana-community.github.io/helm-charts` for Loki,
   `grafana.github.io/helm-charts` for Alloy),
   image tags on their registries, Terraform providers on `registry.terraform.io`. Read each project's release notes first.
3. Never write a version you have not looked up; replace `tag@digest` pairs together and re-run `verify-images.sh`.

## Move a part (not drilled unless stated)

Take a base backup first (`Backup` resource, method `plugin`, in each database namespace) and check the sync ran.

- **Charts and images:** change the version in the profile or in `config.example.yaml`, download the chart archive into `build/charts/`
  (through Windows on this workstation: WSL downloads are very slow), put its SHA-256 (the `digest` of that version in the chart index)
  under `chart_sha256`, run `verify-images.sh`, then `make cluster PROFILE=<name>` and read the plan before approving it. `make cluster`
  stops if an archive in `build/charts/` differs from its pinned SHA-256. Roll back with `helm rollback <release> -n <namespace>` or by
  restoring the old version and applying again. Chart CRDs are installed once; a chart upgrade may need its CRDs applied by hand
  (read the chart's notes).
- **k3s:** `K3S_VERSION=<new> NODE_IP=<address> ./install-k3s.sh` on the server (it installs the pinned version over the old one,
  restarting k3s; the single node is unavailable for a short time). Check `kubectl get nodes` and that all pods are back.
- **PostgreSQL major version:** not a simple image change; plan it as a separate migration with a restore test first.
- **Terraform and providers:** new provider versions go into `providers.tf` and the local mirror (`~/.terraform.d/cryfio-mirror`) with
  their checksums; run `terraform init -upgrade`, then plan.
- **Operating systems:** `sudo apt update && sudo apt full-upgrade` on each server (unattended security updates are on); reboot when
  `/var/run/reboot-required` exists, one server at a time, and check the tunnel and the alerts afterwards.

After any change: `make cluster PROFILE=<name>` must report "No changes", `kubectl get pods -A` shows nothing unhealthy, and the
alerts in Prometheus are quiet.
