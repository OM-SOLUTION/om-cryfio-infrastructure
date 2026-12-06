# Our own chart (private-site/charts/cryfio), with values taken from the plan's merged config and from the
# non-secret parts of the cloud contract (endpoint and bucket). It needs cert-manager (certificate issuer), the
# PostgreSQL operator and its backup plugin (database clusters), the namespaces, and the access-key Secrets.
# Terraform does not notice edits to the files of a chart kept in a local folder (only its version and values), so
# a hash of every chart file is passed as a value: any template change then triggers an upgrade.
locals {
  chart_dir  = "${path.module}/../charts/cryfio"
  chart_hash = sha1(join("", [for f in sort(tolist(fileset(local.chart_dir, "**"))) : filesha1("${local.chart_dir}/${f}")]))
}

resource "helm_release" "cryfio" {
  name      = "cryfio"
  namespace = "cryfio-ops"
  chart     = "${path.module}/../charts/cryfio"
  wait      = true
  timeout   = 900
  values = [yamlencode({
    chartHash = local.chart_hash
    # Redis reads its password only when it starts: this fingerprint restarts it when the password changes.
    redisAuthHash = nonsensitive(sha256(local.app.redis_password))
    tls           = { mode = local.cfg.tls.mode }
    acme          = local.cfg.acme
    namespaces    = local.namespaces
    domain        = local.cfg.domain
    hosts         = local.cfg.hosts
    recovery = {
      enabled       = local.cfg.recovery.enabled
      sourceSuffix  = local.cfg.recovery.source_suffix
      archiveSuffix = local.cfg.recovery.archive_suffix
      resumeSync    = local.cfg.recovery.resume_sync
    }
    images = {
      postgres = local.cfg.versions.postgres_image
      dolibarr = local.cfg.versions.dolibarr_image
      rclone   = local.cfg.versions.rclone_image
      busybox  = local.cfg.versions.busybox_image
      redis    = local.cfg.versions.redis_image
    }
    s3 = {
      endpointUrl = local.contract.s3.endpoint_url
      bucket      = local.contract.s3.bucket
      region      = local.contract.s3.region
    }
    postgres = { sharedBuffers = local.cfg.private_site.postgres.shared_buffers }
    resources = {
      postgres   = local.cfg.private_site.resources.postgres
      dolibarrDb = local.cfg.private_site.resources.dolibarr_db
      dolibarr   = local.cfg.private_site.resources.dolibarr
      redis      = local.cfg.private_site.resources.redis
      sync       = local.cfg.private_site.resources.sync
      cronjobs   = local.cfg.private_site.resources.cronjobs
    }
  })]
  depends_on = [
    helm_release.cert_manager,
    helm_release.cloudnative_pg,
    helm_release.plugin_barman_cloud,
    kubernetes_namespace_v1.cryfio,
    kubernetes_secret_v1.cloud_s3,
    kubernetes_secret_v1.private_s3,
    kubernetes_secret_v1.dolibarr_admin,
    kubernetes_secret_v1.redis_auth,
    helm_release.kube_prometheus_stack,
  ]
}
