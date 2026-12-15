variable "project_id" {
  description = "Google Cloud project to deploy into."
  type        = string
}

variable "region" {
  description = "Google Cloud region, e.g. us-central1."
  type        = string
  default     = "us-central1"
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the public GKE API endpoint, e.g. your office or VPN egress."
  type        = list(string)
}

variable "nativelink_license_token" {
  description = "NativeLink Enterprise license token. Pass it through TF_VAR_nativelink_license_token."
  type        = string
  sensitive   = true
}

variable "zones" {
  description = "Zones to run nodes in. Node pool sizes are per zone. Empty takes the region's first zone."
  type        = list(string)
  default     = []
}
