# Self-hosted version

The cloud site on a dedicated Linux server: a WireGuard server and Garage (S3-compatible), with Garage's S3 API
listening only on the WireGuard address, so the bucket is reachable only through the tunnel.

`host/setup.sh` sets the server up and is safe to run again (copy `host/` and
`../contract/wireguard-server.conf.tftpl` to the server, then run `setup.sh` there).

**Store: Garage, not MinIO** (decided 2026-11-28): MinIO is no longer published (its images and binaries were
withdrawn and its source is archived). Garage cannot mirror everything the AWS bucket does; the differences are
listed in `../contract/bucket-settings.yaml`:

- no versioning and no 14-day non-current expiry (the undo window exists only on AWS);
- no server-side encryption (the objects are already encrypted on the phone);
- no TLS on the S3 API itself (it is reached only inside the WireGuard tunnel).
