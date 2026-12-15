# ─────────────────────────────────────────────────────────────────────────────
# Cloud Storage as the durable CAS backend (tier = "full").
#
# cas.cloudProvider = "gcs" with cas.gcs.{bucket,storeNumShards}. Access is
# keyless through GKE Workload Identity: the `nativelink` Kubernetes
# ServiceAccount, which the CAS, the scheduler and every worker pod (static or
# provisioned) run under, is annotated with a Google service account that may
# touch this one bucket. NativeLink's GCS store falls back to the metadata
# server when no key file is set, and the GKE metadata server answers it with
# that account's token. No key enters the cluster.
#
# GCS presents Google Trust Services roots, which the chart's bundled ca-certs
# Secret lacks, so tier "full" also mounts ca_bundle_file (nativelink.tf).
# ─────────────────────────────────────────────────────────────────────────────

locals {
  is_full = var.tier == "full"

  bucket_name = var.gcs_bucket_name != "" ? var.gcs_bucket_name : "${var.name_prefix}-cas-${local.project_id}"

  # The chart's shared ServiceAccount (serviceAccount.name in the values
  # templates). Every pod that opens the bucket runs as it.
  cas_ksa_name = "nativelink"
}

# The GKE metadata server mints the CAS account's tokens through the IAM
# Credentials API; with it off, NativeLink's first token fetch fails and the
# store goes anonymous. Left on at destroy: other things may use them.
resource "google_project_service" "cas" {
  for_each = local.is_full ? toset(["storage.googleapis.com", "iamcredentials.googleapis.com"]) : toset([])

  project            = local.project_id
  service            = each.value
  disable_on_destroy = false
}

# With CMEK, Cloud Storage's own service agent encrypts and decrypts, not the
# CAS account, so the agent needs the key before the bucket can name it.
data "google_storage_project_service_account" "this" {
  count   = local.is_full && var.gcs_kms_key_name != "" ? 1 : 0
  project = local.project_id
}

resource "google_kms_crypto_key_iam_member" "gcs_agent" {
  count = local.is_full && var.gcs_kms_key_name != "" ? 1 : 0

  crypto_key_id = var.gcs_kms_key_name
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  member        = "serviceAccount:${data.google_storage_project_service_account.this[0].email_address}"
}

resource "google_storage_bucket" "cas" {
  count = local.is_full ? 1 : 0

  project  = local.project_id
  name     = local.bucket_name
  location = upper(local.region)
  # A build cache holds only reproducible blobs.
  force_destroy = var.gcs_force_destroy

  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"

  # Soft delete keeps (and bills) every evicted blob for a week by default;
  # nothing in a cache is worth restoring.
  soft_delete_policy {
    retention_duration_seconds = 0
  }

  dynamic "encryption" {
    for_each = var.gcs_kms_key_name != "" ? [1] : []
    content {
      default_kms_key_name = var.gcs_kms_key_name
    }
  }

  # Objects expire this many days after they were written, so the cache does
  # not grow without bound. 0 keeps everything.
  dynamic "lifecycle_rule" {
    for_each = var.gcs_object_expiry_days > 0 ? [1] : []
    content {
      condition {
        age = var.gcs_object_expiry_days
      }
      action {
        type = "Delete"
      }
    }
  }

  depends_on = [google_project_service.cas, google_kms_crypto_key_iam_member.gcs_agent]
}

# ── Workload Identity ────────────────────────────────────────────────────────

resource "google_service_account" "cas" {
  count = local.is_full ? 1 : 0

  project      = local.project_id
  account_id   = "${var.name_prefix}-cas"
  display_name = "NativeLink CAS (${var.name_prefix})"

  depends_on = [google_project_service.this]

  lifecycle {
    precondition {
      condition     = length("${var.name_prefix}-cas") <= 30
      error_message = "name_prefix is too long: the CAS service account id \"${var.name_prefix}-cas\" must be at most 30 characters."
    }
  }
}

resource "google_storage_bucket_iam_member" "cas" {
  count = local.is_full ? 1 : 0

  bucket = google_storage_bucket.cas[0].name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.cas[0].email}"
}

# Lets the namespace's `nativelink` ServiceAccount act as the Google account.
# The member names the cluster's workload pool, which exists only once a
# cluster with Workload Identity does.
resource "google_service_account_iam_member" "cas_workload_identity" {
  count = local.is_full ? 1 : 0

  service_account_id = google_service_account.cas[0].name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${local.workload_pool}[${var.kubernetes_namespace}/${local.cas_ksa_name}]"

  depends_on = [google_container_cluster.this, google_project_service.cas]
}

# NativeLink fetches its first token when the store starts and, if that fails,
# silently carries on anonymously, so every write fails until the pod restarts.
# IAM grants take a minute or so to reach the metadata server; wait it out
# before the chart starts any pod.
resource "time_sleep" "cas_iam" {
  count = local.is_full ? 1 : 0

  create_duration = "60s"
  triggers = {
    workload_identity = google_service_account_iam_member.cas_workload_identity[0].id
    bucket            = google_storage_bucket_iam_member.cas[0].id
  }
}
