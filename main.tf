locals {
  # ── Node sizing → pod sizing ──────────────────────────────────────────────
  #
  # Leave roughly a quarter of a worker node to the kubelet and GKE's system
  # daemonsets, then hand the rest to a single worker pod. Sizing the request so
  # only one fits per node pins workers one-to-a-node in static mode and gives
  # the provisioner clean per-node bin-packing.
  worker_cpu_request = max(1, floor(local.worker_vcpus * 0.75))
  worker_cpu_limit   = max(1, local.worker_vcpus - 1)

  worker_memory_request = max(2, floor(local.worker_memory_gbs * 0.6))
  worker_memory_limit   = max(3, floor(local.worker_memory_gbs * 0.75))

  # A build tree lives in an emptyDir on the node's kubelet disk (the striped
  # local SSDs when worker_pool.local_ssd_count > 0, else the boot disk), and
  # the worker's own cache is capped at workers.casFsMaxBytes (20G).
  worker_ephemeral       = max(30, floor(local.worker_disk_gbs * 0.3))
  worker_ephemeral_limit = max(40, floor(local.worker_disk_gbs * 0.4))

  # Advertised capacity: 1000 == one core, memory in KiB (exact binary units so
  # it never exceeds resources.limits.memory under chart checks.yaml).
  worker_cpu_count = local.worker_cpu_request * 1000
  worker_memory_kb = local.worker_memory_request * 1048576
  worker_replicas  = local.worker_node_count * var.worker_replicas_per_node
  worker_inflight  = max(1, min(local.worker_cpu_request, local.worker_memory_limit))

  # ── CAS volume budget ─────────────────────────────────────────────────────
  #
  # One PVC backs the AC slow store and both CAS filesystem tiers in tier "mvp",
  # so eviction budgets are sized to stay comfortably below the volume rather
  # than the chart's defaults.
  cas_fs_lower       = floor(var.cas_pvc_size_gbs * 0.65)
  cas_fs_lower_evict = max(1, floor(var.cas_pvc_size_gbs * 0.13))

  cas_fs_upper = local.cas_pvc_enabled ? (
    local.is_full ? floor(var.cas_pvc_size_gbs * 0.7) : floor(var.cas_pvc_size_gbs * 0.1)
  ) : var.cas_local_cache_gbs
  cas_fs_upper_evict = max(1, floor(local.cas_fs_upper * 0.2))

  cas_ephemeral_request = local.cas_fs_upper + 5
  cas_ephemeral_limit   = local.cas_fs_upper + 10

  # ── Load balancers ────────────────────────────────────────────────────────
  #
  # GKE's passthrough Network Load Balancers are L4, so HTTP/2 and gRPC survive
  # end to end; an L7 (Ingress/Gateway) load balancer would terminate them.
  # Public is the backend-service based external one; internal gets global
  # access so clients anywhere in the VPC reach it, not only this region's.
  lb_annotations = {
    public = { "cloud.google.com/l4-rbs" = "enabled" }
    internal = {
      "networking.gke.io/load-balancer-type"                         = "Internal"
      "networking.gke.io/internal-load-balancer-allow-global-access" = "true"
    }
    none = {}
  }

  # A public load balancer takes clients from api_allowed_cidrs only. GKE
  # turns loadBalancerSourceRanges into a firewall rule.
  lb_source_ranges = { for lb in ["internal", "public", "none"] : lb => lb == "public" ? var.api_allowed_cidrs : [] }

  ui_lb_annotations = join("\n", [for k, v in local.lb_annotations[var.ui_load_balancer] : format("        %s: %q", k, v)])

  # The chart's CAS Service also carries the worker API, metrics and admin
  # ports, so it stays ClusterIP and this module's own Service exposes only
  # gRPC and BEP.
  cas_lb_service_name = "${local.cas_service_name}-lb"

  # Mirrors the chart's nativelink.fullname helper, which drops the chart name
  # when the release name already contains it.
  chart_fullname   = length(regexall("nativelink", var.helm_release_name)) > 0 ? var.helm_release_name : "${var.helm_release_name}-nativelink"
  cas_service_name = "${local.chart_fullname}-cas"

  common_values = {
    cas_service_name       = local.cas_service_name
    storage_class_name     = var.storage_class_name
    worker_image           = var.worker_image
    worker_replicas        = local.worker_replicas
    worker_cpu_request     = local.worker_cpu_request
    worker_cpu_limit       = local.worker_cpu_limit
    worker_memory_request  = local.worker_memory_request
    worker_memory_limit    = local.worker_memory_limit
    worker_ephemeral       = local.worker_ephemeral
    worker_ephemeral_limit = local.worker_ephemeral_limit
    worker_cpu_count       = local.worker_cpu_count
    worker_memory_kb       = local.worker_memory_kb
    worker_max_inflight    = local.worker_inflight

    cas_pvc_size       = var.cas_pvc_size_gbs
    cas_fs_upper       = local.cas_fs_upper
    cas_fs_upper_evict = local.cas_fs_upper_evict

    max_action_timeout           = var.max_action_timeout
    max_action_executing_timeout = var.max_action_timeout + 300

    cas_service_type        = "ClusterIP"
    cas_service_annotations = ""
  }

  # ── Feature interactions ──────────────────────────────────────────────────
  #
  # A CAS filesystem tier lives on a ReadWriteOnce managed disk, which only one
  # pod can mount. Horizontal scaling turns the PVC off and relies on Redis
  # (small blobs) + GCS (large blobs) so replicas stay stateless.
  cas_pvc_enabled = !var.features.cas_hpa

  worker_hpa_enabled = var.worker_mode == "static" && var.features.worker_hpa

  persistent_workers_enabled = var.features.persistent_workers

  oauth2_enabled = alltrue([
    var.oauth2.issuer_url != "",
    var.oauth2.client_id != "",
    var.oauth2.client_secret != "",
  ])

  # ── Ingress hostnames ─────────────────────────────────────────────────────
  #
  # The ingress load balancer's IP is known only after apply, and the hosts
  # must be known at plan, so ingress needs ingress_domain, with *.<domain>
  # pointing at that IP (dns_managed_zone makes the record).
  ingress_lb_ip = try(
    data.kubernetes_service.ingress_nginx[0].status[0].load_balancer[0].ingress[0].ip,
    "",
  )

  ingress_base = var.ingress_domain

  ingress_enabled = var.features.ingress && local.ingress_base != ""

  # Pure variable check (known at plan time) used by ingress-nginx source
  # ranges and cert-manager.
  acme_requested   = local.ingress_enabled && var.ingress_acme_email != ""
  acme_enabled     = local.ingress_enabled && var.ingress_acme_email != ""
  acme_issuer_name = "letsencrypt"

  ingress_tls_secret_name = local.acme_enabled ? (
    var.ingress_tls_secret_name != "" ? var.ingress_tls_secret_name : "nativelink-ingress-tls"
  ) : var.ingress_tls_secret_name

  # The UI is a second Ingress object, and cert-manager derives one Certificate
  # per Ingress; separate Secret names keep the two from overwriting each other.
  ui_tls_secret_name = local.acme_enabled ? "${local.ingress_tls_secret_name}-ui" : local.ingress_tls_secret_name

  # Must not collide with webOnPrem.bepEtl.postgresSchema ("nativelink") or
  # webOnPrem.bepEtl.v2.schema ("bep_v2").
  postgres_user = "nlapp"

  full_values = templatefile("${path.module}/values/tier-full.yaml.tftpl", merge(local.common_values, {
    nativelink_image_tag = var.nativelink_image_tag

    feature_monitoring         = var.features.monitoring
    feature_dedup              = var.features.dedup
    feature_hints              = var.features.hints
    feature_hints_sync         = var.features.hints && var.features.hints_sync
    feature_bbbrowser          = var.features.bbbrowser
    feature_cas_hpa            = var.features.cas_hpa
    feature_worker_hpa         = local.worker_hpa_enabled
    feature_persistent_workers = local.persistent_workers_enabled
    feature_ingress            = local.ingress_enabled
    feature_oauth2             = local.oauth2_enabled

    cas_replicas     = local.cas_pvc_enabled ? 1 : var.cas_replicas
    cas_max_replicas = var.cas_max_replicas
    cas_pvc_enabled  = local.cas_pvc_enabled

    cas_ephemeral_request = local.cas_ephemeral_request
    cas_ephemeral_limit   = local.cas_ephemeral_limit

    worker_mode         = var.worker_mode
    worker_init_tag     = var.worker_init_tag
    worker_max_replicas = var.worker_max_replicas

    provisioner_mode        = var.provisioner_mode
    provisioner_min_workers = var.provisioner_workers.min
    # Worker pods are sized one to a node, so more than the node pool can
    # hold leaves the extra pods Pending and actions routed to them waiting.
    provisioner_max_workers = min(var.provisioner_workers.max, local.worker_max_nodes * var.worker_replicas_per_node)

    cas_host            = local.ingress_enabled ? "cas.${local.ingress_base}" : ""
    bes_host            = local.ingress_enabled ? "bes.${local.ingress_base}" : ""
    ui_host             = local.ingress_enabled ? "ui.${local.ingress_base}" : ""
    ingress_tls_secret  = local.ingress_enabled ? try(kubernetes_secret.ingress_tls[0].metadata[0].name, local.ingress_tls_secret_name) : ""
    ingress_acme_issuer = local.acme_enabled ? local.acme_issuer_name : ""
    ui_tls_secret       = local.ingress_enabled ? local.ui_tls_secret_name : ""

    oauth2_provider          = var.oauth2.provider
    oauth2_client_id         = var.oauth2.client_id
    oauth2_client_secret     = var.oauth2.client_secret
    oauth2_issuer_url        = var.oauth2.issuer_url
    oauth2_user_claim        = var.oauth2.user_claim
    oauth2_redirect_url_base = var.oauth2.redirect_url_base != "" ? var.oauth2.redirect_url_base : (local.ingress_enabled ? "${local.ingress_tls_secret_name != "" ? "https" : "http"}://ui.${local.ingress_base}" : "")
    oauth2_cookie_secret     = var.oauth2.cookie_secret != "" ? var.oauth2.cookie_secret : try(random_password.oauth2_cookie[0].result, "")

    cas_ksa_name             = local.cas_ksa_name
    cas_gsa_email            = try(google_service_account.cas[0].email, "")
    gcs_bucket               = try(google_storage_bucket.cas[0].name, "")
    store_shards             = var.object_store_shards
    ca_certs_secret_name     = try(kubernetes_secret.ca_certs[0].metadata[0].name, "")
    pull_secret_name         = try(kubernetes_secret.license_pull[0].metadata[0].name, "")
    api_secret_name          = try(kubernetes_secret.api[0].metadata[0].name, "")
    postgres_existing_secret = try(kubernetes_secret.postgres[0].metadata[0].name, "")
    postgres_user            = local.postgres_user

    redis_replicas       = var.redis_replicas
    redis_memory_request = var.redis_memory_gbs
    redis_memory_limit   = var.redis_memory_gbs + 2
    redis_maxmemory      = var.redis_memory_gbs - 1

    ui_service_type        = var.ui_load_balancer == "none" ? "ClusterIP" : "LoadBalancer"
    ui_service_annotations = local.ui_lb_annotations
    # JSON is YAML, and a flow list keeps the template to one line.
    ui_source_ranges = length(local.lb_source_ranges[var.ui_load_balancer]) > 0 ? jsonencode(local.lb_source_ranges[var.ui_load_balancer]) : ""
  }))

  mvp_values = templatefile("${path.module}/values/tier-mvp.yaml.tftpl", merge(local.common_values, {
    cas_ksa_name       = local.cas_ksa_name
    cas_fs_lower       = local.cas_fs_lower
    cas_fs_lower_evict = local.cas_fs_lower_evict
  }))

  rendered_values = local.is_full ? local.full_values : local.mvp_values

  # Split an OCI chart ref into the repository and chart name the helm provider
  # expects.
  chart_is_oci     = startswith(var.chart_source, "oci://")
  chart_path_parts = split("/", var.chart_source)
  chart_name       = element(local.chart_path_parts, length(local.chart_path_parts) - 1)
  chart_repository = join("/", slice(local.chart_path_parts, 0, length(local.chart_path_parts) - 1))
}

