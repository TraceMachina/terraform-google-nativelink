# ─────────────────────────────────────────────────────────────────────────────
# Cluster addons
#
# Prerequisites the NativeLink chart's optional features depend on:
#
#   cas.serviceMonitor / workers.podMonitor / redis.metrics.serviceMonitor
#       need monitoring.coreos.com CRDs. Without them Helm fails the release
#       with "no matches for kind ServiceMonitor".
#   ingress / webOnPrem.ui.ingress
#       need an IngressClass with a controller behind it.
#
# GKE already provides the rest: metrics-server (metrics.k8s.io, for cas.hpa
# and workers.specs[*].hpa), the cluster autoscaler (node pool autoscaling, for
# worker_pool.autoscaling) and the Persistent Disk CSI driver. Installing a
# second metrics-server or autoscaler would fight the managed one.
# ─────────────────────────────────────────────────────────────────────────────

locals {
  addons = var.cluster_addons

  # A public ingress takes clients from api_allowed_cidrs only; an internal one
  # is reachable from the VPC.
  #
  # ACME HTTP-01 needs port 80 open to everyone (Let's Encrypt validates from
  # addresses it doesn't publish), and on GKE that can't be done at L4 for one
  # port only: loadBalancerSourceRanges covers every port of the Service, and
  # kube-proxy enforces it on the load balancer IP too, so an extra firewall
  # rule for port 80 would never be reached. With ACME on, the Service takes
  # every source and ingress-nginx enforces api_allowed_cidrs itself
  # (whitelist-source-range, against the real client IP that
  # externalTrafficPolicy: Local preserves). Only cert-manager's challenge
  # Ingress is exempt (charts/acme-issuer).
  ingress_public           = var.ingress_load_balancer == "public" && length(var.api_allowed_cidrs) > 0
  ingress_restrict_sources = local.ingress_public && !local.acme_requested
  ingress_l7_allowlist     = local.ingress_public && local.acme_requested && !contains(var.api_allowed_cidrs, "0.0.0.0/0")

  # GKE's passthrough Network Load Balancer is L4, so gRPC and HTTP/2 survive
  # end to end. externalTrafficPolicy: Local preserves client source IPs for
  # access logs and the allowlist.
  ingress_nginx_values = yamlencode({
    controller = {
      service = merge(
        {
          externalTrafficPolicy = "Local"
          annotations           = local.lb_annotations[var.ingress_load_balancer]
        },
        local.ingress_restrict_sources ? {
          loadBalancerSourceRanges = var.api_allowed_cidrs
        } : {},
      )

      # A cache artifact is not a web form. The default 1m body cap rejects any
      # blob above it, and the default 60s read timeout kills long-running
      # Execute streams mid-build.
      config = merge({
        "proxy-body-size"           = "0"
        "proxy-read-timeout"        = "3600"
        "proxy-send-timeout"        = "3600"
        "grpc-read-timeout"         = "3600"
        "grpc-send-timeout"         = "3600"
        "use-http2"                 = "true"
        "allow-snippet-annotations" = "true"
        # Bazel sends its request metadata in a header with dots in its name,
        # which nginx drops by default; NativeLink then cannot tell which build
        # or target an action belongs to. It also passes names with underscores,
        # for every Ingress here: give other applications a controller of their own.
        "ignore-invalid-headers" = "false"
        }, local.ingress_l7_allowlist ? {
        "whitelist-source-range" = join(",", var.api_allowed_cidrs)
      } : {})

      admissionWebhooks = { enabled = true }
      nodeSelector      = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { cpu = "1", memory = "1Gi" }
      }
    }
  })

  # Scrapes the chart's ServiceMonitors and PodMonitors. Deliberately modest:
  # enough to power the bundled Grafana dashboard and alerts without crowding
  # the system pool.
  kube_prometheus_values = yamlencode({
    # The chart's monitors carry no `release` label, so the operator must be
    # told to select every monitor in the cluster rather than only its own.
    prometheus = {
      prometheusSpec = {
        serviceMonitorSelectorNilUsesHelmValues = false
        podMonitorSelectorNilUsesHelmValues     = false
        ruleSelectorNilUsesHelmValues           = false
        retention                               = "7d"
        nodeSelector                            = { "nativelink.com/pool" = "system" }
        resources = {
          requests = { cpu = "200m", memory = "1Gi" }
          limits   = { cpu = "1", memory = "2Gi" }
        }
        storageSpec = {
          volumeClaimTemplate = {
            spec = {
              storageClassName = var.storage_class_name
              accessModes      = ["ReadWriteOnce"]
              resources        = { requests = { storage = "${var.prometheus_pvc_size_gbs}Gi" } }
            }
          }
        }
      }
    }

    grafana = {
      enabled       = var.cluster_addons.grafana
      adminPassword = try(random_password.grafana[0].result, "")
      nodeSelector  = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "50m", memory = "128Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    }

    nodeExporter = { enabled = false }
    alertmanager = { enabled = false }
    prometheusOperator = {
      nodeSelector = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "50m", memory = "128Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    }
  })
}

resource "random_password" "grafana" {
  count   = local.addons.monitoring && local.addons.grafana ? 1 : 0
  length  = 20
  special = false
}

# ── kube-prometheus-stack ────────────────────────────────────────────────────

resource "kubernetes_namespace" "monitoring" {
  count = local.addons.monitoring ? 1 : 0

  metadata {
    name = "monitoring"
  }

  depends_on = [terraform_data.cluster_ready]
}

resource "helm_release" "kube_prometheus_stack" {
  count = local.addons.monitoring ? 1 : 0

  name       = "kube-prometheus-stack"
  namespace  = kubernetes_namespace.monitoring[0].metadata[0].name
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.addon_versions.kube_prometheus_stack

  values = [local.kube_prometheus_values]

  # The CRDs are large enough that the default 300s apply routinely times out
  # on a cold cluster.
  timeout = 1200
  wait    = true

  depends_on = [
    terraform_data.cluster_ready,
  ]
}

# ── ingress-nginx ────────────────────────────────────────────────────────────

# Terraform's own namespace rather than Helm's create_namespace: deleting it
# waits for the controller Service's load balancer cleanup, so destroy never
# reaches the network with a forwarding rule or firewall rule still in it.
resource "kubernetes_namespace" "ingress_nginx" {
  count = local.addons.ingress_nginx ? 1 : 0

  metadata {
    name = "ingress-nginx"
  }

  timeouts {
    delete = "15m"
  }

  depends_on = [terraform_data.cluster_ready]
}

resource "helm_release" "ingress_nginx" {
  count = local.addons.ingress_nginx ? 1 : 0

  name       = "ingress-nginx"
  namespace  = kubernetes_namespace.ingress_nginx[0].metadata[0].name
  repository = "https://kubernetes.github.io/ingress-nginx"
  chart      = "ingress-nginx"
  version    = var.addon_versions.ingress_nginx

  values = [local.ingress_nginx_values]

  timeout = 900
  wait    = true

  depends_on = [
    terraform_data.cluster_ready,
  ]
}

# ─────────────────────────────────────────────────────────────────────────────
# Certificates for the ingress hosts
#
# Only when ingress_acme_email is set. Without it the module either takes a
# certificate the caller supplies (ingress_tls_cert_pem) or serves plaintext,
# and neither installs cert-manager.
# ─────────────────────────────────────────────────────────────────────────────

resource "helm_release" "cert_manager" {
  count = local.acme_requested ? 1 : 0

  name             = "cert-manager"
  namespace        = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.addon_versions.cert_manager
  create_namespace = true

  set {
    name  = "crds.enabled"
    value = "true"
  }

  set {
    name  = "nodeSelector.nativelink\\.com/pool"
    value = "system"
  }

  timeout = 600
  wait    = true

  depends_on = [
    terraform_data.cluster_ready,
    helm_release.ingress_nginx,
  ]
}

resource "helm_release" "acme_issuer" {
  count = local.acme_requested ? 1 : 0

  name      = local.acme_issuer_name
  namespace = "cert-manager"
  chart     = "${path.module}/charts/acme-issuer"

  set {
    name  = "email"
    value = var.ingress_acme_email
  }

  set {
    name  = "server"
    value = var.ingress_acme_staging ? "https://acme-staging-v02.api.letsencrypt.org/directory" : "https://acme-v02.api.letsencrypt.org/directory"
  }

  # The HTTP-01 challenge Ingress has to answer Let's Encrypt from anywhere,
  # past ingress-nginx's api_allowed_cidrs allowlist.
  values = [yamlencode({
    solverIngressAnnotations = { "nginx.ingress.kubernetes.io/allowlist-source-range" = "0.0.0.0/0" }
  })]

  timeout = 300
  wait    = true

  depends_on = [helm_release.cert_manager]
}
