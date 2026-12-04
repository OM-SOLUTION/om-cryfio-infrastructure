# Bucket and access key (Terraform stack not written)

This folder is reserved for the self-hosted counterpart of the AWS stack in `../../aws/`. It holds no Terraform code yet.

Today `../host/setup.sh`, run on the cloud server, does this work: it creates the replica bucket in Garage and an access key limited to that bucket. The key's secret stays on the server in `/etc/cryfio/garage-replica-key.txt`. The operator builds the cloud contract file from the printed values (keys in `../../contract/outputs-schema.md`, steps in `docs/runbooks/install.md`).

Garage supports neither versioning nor the expiry of old versions, so on these points the bucket differs from the AWS one (see `../../contract/bucket-settings.yaml`).
