# NativeLink Enterprise on Google Kubernetes Engine

A Terraform module that runs [NativeLink](https://nativelink.com) Enterprise,
a remote build cache and remote execution service, on GKE. It creates:

- a VPC with one VPC-native subnet, Cloud NAT and Private Google Access
- a regional GKE cluster with a system node pool and a build-worker node pool,
  both with Workload Identity
- a Cloud Storage bucket for the cache, reached through Workload Identity
  (tier `full`)
- the NativeLink Enterprise Helm chart

## Usage

```hcl
module "nativelink" {
  source  = "TraceMachina/nativelink/google"
  version = "~> 0.1"

  project_id               = "my-project"
  region                   = "us-central1"
  tier                     = "mvp"
  api_allowed_cidrs        = ["203.0.113.0/24"]
  nativelink_license_token = var.nativelink_license_token
}
```

The module doesn't configure providers. Configure `google` for the project,
and point `kubernetes` and `helm` at the cluster through the module's
`cluster_endpoint` and `cluster_ca_certificate` outputs. The examples show the
full setup:

| Example                          | What it deploys                                                                            |
| -------------------------------- | ------------------------------------------------------------------------------------------ |
| [`examples/mvp`](examples/mvp)   | The cache and scheduler, plus two build workers. Every image it runs is public.            |
| [`examples/full`](examples/full) | Adds the Web UI, self-service API, build event processing, the worker provisioner and GCS. |

To run one:

```sh
cd examples/mvp
cp terraform.tfvars.example terraform.tfvars   # set project, region and CIDRs
export TF_VAR_nativelink_license_token="..."
terraform init
terraform apply
$(terraform output -raw kubeconfig_command)
../../scripts/verify-deployment.sh
```

## Requirements

- Terraform 1.7 or later, and gcloud with application-default credentials on
  the machine that runs it. `kubeconfig_command` also needs the
  `gke-gcloud-auth-plugin` component.
- These APIs, which the module turns on if they're off: Compute Engine
  (`compute`), Kubernetes Engine (`container`), IAM (`iam`), and in tier `full`
  Cloud Storage (`storage`) and IAM Service Account Credentials
  (`iamcredentials`), which Workload Identity mints tokens through. Cloud DNS
  (`dns`) must already be on if you set `dns_managed_zone`, and Cloud KMS if
  you set `gcs_kms_key_name`.
- A NativeLink Enterprise license token. The chart at
  `oci://helm.nativelink.dev/nativelink` needs it at both tiers, and tier
  `full` also uses it to pull the license-gated images. To install a chart
  you've already pulled (for example, into an air-gapped network), set
  `chart_source` to its directory or `.tgz`.
- Tier `full` also needs a full CA bundle in `ca_bundle_file` (see below).
- Written against chart **1.8.6** (NativeLink **v1.9.4**).

## Tiers

- **`mvp`:** the CAS and RBE scheduler, two build workers, and the CAS on a
  Persistent Disk volume.
- **`full`:** adds the Web UI, self-service API, BEP processing, Redis,
  Postgres and MongoDB, the worker provisioner, and GCS as the durable CAS.

## Good to know

**GCS access needs no keys.** In tier `full` the `nativelink` Kubernetes
service account is annotated with a Google service account that holds
`roles/storage.objectAdmin` on the one bucket, and the CAS, scheduler and all
workers run under it. NativeLink fetches its first token when it starts and,
if that fails, carries on anonymously, so the module waits a minute after the
IAM grants before installing the chart. A CAS log full of `Anonymous caller`
means the token fetch failed: fix the binding, then restart the CAS.

**Tier `full` needs `ca_bundle_file`.** The chart's bundled `ca-certs` Secret
holds Amazon roots only, and GCS presents Google Trust Services roots, so
without a full bundle every write fails with `UnknownIssuer`. Fetch one with
`curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt`.

**Load balancers are L4 passthrough Network Load Balancers**, so gRPC passes
through untouched. Internal ones (the default) get global access, so clients
in any region of the VPC reach them; a public one (`cas_load_balancer`,
`ui_load_balancer` or `ingress_load_balancer`) accepts only
`api_allowed_cidrs`. The CAS load balancer carries gRPC and BEP only, never the
scheduler's worker API. Ingress needs `ingress_domain`, with `*.<domain>`
pointing at the `ingress_lb_ip` output; set `dns_managed_zone` to have the
module create that record.

**Let's Encrypt opens the ingress to the internet.** GKE applies a Service's
source ranges to all its ports, so port 80 can't be open to Let's Encrypt
while 443 stays restricted. With `ingress_acme_email` set, the ingress load
balancer takes every source and ingress-nginx enforces `api_allowed_cidrs`
itself, answering everything but the ACME challenge with 403.

**Pods use VPC addresses.** Pod traffic to private destinations leaves from
`pods_cidr`, so anything NativeLink must reach should allow the
`pod_source_cidrs` output.

**Workers use local SSD by default.** With `local_ssd_count = 1`, the local
SSD holds the kubelet's storage, so build trees never touch the boot disk.
Worker CPU, memory and scratch sizes are derived from the machine type.

**Tier `full` workers take their image from each action.** Clients must send
the `container-image` platform property; the `bazel_flags` output includes it.

## Contributing

This repository is a read-only mirror, published from NativeLink's own source
tree on each release. Pull requests here can't be merged, since the next sync
would overwrite them. To report a problem or suggest a change, open an issue.

## License

Apache 2.0. See [LICENSE](LICENSE). The NativeLink Enterprise chart and images
are licensed separately.
