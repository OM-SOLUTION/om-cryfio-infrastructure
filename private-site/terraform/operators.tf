# Third-party operators from their official charts, pinned (versions.* in the plan config). The chart archives
# are read from charts_dir.
# cert-manager: HTTPS certificates. CloudNativePG: runs and backs up PostgreSQL. The Barman Cloud plugin: sends
# PostgreSQL's WAL and backups to the S3 bucket; it must live in the operator's namespace and needs cert-manager.
resource "helm_release" "cert_manager" {
  name             = "cert-manager"
  namespace        = "cert-manager"
  create_namespace = true
  chart            = "${var.charts_dir}/cert-manager-${local.cfg.versions.cert_manager_chart}.tgz"
  wait             = true
  timeout          = 600
  set = [
    { name = "crds.enabled", value = "true" },
    # Certificate expiry metrics for the alerts: needs the ServiceMonitor CRD, so the monitoring stack goes first.
    { name = "prometheus.servicemonitor.enabled", value = "true" },
  ]
  depends_on = [helm_release.kube_prometheus_stack]
}

resource "helm_release" "cloudnative_pg" {
  name             = "cnpg"
  namespace        = "cnpg-system"
  create_namespace = true
  chart            = "${var.charts_dir}/cloudnative-pg-${local.cfg.versions.cloudnative_pg_chart}.tgz"
  wait             = true
  timeout          = 600
}

resource "helm_release" "plugin_barman_cloud" {
  name       = "plugin-barman-cloud"
  namespace  = "cnpg-system"
  chart      = "${var.charts_dir}/plugin-barman-cloud-${local.cfg.versions.plugin_barman_cloud_chart}.tgz"
  wait       = true
  timeout    = 600
  depends_on = [helm_release.cloudnative_pg, helm_release.cert_manager]
}
