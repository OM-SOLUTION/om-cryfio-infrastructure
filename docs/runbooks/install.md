# Install

How to build the platform from nothing, for the `local` plan (two Ubuntu Server 24.04 servers on one network). Each step ends
with a check. Written from the order that worked on 2026-11-28.

**What you need:** an operator workstation with WSL (Ubuntu 24.04), `make`, `python3` with PyYAML, and the tools pinned in
`config.example.yaml` (Terraform, kubectl, Helm, sops, age); the repository; two servers with SSH key login and `sudo`
(`private-site/host/hardening.sh` makes SSH key-only, so install your key first). On this workstation WSL downloads are very
slow: download through Windows and copy into WSL.

## 1. Plan and secrets

1. `cp profiles/local.example.yaml profiles/local.yaml`, adjust it (cloud endpoint, node address), then `make plan PROFILE=local`:
   it lists what is still unfilled and writes `build/local/config.yaml`.
2. `age-keygen -o ~/.config/sops/age/keys.txt` (back it up elsewhere; it is not in the repository), put its public key into `.sops.yaml`.
3. Create `secrets/local/app.enc.yaml` (Dolibarr admin password, Garage key pairs for the backend and the sync job, Grafana admin password,
   JWT secret: random values written with `sops set`) and `secrets/local/cloud-contract.enc.yaml` after step 3 (values listed in
   `cloud-site/contract/outputs-schema.md`; keys of both files in `secrets/README.md`). Check: `sops decrypt` works on both.
   These files are **git-ignored** (the repository is public): back them up with the age key, and copy them to a new workstation.

## 2. Cloud-site server

Copy `cloud-site/selfhosted/host/` and `cloud-site/contract/wireguard-server.conf.tftpl` to it and run `bash setup.sh` (safe to repeat).
It installs Docker and WireGuard, closes the firewall except SSH and WireGuard from the local network, runs Garage with its S3 API only
on the tunnel address, and creates the bucket and the access key. Check: it prints the WireGuard public key, the S3 endpoint and the key id;
the secret is in `/etc/cryfio/garage-replica-key.txt` (root only). Build the cloud contract file from those values.

## 3. Private-site server

Copy `private-site/host/` to it, then: `./hardening.sh`, `./power-settings.sh` (does nothing on a virtual machine),
`SERVER_PUBLIC_KEY=<cloud public key> SERVER_ENDPOINT=<cloud address>:51820 ./wireguard.sh` (prints this server's public key),
`K3S_VERSION=<versions.k3s> NODE_IP=<fixed address> ./install-k3s.sh`. Then on the cloud site re-run `PEER_PUBLIC_KEY=<printed key> bash setup.sh`.
Check: `ping 10.99.0.1` works from the private site, `kubectl get nodes` shows Ready.

## 4. Deploy the cluster

Copy the admin kubeconfig from the server (`/etc/rancher/k3s/k3s.yaml`, server address replaced by the node address) to `~/.kube/<name>.yaml`
(mode 600), put the verified chart archives into `build/charts/` and the providers into the Terraform mirror, then
`make cluster PROFILE=local`, read the plan, approve. Check: `kubectl get pods -A` all Running or Completed; both `Cluster` resources
healthy; `kubectl -n cryfio-data get backup` shows a completed backup.

## 5. After the first deploy

- Garage on the private site: `scripts/init-garage.sh <plan>` creates the bucket `om-cryfio-files` and imports the two key
  pairs from the SOPS file (backend read and write, sync read only). Safe to repeat. (Drilled on a replacement server.)
- Dolibarr: `scripts/install-dolibarr.sh` once; then `kubectl -n cryfio-admin port-forward svc/dolibarr 8081:80`.
- Check the whole system: `https://api.<domain>/health` answers OK, `https://s3.<domain>` accepts a signed request, the alert rules are
  loaded in Prometheus, and a stopped tunnel makes a sync job fail and `CryfioJobFailed` fire (see `setup-log` step 141 for the exact test).

## Open points of this guide

The cloud contract and application secrets are not yet produced by a script; the steps above describe them. This guide was
exercised end to end on a second, empty server in the restore drill (see `restore.md`); a few steps there needed a person on the
cloud site (registering the new WireGuard key).
