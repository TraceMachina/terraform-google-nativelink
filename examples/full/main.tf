# Tier "full": everything in "mvp", plus the Web UI, self-service API, BEP ETL,
# Redis, Postgres and MongoDB, the worker provisioner, and GCS as the CAS
# backend, reached through Workload Identity with no keys.

module "nativelink" {
  source  = "TraceMachina/nativelink/google"
  version = "~> 0.1"

  project_id        = var.project_id
  region            = var.region
  tier              = "full"
  name_prefix       = "nativelink"
  api_allowed_cidrs = var.api_allowed_cidrs

  nativelink_license_token = var.nativelink_license_token

  # GCS presents Google Trust Services roots, which the chart's own bundle
  # lacks. Fetch a full bundle next to this file first:
  #   curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt
  ca_bundle_file = "ca-certificates.crt"

  # Nodes in three zones survive a zone outage; one zone is cheaper. Fixed
  # pool sizes are per zone.
  zones = var.zones

  # Keep the cluster from being deleted by accident; turn it off and apply
  # before a deliberate `terraform destroy`.
  # deletion_protection = true

  # Room for Redis, Postgres, MongoDB, the UI, API, ETL, worker provisioner,
  # Prometheus and ingress-nginx. One per zone: three nodes across three zones.
  system_pool = {
    machine_type = "n2-standard-8" # 8 vCPU, 32 GiB
    size         = 1
    disk_gbs     = 150
  }

  # The worker provisioner creates worker pods from queued actions, and GKE's
  # cluster autoscaler adds nodes for them, from zero. min_count and max_count
  # are totals across zones.
  worker_pool = {
    machine_type    = "n2-standard-8" # 8 vCPU, 32 GiB
    size            = 2
    autoscaling     = true
    min_count       = 0
    max_count       = 4
    disk_gbs        = 100
    local_ssd_count = 1 # 375 GB local NVMe
    spot            = false
  }

  worker_image = "docker.io/buildpack-deps:bookworm"

  # Empty derives the bucket name from name_prefix and the project.
  # gcs_bucket_name  = "myorg-nativelink-cas"
  # gcs_kms_key_name = "projects/my-project/locations/us-central1/keyRings/nl/cryptoKeys/cas"
  gcs_object_expiry_days = 30

  cas_load_balancer = "internal"
  # The UI has no login of its own unless OAuth2 is configured: keep it
  # internal, or put an identity proxy in front.
  ui_load_balancer = "internal"

  # Ingress needs a domain for its cas., bes. and ui. hosts.
  # ingress_domain        = "nl.example.com"
  # dns_managed_zone      = "nl-example-com" # Cloud DNS zone; creates *.nl.example.com
  # ingress_acme_email    = "platform@example.com" # Let's Encrypt via cert-manager
  # ingress_load_balancer = "public"               # needed for ACME
}
