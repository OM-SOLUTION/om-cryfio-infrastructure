# The private site's object store: Garage from its official chart (decision: Garage everywhere, MinIO is no longer
# published). One node, SQLite metadata (as on the cloud site), no cluster-wide permissions (Kubernetes peer
# discovery is not needed for one node). Images are pinned by digest: the chart's own image and its init image.
locals {
  garage_image  = regex("^([^:]+):(.+)$", local.cfg.versions.garage_chart_image)
  busybox_image = regex("^([^:]+):(.+)$", local.cfg.versions.busybox_image)
}

resource "helm_release" "garage" {
  name      = "garage"
  namespace = "cryfio-data"
  chart     = "${var.charts_dir}/garage-${local.cfg.versions.garage_chart}.tgz"
  wait      = true
  timeout   = 600
  values = [yamlencode({
    garage = {
      singleNode        = true
      dbEngine          = "sqlite"
      kubernetesSkipCrd = true
      noClusterRole     = true
      s3 = {
        api = { region = "garage", rootDomain = ".s3.${local.cfg.domain}" }
      }
    }
    persistence = {
      meta = { size = "1Gi" }
      data = { size = "10Gi" }
    }
    # Closes the "restricted" pod-security warnings that the chart's defaults leave open.
    podSecurityContext = { seccompProfile = { type = "RuntimeDefault" } }
    securityContext    = { allowPrivilegeEscalation = false }
    image              = { repository = local.garage_image[0], tag = local.garage_image[1] }
    initImage          = { repository = local.busybox_image[0], tag = local.busybox_image[1] }
  })]
  depends_on = [kubernetes_namespace_v1.cryfio]
}
