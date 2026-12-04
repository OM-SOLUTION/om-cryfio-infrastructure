# Metrics, dashboards and alerts: Prometheus, Grafana, Alertmanager and the exporters, from the official
# kube-prometheus-stack chart (pinned). Loki (logs) is not installed: it is off by default (AR-19, decision pending).
# k3s embeds its control-plane components, so the scrapers for etcd, controller manager, scheduler and kube-proxy
# (which would only report errors here) are turned off. Prometheus keeps 15 days on a 5 Gi local volume.
resource "kubernetes_namespace_v1" "monitoring" {
  metadata {
    name = "monitoring"
    labels = {
      "app.kubernetes.io/part-of" = "om-cryfio"
    }
  }
}

resource "helm_release" "kube_prometheus_stack" {
  name      = "kps"
  namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  chart     = "${var.charts_dir}/kube-prometheus-stack-${local.cfg.versions.kube_prometheus_stack_chart}.tgz"
  wait      = true
  timeout   = 900
  values = [yamlencode({
    defaultRules = {
      rules = { etcd = false, kubeControllerManager = false, kubeSchedulerAlerting = false, kubeProxy = false }
    }
    kubeEtcd              = { enabled = false }
    kubeControllerManager = { enabled = false }
    kubeScheduler         = { enabled = false }
    kubeProxy             = { enabled = false }
    prometheus = {
      prometheusSpec = {
        retention                               = "15d"
        ruleSelectorNilUsesHelmValues           = false
        serviceMonitorSelectorNilUsesHelmValues = false
        podMonitorSelectorNilUsesHelmValues     = false
        resources = {
          requests = { memory = "400Mi", cpu = "100m" }
          limits   = { memory = "1Gi", cpu = "1" }
        }
        storageSpec = {
          volumeClaimTemplate = {
            spec = {
              storageClassName = "local-path"
              accessModes      = ["ReadWriteOnce"]
              resources        = { requests = { storage = "5Gi" } }
            }
          }
        }
      }
    }
    alertmanager = {
      alertmanagerSpec = {
        resources = {
          requests = { memory = "32Mi", cpu = "10m" }
          limits   = { memory = "128Mi", cpu = "100m" }
        }
      }
    }
    grafana = {
      admin = { existingSecret = "grafana-admin", userKey = "admin-user", passwordKey = "admin-password" }
      resources = {
        requests = { memory = "192Mi", cpu = "50m" }
        limits   = { memory = "512Mi", cpu = "500m" }
      }
    }
  })]
  depends_on = [kubernetes_secret_v1.grafana_admin]
}
