output "cluster_name" {
  description = "Name of the GKE cluster."
  value       = google_container_cluster.this.name
}

output "cluster_endpoint" {
  description = "GKE API endpoint (the private one when api_endpoint_is_public is false), for configuring the kubernetes and helm providers."
  # Through the readiness anchor in cluster.tf, so providers configured from it
  # start once the node pools are up.
  value = "https://${terraform_data.cluster_ready.output.endpoint}"

  precondition {
    condition = length(var.api_allowed_cidrs) > 0 || !(
      var.api_endpoint_is_public
      || var.cas_load_balancer == "public"
      || var.ui_load_balancer == "public"
      || (var.features.ingress && var.ingress_load_balancer == "public")
    )
    error_message = "Set api_allowed_cidrs to the ranges that may reach the public GKE API endpoint and any public load balancer (CAS, UI, ingress), e.g. your office or VPN egress. [\"0.0.0.0/0\"] opens them to the internet; make the endpoint private and the load balancers internal to need none."
  }

  precondition {
    condition     = var.ingress_acme_email == "" || (var.features.ingress && var.ingress_domain != "" && var.ingress_load_balancer == "public")
    error_message = "ingress_acme_email needs features.ingress, an ingress_domain, and ingress_load_balancer = \"public\": Let's Encrypt has to reach the ingress on port 80."
  }
}

output "cluster_ca_certificate" {
  description = "Base64 cluster CA certificate, for configuring the kubernetes and helm providers."
  value       = terraform_data.cluster_ready.output.ca_certificate
}

output "kubeconfig_command" {
  description = "Merge credentials for this GKE cluster into ~/.kube/config. Needs gcloud and its gke-gcloud-auth-plugin component."
  value       = "gcloud container clusters get-credentials ${google_container_cluster.this.name} --region ${local.region} --project ${local.project_id}${var.api_endpoint_is_public ? "" : " --internal-ip"}"
}

output "network_self_link" {
  description = "Self link of the VPC network (for VPC peering, Network Connectivity Center or firewall rules)."
  value       = google_compute_network.this.self_link
}

output "subnet_self_link" {
  description = "Self link of the subnet holding the nodes, and internal load balancers."
  value       = google_compute_subnetwork.this.self_link
}

output "pod_source_cidrs" {
  description = "Source ranges of NativeLink traffic to other VPC, peered or on-prem addresses: pods keep their own IPs (pods_cidr) for private destinations, and host-network pods use node IPs (subnet_cidr). Firewalls on machines NativeLink must reach should admit both."
  value       = [var.subnet_cidr, var.pods_cidr]
}

output "node_network_tag" {
  description = "Network tag on every node. Target it in VPC firewall rules that should apply to the nodes."
  value       = local.node_tag
}

output "node_service_account_email" {
  description = "Service account the nodes run as. Grant it roles/artifactregistry.reader on registries in other projects that hold your images."
  value       = google_service_account.nodes.email
}

output "cas_endpoint_command" {
  description = "Resolve the CAS address once the Network Load Balancer has provisioned."
  value       = var.cas_load_balancer == "none" ? "kubectl -n ${var.kubernetes_namespace} port-forward svc/${local.cas_service_name} 50051:50051" : "kubectl -n ${var.kubernetes_namespace} get svc ${local.cas_lb_service_name} -o jsonpath='{.status.loadBalancer.ingress[0].ip}'"
}

output "bazel_flags" {
  description = "Flags pointing Bazel at this deployment. Substitute the CAS load balancer address for CAS_HOST (and the UI's for UI_HOST in tier \"full\"). In tier \"full\" with worker_mode = \"provisioner\" every action must name a container-image: the worker provisioner launches that image, and an action without one is never run."
  value = local.is_full ? join(" ", [
    "--remote_cache=grpc://CAS_HOST:50051",
    "--remote_executor=grpc://CAS_HOST:50051",
    "--remote_instance_name=main",
    "--bes_backend=grpc://CAS_HOST:50081",
    "--bes_results_url=http://UI_HOST/a/onprem/build",
    # The provisioner launches the image each action names; with none it
    # creates no worker and the action queues forever.
    "--remote_default_exec_properties=container-image=${var.worker_image}",
    ]) : join(" ", [
    "--remote_cache=grpc://CAS_HOST:50051",
    "--remote_executor=grpc://CAS_HOST:50051",
    "--remote_instance_name=main",
  ])
}

output "gcs" {
  description = "Cloud Storage bucket backing the CAS and the Google service account the nativelink ServiceAccount acts as through Workload Identity (tier \"full\")."
  value = local.is_full ? {
    bucket                = google_storage_bucket.cas[0].name
    service_account_email = google_service_account.cas[0].email
  } : null
}

output "ingress_lb_ip" {
  description = "IP of the ingress controller's load balancer. Point *.<ingress_domain> at it (an A record), unless dns_managed_zone already does."
  value       = local.ingress_lb_ip != "" ? local.ingress_lb_ip : null
}

output "ui_endpoint_command" {
  description = "Resolve the Web UI address (tier \"full\")."
  value       = local.is_full ? (var.ui_load_balancer == "none" ? "kubectl -n ${var.kubernetes_namespace} port-forward svc/${local.chart_fullname}-ui-onprem 8080:80" : "kubectl -n ${var.kubernetes_namespace} get svc ${local.chart_fullname}-ui-onprem -o jsonpath='{.status.loadBalancer.ingress[0].ip}'") : null
}

output "feature_summary" {
  description = "Which optional features this deployment actually enabled, after mutual exclusions were resolved."
  value = {
    tier               = var.tier
    worker_mode        = local.is_full ? var.worker_mode : "static"
    worker_autoscaling = var.worker_pool.autoscaling
    worker_local_nvme  = local.worker_local_nvme
    provisioner_mode   = local.is_full && var.worker_mode == "provisioner" ? var.provisioner_mode : "n/a"
    monitoring         = local.is_full ? var.features.monitoring : false
    dedup              = local.is_full ? var.features.dedup : false
    hints              = local.is_full ? var.features.hints : false
    bbbrowser          = local.is_full ? var.features.bbbrowser : false
    cas_hpa            = local.is_full ? var.features.cas_hpa : false
    cas_filesystem_pvc = local.is_full ? local.cas_pvc_enabled : true
    worker_hpa         = local.is_full ? local.worker_hpa_enabled : false
    persistent_workers = local.is_full ? local.persistent_workers_enabled : false
    ingress            = local.is_full ? local.ingress_enabled : false
    oauth2             = local.is_full ? nonsensitive(local.oauth2_enabled) : false
    max_action_timeout = var.max_action_timeout
  }
}

output "kubernetes_namespace" {
  description = "Namespace the NativeLink release is installed into."
  value       = var.kubernetes_namespace
}
