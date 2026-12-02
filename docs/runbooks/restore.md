# Restore

How to bring the database and the files back from the cloud bucket. Status of each procedure is stated: **drilled** means it
was run and measured on the local plan, **not drilled** means it is written from the design and still has to be rehearsed.

What the bucket holds (`om-cryfio-replica` on the cloud site): `postgres/` and `dolibarr/` (base backups and archived
write-ahead log of the two databases, written by the Barman Cloud plugin) and `files/` (the encrypted files, copied by
the `s3-sync` job every 30 minutes). Garage has no versioning, so the bucket is a **mirror**: a deletion in the private
store reaches the bucket at the next sync (`--max-delete 50` is the only brake). Pause the sync before any recovery work:
`kubectl -n cryfio-ops patch cronjob s3-sync -p '{"spec":{"suspend":true}}'` (set it back to `false` afterwards).

## 1. Recover the main database into a new cluster (drilled)

Needs only the cluster, the operator with the Barman Cloud plugin, and the bucket credentials. In a scratch or the final
namespace (the `ObjectStore` and the `cloud-s3` Secret must be in the same namespace as the recovering cluster; copy them
from `cryfio-data`):

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: restored, namespace: <namespace>}
spec:
  instances: 1
  imageName: <versions.postgres_image from the plan config>
  storage: {size: 5Gi, storageClass: local-path}
  bootstrap:
    recovery:
      source: origin            # add  recoveryTarget: {targetTime: "2026-11-28 20:00:00+00"}  for point-in-time
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters: {barmanObjectName: cryfio-replica, serverName: cryfio-db}   # dolibarr-db: dolibarr-replica / dolibarr-db
```

A recovered cluster does not archive until `spec.plugins` is added back. Check: `kubectl -n <namespace> get cluster restored`
reaches "Cluster in healthy state"; query a table you know.

**Measured on the local plan (2026-11-28, step 143):** recovery of the main database (7.8 MB) took **63 seconds** from creating
the cluster to ready. The data written after the last archived log file is lost: in the test, row A (archived) came back and
row B (written afterwards) did not. The window is bounded by `archive_timeout` = **300 seconds** (checked in the live
database), so the data loss is at most about 5 minutes. Against the SRS targets (at most 1 hour of data lost, back within
24 hours): met for this database size; recovery time grows with the amount of data and has to be re-measured with realistic
volumes.

## 2. Recover the encrypted files (drilled on the replacement server, 2026-11-28)

With the sync paused, run `scripts/restore-files.sh` (needs `RCLONE_IMAGE` and `CLOUD_ENDPOINT`, see its header): it copies
`files/` from the cloud bucket into the private store with the backend key (read-only on the cloud side), then checks both
sides. Measured: 3 objects, 7 MiB, about 5 seconds; checksums read back through `https://s3.<domain>` matched. Resume the sync
only when the private store is complete, otherwise the sync would delete what is missing from the bucket.

## 3. Lose the whole private-site server (drilled, 2026-11-28)

The replacement is a **recovery plan**: a profile with `recovery.enabled: true` (see `profiles/drill.example.yaml`). In that mode
the chart restores both databases from the bucket instead of creating them empty, archives them under a new name
(`cryfio-db-r1`, so they never mix with the lost server's archive) and starts the replica sync **suspended** (an empty store
would otherwise wipe the replica).

1. Build the server: `install.md` steps 2 and 3 (host scripts: `hardening.sh`, `wireguard.sh` with a new key and a free tunnel
   address, `install-k3s.sh`). The age private key is not in the repository: it must come from the operator's own backup.
2. On the cloud-site server register the new key: `sudo wg set wg0 peer <public key> allowed-ips <address>/32`, and make it
   permanent with `PEER_PUBLIC_KEY=... PEER_ADDRESS=... bash setup.sh`. `setup.sh` keeps only that peer: the lost server's key is
   revoked at once (during a rehearsal with the original server still in use, use only the `wg set` command). Needs a person with sudo
   on the cloud site.
3. Copy `secrets/<plan>` for the new plan, then `make cluster PROFILE=<recovery plan>`.
4. `scripts/init-garage.sh <plan>` (bucket and keys), then `scripts/restore-files.sh` (section 2).
5. Check the data, then switch to the normal plan (`recovery.enabled: false`) so the sync runs again, after the new archive has
   its first base backup.

**Measured (local plan, 2026-11-28, one run):**

| Phase | Time |
|---|---|
| New server from the installer ISO to SSH (unattended install) | about 9 minutes |
| Host scripts: hardening, WireGuard, k3s | about 2 minutes |
| Register the new key on the cloud site (a person) | about 1 to 5 minutes |
| `make cluster`: all namespaces, operators, monitoring, our chart | 6 minutes |
| Both databases restored and healthy | about 1 minute after the chart was applied |
| Bucket, keys and files (7 MiB) | under 1 minute (scripts) |
| **Total, server lost to everything back** | about 40 minutes on the clock, about 25 minutes without my debugging |

The data: files came back byte for byte. Databases came back up to the last archived write-ahead log; a marker written in the
last minutes before the shutdown was **not** present (most likely cause, not proven: it was written in the same statement batch as the log
switch, so its commit fell into a log file that was never archived because the server was powered off two minutes later). That is the expected loss
window of at most `archive_timeout` (300 s) plus the time to the last archive; rows written about 30 minutes before the loss
were restored. A cleaner marker test (separate commit, then switch) is still worth repeating.

**Not covered by the backups (found by the drill):** Dolibarr's own files (its `conf.php`, `install.lock` and documents live on
persistent volumes of the lost server; only its database is in the bucket), and the monitoring history (Prometheus data).
After a replacement, Dolibarr comes back as a fresh installation pointing at the restored database and has to be configured
again until a backup of its volumes is added.

## 4. The cloud site is lost

The private site keeps working; replication and archiving fail (alerts `CryfioSyncStale`, `CryfioArchivingFailing`). Rebuild
the cloud site with `cloud-site/selfhosted/host/setup.sh` (or the AWS version), regenerate the cloud contract, run
`make cluster`, and take a new base backup (`Backup` resource, method `plugin`): the archive restarts from the next backup.
