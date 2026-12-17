# Tier "mvp": the CAS and RBE scheduler on the system node and two build
# workers, one per worker node, in one zone, with the CAS on a pd-balanced
# persistent disk. Every image this tier runs is public; the license token is
# still needed to pull the chart.

module "nativelink" {
  source  = "TraceMachina/nativelink/google"
  version = "~> 0.1"

  project_id        = var.project_id
  region            = var.region
  tier              = "mvp"
  api_allowed_cidrs = var.api_allowed_cidrs

  nativelink_license_token = var.nativelink_license_token

  # Use x86_64 machine types: the published worker images are amd64 only.
  # Sizes are per zone; with zones unset that is one zone.
  system_pool = {
    machine_type = "n2-standard-4" # 4 vCPU, 16 GiB
    size         = 1
    disk_gbs     = 100
  }

  worker_pool = {
    machine_type    = "n2-standard-8" # 8 vCPU, 32 GiB
    size            = 2
    autoscaling     = false
    min_count       = 0
    max_count       = 2
    disk_gbs        = 100
    local_ssd_count = 1 # 375 GB local NVMe
    spot            = false
  }

  # Replace with an image carrying your toolchain. It must match the
  # container-image property your build client sends, byte for byte.
  worker_image = "docker.io/buildpack-deps:bookworm"

  # Internal passthrough load balancer: reachable from the VPC and anything
  # routed into it.
  cas_load_balancer = "internal"
}