resource "kubernetes_namespace" "this" {
  metadata {
    name = var.kubernetes_namespace
  }

  # Deleting it waits out the provisioned workers' 300s termination grace,
  # which is the provider's whole default timeout.
  timeouts {
    delete = "15m"
  }

  # On destroy, everything in the cluster goes before the nodes and network.
  depends_on = [terraform_data.cluster_ready]
}

# ─────────────────────────────────────────────────────────────────────────────
# Secrets (tier "full" only)
# ─────────────────────────────────────────────────────────────────────────────

# Single Postgres Secret referenced by postgresql.auth.existingSecret. Using an
# existing Secret prevents Bitnami's upgrade password-drift pitfall where inline
# auth.password values diverge from the initialized database roles.
resource "random_password" "postgres" {
  count   = local.is_full ? 1 : 0
  length  = 24
  special = false
}

resource "random_password" "postgres_admin" {
  count   = local.is_full ? 1 : 0
  length  = 24
  special = false
}

resource "kubernetes_secret" "postgres" {
  count = local.is_full ? 1 : 0

  metadata {
    name      = "${var.name_prefix}-postgres"
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  data = {
    "password"          = random_password.postgres[0].result
    "postgres-password" = random_password.postgres_admin[0].result
  }
}

# The chart's bundled ca-certs Secret holds Amazon and Starfield roots only.
# GCS presents Google Trust Services roots, so without a full bundle every CAS
# write fails the TLS handshake with UnknownIssuer.
resource "kubernetes_secret" "ca_certs" {
  count = local.is_full ? 1 : 0

  metadata {
    name      = "${var.name_prefix}-ca-certs"
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  data = {
    "ca-certificates.crt" = var.ca_bundle_file != "" ? file(var.ca_bundle_file) : ""
  }

  lifecycle {
    precondition {
      condition     = var.ca_bundle_file != ""
      error_message = "tier = \"full\" needs ca_bundle_file. The chart's bundled ca-certs Secret carries Amazon roots only; GCS presents Google Trust Services roots, so CAS writes fail the TLS handshake without a full bundle. Fetch one with: curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt"
    }
  }
}

# The ingress certificate, when the caller hands one over rather than pointing
# at a Secret something else maintains or using ACME.
resource "kubernetes_secret" "ingress_tls" {
  count = local.ingress_enabled && !local.acme_enabled && var.ingress_tls_secret_name != "" && var.ingress_tls_cert_pem != "" ? 1 : 0

  type = "kubernetes.io/tls"

  metadata {
    name      = var.ingress_tls_secret_name
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  data = {
    "tls.crt" = var.ingress_tls_cert_pem
    "tls.key" = var.ingress_tls_key_pem
  }

  lifecycle {
    precondition {
      condition     = var.ingress_tls_cert_pem == "" || var.ingress_tls_key_pem != ""
      error_message = "ingress_tls_cert_pem needs ingress_tls_key_pem: a kubernetes.io/tls Secret carries both, and the ingress controller serves no certificate without the key."
    }
  }
}

# The license token doubles as the image pull credential for the gated UI, API,
# ETL and worker-provisioner images.
resource "kubernetes_secret" "license_pull" {
  count = local.is_full ? 1 : 0

  metadata {
    name      = "nativelink-license-pull"
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        "helm.nativelink.dev" = {
          username = "license"
          password = var.nativelink_license_token
          auth     = base64encode("license:${var.nativelink_license_token}")
        }
      }
    })
  }

  lifecycle {
    precondition {
      condition     = var.nativelink_license_token != ""
      error_message = "tier = \"full\" needs nativelink_license_token: the UI, self-service API, BEP ETL and worker-provisioner images are license-gated behind helm.nativelink.dev."
    }
  }
}

