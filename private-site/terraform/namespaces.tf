# The four namespaces that separate the platform (AR-13). NetworkPolicies between them come with the cryfio chart.
locals {
  namespaces = ["cryfio-app", "cryfio-data", "cryfio-admin", "cryfio-ops"]
}

resource "kubernetes_namespace_v1" "cryfio" {
  for_each = toset(local.namespaces)
  metadata {
    name = each.key
    labels = {
      "app.kubernetes.io/part-of" = "om-cryfio"
      # Pod Security Admission: pods that break the "baseline" profile (privileged, host access, ...) are refused;
      # the stricter "restricted" profile only produces warnings and audit entries. The monitoring namespace is left
      # out on purpose: node-exporter needs host access.
      "pod-security.kubernetes.io/enforce" = "baseline"
      "pod-security.kubernetes.io/audit"   = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
    }
  }
}
