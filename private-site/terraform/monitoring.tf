# Metrics, dashboards and alerts: Prometheus, Grafana, Alertmanager and the exporters, from the official
# kube-prometheus-stack chart (pinned). Logs (AR-19): Loki, at the end of this file, from its official chart (pinned).
# The collector (Alloy) and the Grafana data source are not installed yet.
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

# Loki (AR-19), one copy in "monolithic" mode with its data on a local volume: no object store, no gateway, no
# canary, no caches, no rules sidecar (each would cost memory for a cluster this size). Logs are kept 14 days
# (like Prometheus) on 5 Gi. It is not backed up: logs are diagnostic and the audit log lives in PostgreSQL.
# Switched on by private_site.monitoring.loki_enabled; the image is pinned by digest.
locals {
  loki_enabled = local.cfg.private_site.monitoring.enabled && local.cfg.private_site.monitoring.loki_enabled
  loki_image   = regex("^([^:]+):([^@]+)@(.+)$", local.cfg.versions.loki_image)
}

resource "helm_release" "loki" {
  count     = local.loki_enabled ? 1 : 0
  name      = "loki"
  namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  chart     = "${var.charts_dir}/loki-${local.cfg.versions.loki_chart}.tgz"
  wait      = true
  timeout   = 600
  values = [yamlencode({
    deploymentMode = "Monolithic"
    loki = {
      auth_enabled = false
      commonConfig = { replication_factor = 1 }
      schemaConfig = {
        configs = [{
          from         = "2024-04-01"
          store        = "tsdb"
          object_store = "filesystem"
          schema       = "v13"
          index        = { prefix = "loki_index_", period = "24h" }
        }]
      }
      storage       = { type = "filesystem" }
      limits_config = { retention_period = "336h", allow_structured_metadata = true }
      compactor     = { retention_enabled = true, delete_request_store = "filesystem" }
      # Loki sends usage statistics to Grafana Labs unless told not to.
      analytics = { reporting_enabled = false }
      image = {
        repository = local.loki_image[0]
        tag        = local.loki_image[1]
        digest     = local.loki_image[2]
      }
    }
    singleBinary = {
      replicas    = 1
      persistence = { enabled = true, size = "5Gi", storageClass = "local-path" }
      resources = {
        requests = { memory = "256Mi", cpu = "50m" }
        limits   = { memory = "768Mi", cpu = "1" }
      }
    }
    sidecar      = { rules = { enabled = false } }
    gateway      = { enabled = false }
    lokiCanary   = { enabled = false }
    test         = { enabled = false }
    chunksCache  = { enabled = false }
    resultsCache = { enabled = false }
    # The other deployment modes stay at zero copies.
    backend        = { replicas = 0 }
    read           = { replicas = 0 }
    write          = { replicas = 0 }
    ingester       = { replicas = 0 }
    querier        = { replicas = 0 }
    queryFrontend  = { replicas = 0 }
    queryScheduler = { replicas = 0 }
    distributor    = { replicas = 0 }
    compactor      = { replicas = 0 }
    indexGateway   = { replicas = 0 }
    bloomPlanner   = { replicas = 0 }
    bloomBuilder   = { replicas = 0 }
    bloomGateway   = { replicas = 0 }
  })]
}

# Alloy (AR-19), the log collector (Promtail is end of life): one copy that reads the pod logs through the Kubernetes
# API (no host folders, no privileged mounts) and pushes them to Loki. Its cluster role is cut down to reading pods and
# their logs: the chart's default also reads Secrets and ConfigMaps cluster-wide, which a log shipper does not need.
# Usage reporting to Grafana Labs is off. With more than one node this would need Alloy clustering or a DaemonSet.
locals {
  alloy_image = regex("^([^:]+):([^@]+)@(.+)$", local.cfg.versions.alloy_image)
  loki_url    = "http://loki.monitoring.svc.cluster.local:3100"
}

resource "helm_release" "alloy" {
  count     = local.loki_enabled ? 1 : 0
  name      = "alloy"
  namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  chart     = "${var.charts_dir}/alloy-${local.cfg.versions.alloy_chart}.tgz"
  wait      = true
  timeout   = 600
  values = [yamlencode({
    image      = { repository = local.alloy_image[0], tag = local.alloy_image[1], digest = local.alloy_image[2] }
    controller = { type = "deployment", replicas = 1 }
    rbac = {
      rules = [
        { apiGroups = [""], resources = ["pods"], verbs = ["get", "list", "watch"] },
        { apiGroups = [""], resources = ["pods/log"], verbs = ["get"] },
      ]
    }
    alloy = {
      enableReporting = false
      resources = {
        requests = { memory = "64Mi", cpu = "20m" }
        limits   = { memory = "256Mi", cpu = "500m" }
      }
      configMap = {
        content = <<-EOT
          logging {
            level = "info"
          }

          discovery.kubernetes "pods" {
            role = "pod"
          }

          discovery.relabel "pod_logs" {
            targets = discovery.kubernetes.pods.targets

            rule {
              source_labels = ["__meta_kubernetes_namespace"]
              target_label  = "namespace"
            }
            rule {
              source_labels = ["__meta_kubernetes_pod_name"]
              target_label  = "pod"
            }
            rule {
              source_labels = ["__meta_kubernetes_pod_container_name"]
              target_label  = "container"
            }
            rule {
              source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name"]
              target_label  = "app"
            }
          }

          loki.source.kubernetes "pods" {
            targets    = discovery.relabel.pod_logs.output
            forward_to = [loki.write.loki.receiver]
          }

          loki.write "loki" {
            endpoint {
              url = "${local.loki_url}/loki/api/v1/push"
            }
          }
        EOT
      }
    }
  })]
  depends_on = [helm_release.loki]
}

# Grafana picks this up through the datasource label that the kube-prometheus-stack sidecar watches.
resource "kubernetes_config_map_v1" "loki_datasource" {
  count = local.loki_enabled ? 1 : 0
  metadata {
    name      = "loki-grafana-datasource"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
    labels    = { grafana_datasource = "1" }
  }
  data = {
    "loki-datasource.yaml" = yamlencode({
      apiVersion = 1
      datasources = [{
        name     = "Loki"
        type     = "loki"
        uid      = "loki"
        url      = local.loki_url
        access   = "proxy"
        jsonData = { maxLines = 1000 }
      }]
    })
  }
}

# Only Alloy (writes), Grafana (reads) and Loki's own process may reach Loki. Pods are selected by label inside the
# monitoring namespace; Loki is not selected by any other policy there, so nothing else changes.
resource "kubernetes_network_policy_v1" "loki" {
  count = local.loki_enabled ? 1 : 0
  metadata {
    name      = "loki-clients"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = { "app.kubernetes.io/name" = "loki" }
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        pod_selector {
          match_labels = { "app.kubernetes.io/name" = "alloy" }
        }
      }
      from {
        pod_selector {
          match_labels = { "app.kubernetes.io/name" = "grafana" }
        }
      }
      ports {
        port     = "3100"
        protocol = "TCP"
      }
    }
    ingress {
      from {
        pod_selector {
          match_labels = { "app.kubernetes.io/name" = "loki" }
        }
      }
    }
  }
}
