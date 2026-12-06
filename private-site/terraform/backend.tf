# The backend has its own small chart (private-site/charts/backend) because of ordering: its Secret needs the
# database password, which exists only after the cryfio chart has created the database.
locals {
  backend_chart_dir  = "${path.module}/../charts/backend"
  backend_chart_hash = sha1(join("", [for f in sort(tolist(fileset(local.backend_chart_dir, "**"))) : filesha1("${local.backend_chart_dir}/${f}")]))
  backend_image      = local.cfg.private_site.backend.image == "" ? "" : "${local.cfg.private_site.backend.image}:${local.cfg.private_site.backend.tag}"
}

resource "helm_release" "backend" {
  name      = "backend"
  namespace = "cryfio-app"
  chart     = local.backend_chart_dir
  wait      = true
  timeout   = 600
  values = [yamlencode({
    chartHash     = local.backend_chart_hash
    image         = local.backend_image # empty: the stub is deployed instead
    stubImage     = local.cfg.versions.busybox_image
    replicas      = local.cfg.private_site.backend.replicas
    envHash       = nonsensitive(sha1(jsonencode(local.backend_env))) # restarts the pods when a setting changes
    resources     = local.cfg.private_site.resources.backend
    stubResources = local.cfg.private_site.resources.backend_stub
  })]
  depends_on = [helm_release.cryfio, kubernetes_secret_v1.backend_env]
}
