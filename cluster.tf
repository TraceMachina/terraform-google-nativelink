# ─────────────────────────────────────────────────────────────────────────────
# GKE cluster and node pools
# ─────────────────────────────────────────────────────────────────────────────

data "google_compute_zones" "available" {
  project = local.project_id
  region  = local.region
  status  = "UP"
}

locals {
  # One zone unless asked for more: node counts are per zone on a regional
  # cluster, so every extra zone multiplies the bill.
  zones = length(var.zones) > 0 ? var.zones : [sort(data.google_compute_zones.available.names)[0]]

  workload_pool = "${local.project_id}.svc.id.goog"

  # Every node carries this tag, for firewall rules that target the nodes.
  node_tag = "${var.name_prefix}-node"
}

data "google_compute_machine_types" "system" {
  project = local.project_id
  zone    = local.zones[0]
  filter  = "name = \"${var.system_pool.machine_type}\""
}

data "google_compute_machine_types" "worker" {
  project = local.project_id
  zone    = local.zones[0]
  filter  = "name = \"${var.worker_pool.machine_type}\""
}

locals {
  system_machine = try(data.google_compute_machine_types.system.machine_types[0], null)
  worker_machine = try(data.google_compute_machine_types.worker.machine_types[0], null)

  # Worker pod sizing in main.tf reads these, so the machine type is the
  # one source of truth for vCPUs, memory and scratch disk. Local SSDs are
  # 375 GB each.
  worker_vcpus      = try(local.worker_machine.guest_cpus, 0)
  worker_memory_gbs = try(floor(local.worker_machine.memory_mb / 1024), 0)
  worker_local_nvme = var.worker_pool.local_ssd_count > 0
  worker_disk_gbs   = local.worker_local_nvme ? var.worker_pool.local_ssd_count * 375 : var.worker_pool.disk_gbs

  # Worker nodes across all zones: the static or starting count, and the most
  # the pool can reach. Fixed-size pools run worker_pool.size per zone; the
  # autoscaler's bounds are totals.
  worker_node_count = var.worker_pool.autoscaling ? max(var.worker_pool.min_count, 1) : var.worker_pool.size * length(local.zones)
  worker_max_nodes  = var.worker_pool.autoscaling ? var.worker_pool.max_count : var.worker_pool.size * length(local.zones)

  node_metadata = { disable-legacy-endpoints = "true" }
}

# ── Node service account ─────────────────────────────────────────────────────

# Nodes otherwise run as the Compute Engine default service account, which
# holds Editor on the project. This one can only write logs and metrics and
# pull images; workloads that call Google APIs use Workload Identity.
resource "google_service_account" "nodes" {
  project      = local.project_id
  account_id   = "${var.name_prefix}-gke-nodes"
  display_name = "GKE nodes (${var.name_prefix})"

  # The IAM API may still be turning on in a new project.
  depends_on = [google_project_service.this]
}

resource "google_project_iam_member" "nodes" {
  for_each = toset([
    "roles/container.defaultNodeServiceAccount",
    "roles/artifactregistry.reader",
  ])

  project = local.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.nodes.email}"
}

# ── Cluster ──────────────────────────────────────────────────────────────────

resource "google_container_cluster" "this" {
  project        = local.project_id
  name           = "${var.name_prefix}-gke"
  location       = local.region
  node_locations = local.zones

  # The provider defaults this to true, which makes `terraform destroy` fail.
  deletion_protection = var.deletion_protection

  # GKE upgrades within the release channel; this is only the floor.
  min_master_version = var.kubernetes_version
  release_channel {
    channel = var.release_channel
  }

  network         = google_compute_network.this.id
  subnetwork      = google_compute_subnetwork.this.id
  networking_mode = "VPC_NATIVE"
  ip_allocation_policy {
    cluster_secondary_range_name  = local.pods_range_name
    services_secondary_range_name = local.services_range_name
  }

  # No initial_node_count or node_config: GKE 1.36.4-gke.1469000+ then builds
  # no default node pool (the pools are below), so no throwaway nodes run as
  # the Compute Engine default service account.

  # Private nodes, and with no master_ipv4_cidr_block the control plane is
  # reached through Private Service Connect. The private endpoint is always
  # on, so nodes never leave the VPC to reach it.
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = !var.api_endpoint_is_public
  }

  master_authorized_networks_config {
    # GKE's default also admits every Google Cloud public IP, anyone's VM
    # included.
    gcp_public_cidrs_access_enabled = false

    dynamic "cidr_blocks" {
      for_each = var.api_allowed_cidrs
      content {
        cidr_block = cidr_blocks.value
      }
    }
  }

  workload_identity_config {
    workload_pool = local.workload_pool
  }

  addons_config {
    # On by default; every PVC (CAS, Redis, Postgres, MongoDB, Prometheus)
    # needs it, so say so.
    gce_persistent_disk_csi_driver_config {
      enabled = true
    }
  }

  lifecycle {
    precondition {
      condition     = alltrue([for z in local.zones : startswith(z, "${local.region}-")])
      error_message = "Every entry in zones must be in region ${local.region}."
    }
  }
}

