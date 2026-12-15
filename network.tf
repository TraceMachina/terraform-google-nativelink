# ─────────────────────────────────────────────────────────────────────────────
# VPC
#
# One VPC-native subnet holds every node, with secondary ranges for pod and
# Service IPs (pods get real VPC addresses, so peered networks see them).
# Nodes have no public IPs: Cloud NAT carries their egress to public
# registries, and Private Google Access sends Google API traffic (GCS,
# Artifact Registry) over Google's network instead, since CAS reads and
# writes are the deployment's largest traffic and NAT bills per GB.
# ─────────────────────────────────────────────────────────────────────────────

locals {
  project_id = var.project_id
  region     = var.region

  # Secondary range names the cluster's ip_allocation_policy refers to.
  pods_range_name     = "${var.name_prefix}-pods"
  services_range_name = "${var.name_prefix}-services"
}

# Creating the network needs these APIs. Left on at destroy: other things in
# the project may use them.
resource "google_project_service" "this" {
  for_each = toset(["compute.googleapis.com", "container.googleapis.com", "iam.googleapis.com"])

  project            = local.project_id
  service            = each.value
  disable_on_destroy = false
}

resource "google_compute_network" "this" {
  project                 = local.project_id
  name                    = var.name_prefix
  auto_create_subnetworks = false

  depends_on = [google_project_service.this]
}

resource "google_compute_subnetwork" "this" {
  project       = local.project_id
  name          = "${var.name_prefix}-nodes"
  region        = local.region
  network       = google_compute_network.this.id
  ip_cidr_range = var.subnet_cidr

  # Private nodes reach GCS and Artifact Registry without the NAT.
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = local.pods_range_name
    ip_cidr_range = var.pods_cidr
  }

  secondary_ip_range {
    range_name    = local.services_range_name
    ip_cidr_range = var.services_cidr
  }
}

# Egress for private nodes: image pulls from docker.io, ghcr.io and the like.
resource "google_compute_router" "this" {
  project = local.project_id
  name    = var.name_prefix
  region  = local.region
  network = google_compute_network.this.id
}

resource "google_compute_router_nat" "this" {
  project                            = local.project_id
  name                               = var.name_prefix
  router                             = google_compute_router.this.name
  region                             = local.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"

  subnetwork {
    name                    = google_compute_subnetwork.this.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }

  # A build node pulls many layers and fetches many sources at once; the fixed
  # 64 ports per VM default runs out and connections time out.
  enable_dynamic_port_allocation      = true
  enable_endpoint_independent_mapping = false
  min_ports_per_vm                    = 64
  max_ports_per_vm                    = 4096

  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

# No extra firewall rules for control-plane-to-node traffic (admission
# webhooks on 8443 and the like). The cluster's control plane uses Private
# Service Connect, which only carries traffic from the VPC to the control
# plane; the control plane reaches nodes and pods through the
# konnectivity-agent tunnel the nodes open, so webhook calls arrive from a
# pod address, which GKE's own gke-<cluster>-<hash>-all rule admits on every
# port. The 443/10250-only limit applies to older VPC-peering private clusters
# (master_ipv4_cidr_block), which this module does not create.
