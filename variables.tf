# ─────────────────────────────────────────────────────────────────────────────
# Project / region
# ─────────────────────────────────────────────────────────────────────────────

variable "project_id" {
  description = "Google Cloud project to deploy into. The Compute Engine, Kubernetes Engine and IAM APIs must already be enabled in it."
  type        = string
}

variable "region" {
  description = "Region for the VPC, NAT and the regional GKE control plane, e.g. us-central1."
  type        = string
  default     = "us-central1"
}

# ─────────────────────────────────────────────────────────────────────────────
# Tier selection
# ─────────────────────────────────────────────────────────────────────────────

variable "tier" {
  description = <<-EOT
    Which deployment to build.

      "mvp"  — CAS + RBE scheduler on a filesystem store, one worker pool of two
               nodes. No GCS, no UI, no Redis/Postgres/Mongo. Runs
               entirely on public images; a license token is still needed to
               pull the chart itself unless chart_source is a local path.

      "full" — Everything in "mvp" plus the on-prem Web UI, self-service API,
               BEP ETL, Redis/Postgres/MongoDB, and GCS as the durable CAS
               backend. Requires nativelink_license_token and ca_bundle_file.
  EOT
  type        = string
  default     = "mvp"

  validation {
    condition     = contains(["mvp", "full"], var.tier)
    error_message = "tier must be \"mvp\" or \"full\"."
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Naming
# ─────────────────────────────────────────────────────────────────────────────

variable "name_prefix" {
  description = "Prefix applied to every created Google Cloud resource name (network, cluster, service account, bucket). The node service account id, \"<name_prefix>-gke-nodes\", caps it at 20 characters."
  type        = string
  default     = "nativelink"
}

variable "kubernetes_namespace" {
  description = "Namespace the NativeLink release is installed into."
  type        = string
  default     = "nativelink"
}

variable "helm_release_name" {
  description = "Helm release name. Becomes the prefix of every in-cluster object (e.g. <release>-cas)."
  type        = string
  default     = "nativelink"
}

# ─────────────────────────────────────────────────────────────────────────────
# Networking
# ─────────────────────────────────────────────────────────────────────────────

variable "subnet_cidr" {
  description = "Primary range of the node subnet (node IPs and internal load balancers). None of subnet_cidr, pods_cidr and services_cidr may overlap each other or any peered VPC, VPN or on-prem network you intend to reach."
  type        = string
  default     = "10.20.0.0/20"
}

variable "pods_cidr" {
  description = "Secondary range for pod IPs. GKE gives each node a /24 from it (110 pods), so a /16 holds 256 nodes. Pods keep these addresses when talking to other VPC or peered addresses, so firewalls on machines NativeLink must reach should admit it."
  type        = string
  default     = "10.21.0.0/16"
}

variable "services_cidr" {
  description = "Secondary range for ClusterIP Service addresses."
  type        = string
  default     = "10.20.16.0/20"
}

variable "zones" {
  description = <<-EOT
    Zones in region to run nodes in, e.g. ["us-central1-a", "us-central1-b",
    "us-central1-c"]. Empty takes the region's first zone. The control plane is
    regional either way.

    Fixed node counts (system_pool.size, worker_pool.size) are PER ZONE, so
    three zones triple the nodes and the bill; the worker autoscaling bounds
    (min_count, max_count) are totals.
  EOT
  type        = list(string)
  default     = []
}

variable "api_endpoint_is_public" {
  description = <<-EOT
    Expose the GKE API endpoint publicly. Keep true for a laptop-driven
    `terraform apply` (and restrict api_allowed_cidrs); set false for a
    private cluster reachable only from inside the VPC / VPN. The private
    endpoint is always on, so nodes never leave the VPC to reach it.
  EOT
  type        = bool
  default     = true
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the public GKE API endpoint (master authorized networks) and any public load balancer (CAS, UI, ingress), e.g. your office or VPN egress range. Required while any of those is public; [\"0.0.0.0/0\"] opens them to the internet and has to be asked for. Internal load balancers take clients from the VPC."
  type        = list(string)
  default     = []
}

# ─────────────────────────────────────────────────────────────────────────────
# Cluster + node pools
# ─────────────────────────────────────────────────────────────────────────────

variable "kubernetes_version" {
  description = "Minimum GKE Kubernetes minor version for the control plane. GKE upgrades the control plane and nodes within release_channel on its own, so this is a floor, not a pin; it must be offered by the channel (`gcloud container get-server-config --region <region>`). At least 1.36: the cluster is created without a default node pool, which needs 1.36.4-gke.1469000 or later."
  type        = string
  default     = "1.36"

  validation {
    condition     = can(regex("^1\\.[0-9]+$", var.kubernetes_version)) && try(tonumber(split(".", var.kubernetes_version)[1]) >= 36, false)
    error_message = "kubernetes_version must be a minor version of at least 1.36, such as \"1.36\"."
  }
}

variable "release_channel" {
  description = "GKE release channel the cluster follows for automatic upgrades: RAPID, REGULAR, STABLE or EXTENDED."
  type        = string
  default     = "REGULAR"

  validation {
    condition     = contains(["RAPID", "REGULAR", "STABLE", "EXTENDED"], var.release_channel)
    error_message = "release_channel must be RAPID, REGULAR, STABLE or EXTENDED."
  }
}

variable "deletion_protection" {
  description = "Block deletion of the GKE cluster. The google provider defaults it to true, which makes `terraform destroy` fail until it is turned off and applied; this module defaults it to false so a test deployment tears down in one step. Set true for long-lived clusters."
  type        = bool
  default     = false
}

variable "system_pool" {
  description = <<-EOT
    Node pool running the CAS/scheduler and (tier "full") the UI, API, ETL,
    Redis, Postgres and MongoDB. size is nodes PER ZONE (see zones).

    The machine type MUST be x86_64 (e.g. n2-standard-4, c3-standard-8).
    NativeLink's published worker images are amd64-only and the chart pins
    kubernetes.io/arch: amd64, so Arm (t2a, c4a) nodes will not schedule
    these pods.
  EOT
  type = object({
    machine_type = string
    size         = number
    disk_gbs     = number
  })
  default = {
    machine_type = "n2-standard-4" # 4 vCPU, 16 GiB RAM
    size         = 3
    disk_gbs     = 100
  }
}

variable "worker_pool" {
  description = <<-EOT
    Node pool running NativeLink build workers. vCPUs and memory are read
    from the machine type, and worker pod requests, limits and scheduler
    capacity are derived from them.

      size            — nodes PER ZONE when autoscaling is off (see zones).
      local_ssd_count — 375 GB local NVMe SSDs to stripe and put the
                        kubelet's disk on, so build trees live on fast local
                        scratch instead of the boot disk. 0 for none. The
                        count must be one the machine type allows (e.g. 1, 2,
                        4 or 8 on n2-standard-8); "-lssd" types (c3, c4)
                        need exactly their bundled count.
      spot            — Spot VMs. Cheaper; an interrupted action is retried.
      autoscaling     — GKE's cluster autoscaler scales the pool between
                        min_count and max_count nodes in total on pending
                        worker pods (pairs with the worker provisioner in
                        tier "full").
  EOT
  type = object({
    machine_type    = string
    size            = number
    autoscaling     = bool
    min_count       = number
    max_count       = number
    disk_gbs        = number
    local_ssd_count = number
    spot            = bool
  })
  default = {
    machine_type    = "n2-standard-8" # 8 vCPU, 32 GiB RAM
    size            = 2
    autoscaling     = false
    min_count       = 0
    max_count       = 4
    disk_gbs        = 100
    local_ssd_count = 1 # 375 GB local NVMe
    spot            = false
  }

  validation {
    condition     = !var.worker_pool.autoscaling || var.worker_pool.max_count >= var.worker_pool.min_count
    error_message = "worker_pool.max_count must be at least min_count."
  }

  validation {
    condition     = var.worker_pool.local_ssd_count >= 0
    error_message = "worker_pool.local_ssd_count must be 0 or more."
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# GCS (tier "full")
# ─────────────────────────────────────────────────────────────────────────────

variable "gcs_bucket_name" {
  description = "Globally unique Cloud Storage bucket name for the CAS. Empty derives \"<name_prefix>-cas-<project id>\". The bucket is created in region."
  type        = string
  default     = ""
}

variable "gcs_kms_key_name" {
  description = "Cloud KMS key for bucket encryption (CMEK), as projects/<p>/locations/<region>/keyRings/<r>/cryptoKeys/<k>, in the bucket's region. Empty uses Google-managed keys. Cloud Storage's service agent is granted use of this key."
  type        = string
  default     = ""

  validation {
    condition     = var.gcs_kms_key_name == "" || can(regex("^projects/[^/]+/locations/[^/]+/keyRings/[^/]+/cryptoKeys/[^/]+$", var.gcs_kms_key_name))
    error_message = "gcs_kms_key_name must be a full key name: projects/<project>/locations/<region>/keyRings/<ring>/cryptoKeys/<key>."
  }
}

variable "gcs_object_expiry_days" {
  description = "Delete CAS objects this many days after they were written, so the cache does not grow without bound. 0 keeps everything."
  type        = number
  default     = 30
}

variable "gcs_force_destroy" {
  description = "Let `terraform destroy` delete the bucket while it still holds objects. A build cache holds only reproducible blobs."
  type        = bool
  default     = true
}

variable "object_store_shards" {
  description = "Number of key prefixes the CAS spreads objects across in the bucket, so request load spreads across GCS's per-prefix autoscaling."
  type        = number
  default     = 10
}

variable "ca_bundle_file" {
  description = <<-EOT
    Path to a full PEM CA bundle. REQUIRED when tier = "full".

    The chart ships a `ca-certs` Secret containing Amazon and Starfield roots
    ONLY. GCS presents Google Trust Services roots, so with the bundled certs
    every CAS write fails the TLS handshake with UnknownIssuer, sometimes not
    until a large upload starts, so the cache looks healthy first.

    Produce one with:
      curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt
    or copy /etc/ssl/certs/ca-certificates.crt out of any distro image.
  EOT
  type        = string
  default     = ""
}

# ─────────────────────────────────────────────────────────────────────────────
# NativeLink chart
# ─────────────────────────────────────────────────────────────────────────────

variable "chart_version" {
  description = "Version of the NativeLink enterprise Helm chart. This module is written against 1.10.2 (NativeLink v1.10.2). Ignored when chart_source is a local path, where Chart.yaml decides."
  type        = string
  default     = "1.10.2"
}

variable "chart_source" {
  description = <<-EOT
    Where to install the chart from. Either:

      - an OCI registry ref, the default, e.g. "oci://helm.nativelink.dev/nativelink".
        The chart artifact is license-gated, so this needs
        nativelink_license_token even for tier "mvp", whose IMAGES are public.
        Terraform authenticates the pull directly; no separate
        `helm registry login` is required.

      - a local path to an unpacked chart directory or a packaged .tgz.
  EOT
  type        = string
  default     = "oci://helm.nativelink.dev/nativelink"
}

variable "extra_values" {
  description = <<-EOT
    Extra Helm values, as a YAML document, merged OVER the values this module
    renders (Helm's later-file-wins merge). Use it to set any chart key the
    module has no variable for, without editing values/*.tftpl.
  EOT
  type        = string
  default     = ""
}

variable "nativelink_license_token" {
  description = <<-EOT
    NativeLink enterprise license token. One credential, two jobs:

      - pulling the CHART from the license-gated registry (required at BOTH
        tiers whenever chart_source is an oci:// ref);
      - pulling the license-gated UI, self-service API, BEP ETL and
        worker-provisioner IMAGES in tier "full".

    Prefer passing this through TF_VAR_nativelink_license_token rather than
    writing it into a tfvars file.
  EOT
  type        = string
  default     = ""
  sensitive   = true
}

variable "nativelink_image_tag" {
  description = "Overrides the NativeLink CAS/worker image tag. Empty uses the chart appVersion (v1.10.2 for chart 1.10.2)."
  type        = string
  default     = ""
}

variable "worker_image" {
  description = "Toolchain image build actions execute inside. Must be linux/amd64, carry CA certificates, and match the container-image platform property clients send byte for byte."
  type        = string
  default     = "docker.io/buildpack-deps:bookworm"
}

variable "worker_replicas_per_node" {
  description = "Static mode: NativeLink worker pods per worker node. The worker Deployment gets worker_pool.size times the number of zones (min_count when autoscaling, at least 1) times this many replicas."
  type        = number
  default     = 1
}

variable "storage_class_name" {
  description = "Kubernetes StorageClass for CAS, Redis, Postgres, MongoDB and Prometheus PVCs. The default is GKE's own default class, \"standard-rwo\" (pd-balanced through the Compute Engine persistent disk CSI driver, encrypted at rest); \"premium-rwo\" (pd-ssd) is the faster built-in choice."
  type        = string
  default     = "standard-rwo"
}

variable "cas_pvc_size_gbs" {
  description = "Size of the CAS PersistentVolumeClaim in GiB (used in tier \"mvp\", or tier \"full\" when features.cas_hpa is false)."
  type        = number
  default     = 200
}

variable "cas_local_cache_gbs" {
  description = "Budget for the CAS filesystem upper tier when features.cas_hpa disables the PVC and the tier falls back to an emptyDir on the node OS disk."
  type        = number
  default     = 20
}

# ─────────────────────────────────────────────────────────────────────────────
# Exposure & data stores
# ─────────────────────────────────────────────────────────────────────────────

variable "cas_load_balancer" {
  description = <<-EOT
    How build clients reach the CAS on :50051 (and BEP on :50081).

      "internal" — internal passthrough Network Load Balancer with a private
                   VPC address, reachable from every region of the VPC.
      "public"   — external passthrough Network Load Balancer, taking clients
                   from api_allowed_cidrs only.
      "none"     — ClusterIP only; reach it via ingress or kubectl port-forward.
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public", "none"], var.cas_load_balancer)
    error_message = "cas_load_balancer must be internal, public or none."
  }
}

variable "ui_load_balancer" {
  description = <<-EOT
    How the on-prem Web UI is exposed when tier = "full". Same options as
    cas_load_balancer.

    The UI carries no authentication of its own unless oauth2 is configured —
    keep this "internal" (or "none" behind ingress + OAuth2) unless you are
    putting an identity proxy in front of it.
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public", "none"], var.ui_load_balancer)
    error_message = "ui_load_balancer must be internal, public or none."
  }
}

variable "redis_replicas" {
  description = "Redis replica count. Sentinel needs at least 2 for a quorum of 2."
  type        = number
  default     = 2
}

variable "redis_memory_gbs" {
  description = "Memory request per Redis replica, in GiB. Redis maxmemory is set one GiB below this and the pod limit two above."
  type        = number
  default     = 6
}

# ─────────────────────────────────────────────────────────────────────────────
# Cluster addons
# ─────────────────────────────────────────────────────────────────────────────

variable "cluster_addons" {
  description = <<-EOT
    Prerequisites the NativeLink chart's optional features depend on. GKE
    itself serves metrics.k8s.io (cas.hpa, workers.specs[*].hpa), runs the
    cluster autoscaler (worker_pool.autoscaling) and the Persistent Disk CSI
    driver, so none of those is installed here.

      monitoring    -> monitoring.coreos.com CRDs + Prometheus. Required by
                       cas.serviceMonitor, workers.podMonitor and
                       redis.metrics.serviceMonitor.
      ingress_nginx -> IngressClass and controller for ingress / UI ingress.
      grafana       -> dashboards; pairs with enableGrafanaDashboard.
  EOT
  type = object({
    monitoring    = bool
    ingress_nginx = bool
    grafana       = bool
  })
  default = {
    monitoring    = true
    ingress_nginx = true
    grafana       = true
  }
}

variable "addon_versions" {
  description = "Pinned addon Helm chart versions so re-applies install tested releases."
  type = object({
    kube_prometheus_stack = string
    ingress_nginx         = string
    cert_manager          = string
  })
  default = {
    kube_prometheus_stack = "91.4.0"
    ingress_nginx         = "4.15.1"
    cert_manager          = "1.16.2"
  }
}

variable "prometheus_pvc_size_gbs" {
  description = "Prometheus TSDB volume size in GiB."
  type        = number
  default     = 50
}

# ─────────────────────────────────────────────────────────────────────────────
# NativeLink feature surface
# ─────────────────────────────────────────────────────────────────────────────

variable "features" {
  description = <<-EOT
    Optional NativeLink chart features for tier "full". Each is independently
    switchable so a deployment can be tailored or bisected without editing the
    values templates.

      monitoring         OTel collector, ServiceMonitors, PodMonitor, Redis
                         exporter, Grafana dashboard. Needs cluster_addons.monitoring.
      dedup              Content-defined chunking for large blobs + existence cache.
      hints              Origin events plus historical resource hints.
      hints_sync         Refresh hints from the on-prem API (needs hints).
      bbbrowser          Buildbarn browser for inspecting actions and outputs.
      cas_hpa            Horizontal autoscaling for the CAS. Forces the CAS
                         filesystem PVC off (RWO disks cannot back >1 replica).
      worker_hpa         Horizontal autoscaling for static worker specs (ignored
                         in provisioner mode).
      persistent_workers Declares Bazel remote persistent-worker platform
                         properties on the scheduler.
      ingress            gRPC ingress for CAS/BES and HTTP ingress for the UI.
                         Needs cluster_addons.ingress_nginx.
  EOT
  type = object({
    monitoring         = bool
    dedup              = bool
    hints              = bool
    hints_sync         = bool
    bbbrowser          = bool
    cas_hpa            = bool
    worker_hpa         = bool
    persistent_workers = bool
    ingress            = bool
  })
  default = {
    monitoring         = true
    dedup              = true
    hints              = true
    hints_sync         = false
    bbbrowser          = true
    cas_hpa            = true
    worker_hpa         = false
    persistent_workers = true
    ingress            = true
  }
}

variable "worker_mode" {
  description = <<-EOT
    How worker pods are created in tier "full".

      "provisioner" — the Rust worker-provisioner creates and drains pods from
                      queue demand, scaling from zero.
      "static"      — a fixed-replica worker Deployment. Fewer moving parts.
  EOT
  type        = string
  default     = "provisioner"

  validation {
    condition     = contains(["static", "provisioner"], var.worker_mode)
    error_message = "worker_mode must be \"static\" or \"provisioner\"."
  }
}

variable "provisioner_mode" {
  description = "\"active\" creates and drains worker pods; \"shadow\" logs decisions without acting."
  type        = string
  default     = "active"

  validation {
    condition     = contains(["active", "shadow"], var.provisioner_mode)
    error_message = "provisioner_mode must be \"active\" or \"shadow\"."
  }
}

variable "provisioner_workers" {
  description = "Worker count bounds for the provisioner's build pool."
  type = object({
    min = number
    max = number
  })
  default = {
    min = 0
    max = 4
  }
}

variable "worker_init_tag" {
  description = "Optional override for nativelink-worker-init tag. Empty follows the chart appVersion (v1.10.2 for chart 1.10.2)."
  type        = string
  default     = ""
}

variable "cas_replicas" {
  description = "CAS replica count in tier \"full\". Above 1 requires Redis + GCS."
  type        = number
  default     = 2
}

variable "cas_max_replicas" {
  description = "Upper bound for the CAS HPA."
  type        = number
  default     = 4
}

variable "worker_max_replicas" {
  description = "Upper bound for the static worker HPA (only when worker_mode = \"static\" and features.worker_hpa = true)."
  type        = number
  default     = 4
}

variable "max_action_timeout" {
  description = "Ceiling on a single action's runtime, in seconds."
  type        = number
  default     = 3600
}

variable "ingress_tls_secret_name" {
  description = "Name of a kubernetes.io/tls Secret in the NativeLink namespace for the cas., bes. and ui. ingress hosts. Empty serves plaintext unless ingress_acme_email is set."
  type        = string
  default     = ""
}

variable "ingress_load_balancer" {
  description = <<-EOT
    The ingress controller's passthrough Network Load Balancer, which serves
    the cas., bes. and ui. hosts: "internal" (reachable from the VPC) or
    "public" (clients from api_allowed_cidrs only). ingress_acme_email needs
    "public".
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public"], var.ingress_load_balancer)
    error_message = "ingress_load_balancer must be internal or public."
  }
}

variable "ingress_acme_email" {
  description = "Contact email for Let's Encrypt. Setting it installs cert-manager and a ClusterIssuer, and opens the ingress load balancer to the internet for HTTP-01 validation: GKE applies source ranges to every port of a Service, so api_allowed_cidrs is then enforced by ingress-nginx itself (everything but the ACME challenge path gets 403). Needs ingress_domain and ingress_load_balancer = \"public\"."
  type        = string
  default     = ""
}

variable "ingress_acme_staging" {
  description = "Issue from Let's Encrypt staging CA instead of production while validating DNS and firewall rules."
  type        = bool
  default     = false
}

variable "ingress_tls_cert_pem" {
  description = "PEM certificate chain for ingress_tls_secret_name (leaf first). Used with ingress_tls_key_pem when not using ACME."
  type        = string
  default     = ""
}

variable "ingress_tls_key_pem" {
  description = "PEM private key matching ingress_tls_cert_pem."
  type        = string
  default     = ""
  sensitive   = true
}

variable "ingress_domain" {
  description = <<-EOT
    Base domain for the cas., bes. and ui. ingress hosts, e.g. "nl.example.com".
    Ingress is off without it: the load balancer's IP is known only after
    apply, too late to derive hosts from. Point *.<domain> at that IP (output
    ingress_lb_ip), or set dns_managed_zone to have Terraform create the
    record.
  EOT
  type        = string
  default     = ""
}

variable "dns_managed_zone" {
  description = "Name (not DNS name) of the Cloud DNS managed zone, in project_id, that holds ingress_domain. When set, Terraform creates the *.<ingress_domain> A record to the ingress load balancer."
  type        = string
  default     = ""
}

variable "oauth2" {
  description = <<-EOT
    OIDC single sign-on for the web UI (e.g. Google, Okta, Microsoft Entra ID).
    Disabled unless issuer_url, client_id and client_secret are all set.
    For Microsoft Entra ID, set user_claim = "oid".
    cookie_secret must be 32 characters; left empty, Terraform generates one.
  EOT
  type = object({
    issuer_url        = string
    client_id         = string
    client_secret     = string
    provider          = string
    user_claim        = string
    redirect_url_base = string
    cookie_secret     = string
  })
  default = {
    issuer_url        = ""
    client_id         = ""
    client_secret     = ""
    provider          = "OIDC"
    user_claim        = ""
    redirect_url_base = ""
    cookie_secret     = ""
  }
  sensitive = true
}