# APP_ENC_KEY encrypts API keys the self-service API stores. 32 hex characters.
resource "random_id" "app_enc_key" {
  count       = local.is_full ? 1 : 0
  byte_length = 16
}

resource "kubernetes_secret" "api" {
  count = local.is_full ? 1 : 0

  metadata {
    name      = "${var.name_prefix}-api-secrets"
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  data = {
    APP_ENC_KEY = random_id.app_enc_key[0].hex
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Release
# ─────────────────────────────────────────────────────────────────────────────

resource "helm_release" "nativelink" {
  name      = var.helm_release_name
  namespace = kubernetes_namespace.this.metadata[0].name

  repository = local.chart_is_oci ? local.chart_repository : null
  chart      = local.chart_is_oci ? local.chart_name : var.chart_source
  version    = local.chart_is_oci ? var.chart_version : null

  repository_username = local.chart_is_oci ? "license" : null
  repository_password = local.chart_is_oci ? var.nativelink_license_token : null

  # extra_values goes last so it wins the merge.
  values = compact([local.rendered_values, var.extra_values])

  lifecycle {
    precondition {
      condition     = !local.oauth2_enabled || var.oauth2.redirect_url_base != "" || local.ingress_enabled
      error_message = "oauth2 needs the UI's external URL: set oauth2.redirect_url_base, or turn on ingress with ingress_domain so it is derived from the ui. host."
    }

    precondition {
      condition     = !local.chart_is_oci || var.nativelink_license_token != ""
      error_message = "chart_source points at the license-gated registry (${var.chart_source}), so nativelink_license_token is required — even for tier \"mvp\", whose images are public but whose CHART is not. Either supply the token, or set chart_source to a local chart directory or .tgz."
    }

    precondition {
      condition = length(var.api_allowed_cidrs) > 0 || !(
        var.cas_load_balancer == "public"
        || (local.is_full && var.ui_load_balancer == "public")
        || (var.cluster_addons.ingress_nginx && var.ingress_load_balancer == "public")
      )
      error_message = "Set api_allowed_cidrs to the ranges that may reach the public load balancers (CAS, UI, ingress), e.g. your office or VPN egress. [\"0.0.0.0/0\"] opens them to the internet; make the load balancers internal to need none."
    }

    precondition {
      condition     = var.ingress_acme_email == "" || (var.features.ingress && var.ingress_domain != "" && var.ingress_load_balancer == "public")
      error_message = "ingress_acme_email needs features.ingress, an ingress_domain, and ingress_load_balancer = \"public\": Let's Encrypt has to reach the ingress on port 80."
    }
  }

  timeout = 1800
  wait    = true

  depends_on = [
    terraform_data.cluster_ready,
    google_storage_bucket_iam_member.cas,
    google_service_account_iam_member.cas_workload_identity,
    time_sleep.cas_iam,
    kubernetes_secret.postgres,
    kubernetes_secret.license_pull,
    kubernetes_secret.api,
    kubernetes_secret.ca_certs,
    helm_release.kube_prometheus_stack,
    helm_release.ingress_nginx,
  ]
}

data "kubernetes_service" "ingress_nginx" {
  count = var.features.ingress && var.cluster_addons.ingress_nginx ? 1 : 0

  metadata {
    name      = "ingress-nginx-controller"
    namespace = "ingress-nginx"
  }

  depends_on = [helm_release.ingress_nginx]
}

# oauth2-proxy builds an AES-256 cipher from this, so it must be exactly 32
# characters. random_password with special=false gives 32 alphanumerics.
resource "random_password" "oauth2_cookie" {
  count   = local.oauth2_enabled && var.oauth2.cookie_secret == "" ? 1 : 0
  length  = 32
  special = false
}

# *.<ingress_domain> → the ingress load balancer, when the zone is in Cloud
# DNS here.
resource "google_dns_record_set" "ingress_wildcard" {
  count = var.features.ingress && var.cluster_addons.ingress_nginx && var.ingress_domain != "" && var.dns_managed_zone != "" ? 1 : 0

  project      = local.project_id
  managed_zone = var.dns_managed_zone
  name         = "*.${trimsuffix(var.ingress_domain, ".")}."
  type         = "A"
  ttl          = 300
  rrdatas      = [local.ingress_lb_ip]
}

resource "kubernetes_service_v1" "cas_lb" {
  count = var.cas_load_balancer == "none" ? 0 : 1

  metadata {
    name        = local.cas_lb_service_name
    namespace   = kubernetes_namespace.this.metadata[0].name
    annotations = local.lb_annotations[var.cas_load_balancer]
  }

  spec {
    type                        = "LoadBalancer"
    load_balancer_source_ranges = length(local.lb_source_ranges[var.cas_load_balancer]) > 0 ? local.lb_source_ranges[var.cas_load_balancer] : null
    selector = {
      "app.kubernetes.io/component" = "cas"
      "app.kubernetes.io/name"      = "nativelink"
      "app.kubernetes.io/instance"  = var.helm_release_name
    }

    port {
      name        = "grpc"
      port        = 50051
      target_port = 50051
    }

    dynamic "port" {
      for_each = local.is_full ? [50081] : []
      content {
        name        = "bep"
        port        = port.value
        target_port = port.value
      }
    }
  }

  # GKE annotates Services for container-native load balancing on its own;
  # removing it on every apply would only have GKE put it back.
  lifecycle {
    ignore_changes = [metadata[0].annotations["cloud.google.com/neg"]]
  }

  depends_on = [helm_release.nativelink]
}