# ── Node pools ───────────────────────────────────────────────────────────────

# Runs the CAS + RBE scheduler, and in tier "full" the UI, self-service API,
# BEP ETL, Redis, Postgres and MongoDB.
resource "google_container_node_pool" "system" {
  project  = local.project_id
  name     = "system"
  cluster  = google_container_cluster.this.id
  location = local.region

  # Per zone.
  node_count = var.system_pool.size

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  node_config {
    machine_type    = var.system_pool.machine_type
    image_type      = "COS_CONTAINERD"
    disk_type       = "pd-balanced"
    disk_size_gb    = var.system_pool.disk_gbs
    service_account = google_service_account.nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    metadata        = local.node_metadata
    tags            = [local.node_tag]
    labels          = { "nativelink.com/pool" = "system" }

    # Pods see the GKE metadata server, not the node's: a build can't take the
    # node's service account. Everything that calls Google uses Workload
    # Identity.
    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }

  lifecycle {
    precondition {
      condition     = local.system_machine != null && try(local.system_machine.architecture, "") != "ARM64"
      error_message = "system_pool.machine_type must be an x86_64 machine type available in ${local.zones[0]}."
    }
  }

  # Nothing in the pool refers to the NAT or the node account's roles, so
  # without this Terraform would start nodes before they exist (pods then
  # cannot pull images) and delete them while in-cluster resources are still
  # being torn down.
  depends_on = [google_compute_router_nat.this, google_project_iam_member.nodes]
}

# Build workers. Untainted, selected by the nativelink.com/pool label.
resource "google_container_node_pool" "workers" {
  project  = local.project_id
  name     = "workers"
  cluster  = google_container_cluster.this.id
  location = local.region

  # Per zone when fixed. When autoscaling, the bounds are totals across zones
  # and the autoscaler picks whichever zone has capacity.
  node_count         = var.worker_pool.autoscaling ? null : var.worker_pool.size
  initial_node_count = var.worker_pool.autoscaling ? ceil(max(var.worker_pool.min_count, 1) / length(local.zones)) : null

  dynamic "autoscaling" {
    for_each = var.worker_pool.autoscaling ? [1] : []
    content {
      total_min_node_count = var.worker_pool.min_count
      total_max_node_count = var.worker_pool.max_count
      location_policy      = "ANY"
    }
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  # GKE's autoscaler reads labels and local SSD capacity from the pool's own
  # template, so scale-up from zero needs no hints.
  node_config {
    machine_type    = var.worker_pool.machine_type
    image_type      = "COS_CONTAINERD"
    disk_type       = "pd-balanced"
    disk_size_gb    = var.worker_pool.disk_gbs
    spot            = var.worker_pool.spot
    service_account = google_service_account.nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    metadata        = local.node_metadata
    tags            = [local.node_tag]
    labels          = { "nativelink.com/pool" = "worker" }

    # Stripes the local SSDs and puts the kubelet's disk, container layers and
    # emptyDir there, so build trees live on fast local scratch.
    dynamic "ephemeral_storage_local_ssd_config" {
      for_each = local.worker_local_nvme ? [1] : []
      content {
        local_ssd_count = var.worker_pool.local_ssd_count
      }
    }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }

  lifecycle {
    # Changing it replaces the pool, and it only matters at creation.
    ignore_changes = [initial_node_count]

    precondition {
      condition     = local.worker_machine != null && try(local.worker_machine.architecture, "") != "ARM64"
      error_message = "worker_pool.machine_type must be an x86_64 machine type available in ${local.zones[0]}: the published worker images are amd64 only."
    }
  }

  depends_on = [google_compute_router_nat.this, google_project_iam_member.nodes]
}

# ── Readiness anchor ─────────────────────────────────────────────────────────

# Every in-cluster resource (namespaces, Helm releases, Secrets) depends on
# this, so it is created once nodes can run pods and pull images, and on
# destroy it all goes before the node pools, NAT and IAM bindings it needs.
# The cluster endpoint and CA outputs pass through it, so providers configured
# from them wait too.
resource "terraform_data" "cluster_ready" {
  input = {
    endpoint       = google_container_cluster.this.endpoint
    ca_certificate = google_container_cluster.this.master_auth[0].cluster_ca_certificate
  }

  depends_on = [
    google_container_node_pool.system,
    google_container_node_pool.workers,
    google_compute_router_nat.this,
    google_project_iam_member.nodes,
  ]
}
