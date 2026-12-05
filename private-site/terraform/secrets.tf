# Reads the SOPS-encrypted files of the plan (secrets/<profile>/) and turns what the cluster needs into Kubernetes
# Secrets. Decryption happens on the operator workstation with the age key; the values are never written to the
# repository. They do end up in the local Terraform state (state/<profile>/, git-ignored), so protect that folder.
data "external" "cloud_contract" {
  program = ["bash", "-c", "sops decrypt --output-type json ${path.module}/../../secrets/${local.cfg.profile}/cloud-contract.enc.yaml | jq -c '{json: tostring}'"]
}

data "external" "app_secrets" {
  program = ["bash", "-c", "sops decrypt --output-type json ${path.module}/../../secrets/${local.cfg.profile}/app.enc.yaml | jq -c '{json: tostring}'"]
}

locals {
  contract = jsondecode(data.external.cloud_contract.result.json)
  app      = jsondecode(data.external.app_secrets.result.json)

  # Where phones reach the object store: through Traefik, unless the plan overrides it (USB test: localhost).
  s3_public_endpoint = try(local.cfg.private_site.backend.s3_public_endpoint, "") != "" ? local.cfg.private_site.backend.s3_public_endpoint : "https://${local.cfg.hosts.s3}.${local.cfg.domain}"

  backend_env = {
    SPRING_PROFILES_ACTIVE     = "dev" # the only runnable profile of the backend today: test data only
    DB_HOST                    = "cryfio-db-rw.cryfio-data.svc.cluster.local"
    DB_HOST_PORT               = "5432"
    DB_NAME                    = "cryfio"
    DB_USERNAME                = data.kubernetes_secret_v1.db_app.data["username"]
    DB_PASSWORD                = data.kubernetes_secret_v1.db_app.data["password"]
    REDIS_HOST                 = "redis.cryfio-data.svc.cluster.local"
    REDIS_PORT                 = "6379"
    SPRING_DATA_REDIS_PASSWORD = local.app.redis_password
    GARAGE_ENDPOINT            = "http://garage.cryfio-data.svc.cluster.local:3900"
    GARAGE_PRESIGNER_ENDPOINT  = local.s3_public_endpoint
    GARAGE_REGION              = "garage"
    GARAGE_BUCKET              = "om-cryfio-files"
    GARAGE_ACCESS_KEY          = local.app.garage_backend_access_key
    GARAGE_SECRET_KEY          = local.app.garage_backend_secret_key
    AUTH_FAKE_SALT_SECRET      = local.app.auth_fake_salt_secret
    AUTH_JWT_SECRET            = local.app.jwt_secret
  }
}

# The access key of the cloud-site bucket: used by the PostgreSQL backups (cryfio-data, cryfio-admin) and the
# sync job (cryfio-ops). One Secret per namespace, because a pod can only read Secrets of its own namespace.
resource "kubernetes_secret_v1" "cloud_s3" {
  for_each = toset(["cryfio-data", "cryfio-admin", "cryfio-ops"])
  metadata {
    name      = "cloud-s3"
    namespace = each.key
  }
  data = {
    ACCESS_KEY_ID     = local.contract.s3.access_key
    ACCESS_SECRET_KEY = local.contract.s3.secret_key
  }
  depends_on = [kubernetes_namespace_v1.cryfio]
}

# The replica sync reads the private site's object store with a dedicated READ-ONLY key.
resource "kubernetes_secret_v1" "private_s3" {
  metadata {
    name      = "private-s3"
    namespace = "cryfio-ops"
  }
  data = {
    ACCESS_KEY_ID     = local.app.sync_access_key
    ACCESS_SECRET_KEY = local.app.sync_secret_key
  }
  depends_on = [kubernetes_namespace_v1.cryfio]
}

# Everything the backend receives as environment variables, under the names its code reads (see
# docs/backend-handover.md). The database password is the one CloudNativePG generated for the application user; it
# is copied here because a pod can only read Secrets of its own namespace.
data "kubernetes_secret_v1" "db_app" {
  metadata {
    name      = "cryfio-db-app"
    namespace = "cryfio-data"
  }
  depends_on = [helm_release.cryfio]
}

resource "kubernetes_secret_v1" "backend_env" {
  metadata {
    name      = "backend-env"
    namespace = "cryfio-app"
  }
  data       = local.backend_env
  depends_on = [kubernetes_namespace_v1.cryfio]
}

# The password of the backend's Redis, in the namespace where Redis runs.
resource "kubernetes_secret_v1" "redis_auth" {
  metadata {
    name      = "redis-auth"
    namespace = "cryfio-data"
  }
  data = {
    REDIS_PASSWORD = local.app.redis_password
  }
  depends_on = [kubernetes_namespace_v1.cryfio]
}

resource "kubernetes_secret_v1" "grafana_admin" {
  metadata {
    name      = "grafana-admin"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  }
  data = {
    "admin-user"     = "admin"
    "admin-password" = local.app.grafana_admin_password
  }
}

resource "kubernetes_secret_v1" "dolibarr_admin" {
  metadata {
    name      = "dolibarr-admin"
    namespace = "cryfio-admin"
  }
  data = {
    DOLI_ADMIN_PASSWORD = local.app.dolibarr_admin_password
  }
  depends_on = [kubernetes_namespace_v1.cryfio]
}
