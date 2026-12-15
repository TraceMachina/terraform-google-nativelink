provider "google" {
  project = var.project_id
  region  = var.region

  default_labels = { managed_by = "terraform", stack = "nativelink" }
}

# The access token of whoever runs Terraform (gcloud application-default
# credentials or GOOGLE_APPLICATION_CREDENTIALS), so no kubeconfig context or
# exec plugin is needed. It is fetched once per run and lasts an hour.
data "google_client_config" "default" {}

provider "kubernetes" {
  host                   = module.nativelink.cluster_endpoint
  token                  = data.google_client_config.default.access_token
  cluster_ca_certificate = base64decode(module.nativelink.cluster_ca_certificate)
}

provider "helm" {
  kubernetes {
    host                   = module.nativelink.cluster_endpoint
    token                  = data.google_client_config.default.access_token
    cluster_ca_certificate = base64decode(module.nativelink.cluster_ca_certificate)
  }
}
