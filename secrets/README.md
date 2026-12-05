# Secrets

Passwords, keys and connection details of a deployment, one folder per plan (`secrets/<profile>/`). They are encrypted with
SOPS and age, but **they are not committed**: this repository is public, and encrypted values in a public repository stay
readable to anyone who one day gets the age key. `.gitignore` excludes `secrets/*/*.enc.yaml`. Keep a copy of the folder and
of the age private key (never stored here) somewhere other than the operator's workstation.

Create the two files of a plan with `sops` (the public key is in `.sops.yaml`), for example `sops secrets/<profile>/app.enc.yaml`.

## `app.enc.yaml`
| Key | Content |
|---|---|
| `dolibarr_admin_password` | first administrator of Dolibarr |
| `grafana_admin_password` | Grafana administrator |
| `jwt_secret` | signs the backend's bearer tokens: Base64URL of exactly 32 bytes |
| `auth_fake_salt_secret` | any long random string, used by the backend's login |
| `redis_password` | password of the backend's Redis |
| `garage_backend_access_key`, `garage_backend_secret_key` | the backend's key on the file store (read and write); Garage key ids look like `GK` + 24 hex characters, secrets are 64 hex characters |
| `sync_access_key`, `sync_secret_key` | the replica sync's key on the file store (read only) |

## `cloud-contract.enc.yaml`
The values the cloud site exports (see `cloud-site/contract/outputs-schema.md`): `wireguard.server_endpoint`,
`wireguard.server_public_key`, `wireguard.port`, `wireguard.tunnel_cidr`, `wireguard.cloud_network_cidr`,
`s3.endpoint_url`, `s3.bucket`, `s3.region`, `s3.access_key`, `s3.secret_key`.
