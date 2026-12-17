# NativeLink Enterprise on Google Kubernetes Engine

A Terraform module that runs [NativeLink](https://nativelink.com) Enterprise,
a remote build cache and remote execution service, on GKE. It creates:

- a VPC with one VPC-native subnet, Cloud NAT and Private Google Access
- a regional GKE cluster with a system node pool and a build-worker node pool,
  both with Workload Identity
- a Cloud Storage bucket for the cache, reached through Workload Identity
  (tier `full`)
- the NativeLink Enterprise Helm chart

## Before you start

- Terraform 1.7 or later.
- gcloud with application-default credentials
  (`gcloud auth application-default login`) for the project to deploy into,
  and its `gke-gcloud-auth-plugin` component for `kubectl`.
- `kubectl`, to check the deployment and reach it.
- A NativeLink Enterprise license token. Both tiers need it to pull the chart,
  and tier `full` also pulls license-gated images with it.
- Room for the defaults in the region: 28 N2 vCPUs (three n2-standard-4
  system nodes and two n2-standard-8 workers, all in one zone) and 750 GB of
  local SSD (one 375 GB disk per worker). New projects can have lower limits,
  and hitting one fails partway through the apply. Check them with:

  ```sh
  gcloud compute regions describe "<region>" --flatten=quotas \
    --format="table(quotas.metric,quotas.limit,quotas.usage)" |
    grep -E '^(METRIC|CPUS|N2_CPUS|LOCAL_SSD_TOTAL_GB) '
  ```

The module turns on the APIs it needs if they're off: Kubernetes Engine
(`container`), IAM (`iam`), and in tier `full` Cloud Storage (`storage`) and
IAM Service Account Credentials (`iamcredentials`), which Workload Identity
mints tokens through. Compute Engine (`compute`) must already be on, because
the module reads zones and machine types from it while planning. Cloud DNS
(`dns`) must already be on if you set `dns_managed_zone`, and Cloud KMS if you
set `gcs_kms_key_name`.

## Usage

Simple usage is as follows. The
[examples](https://github.com/TraceMachina/terraform-google-nativelink/tree/main/examples)
folder has more.

```hcl
# The kubernetes and helm providers must point at the cluster the module
# creates, like the following. Both use the access token of whoever runs
# Terraform.
locals {
  project_id = "my-project"
  region     = "us-central1"
}

provider "google" {
  project = local.project_id
  region  = local.region
}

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

module "nativelink" {
  source  = "TraceMachina/nativelink/google"
  version = "~> 0.1"

  project_id               = local.project_id
  region                   = local.region
  tier                     = "mvp"
  api_allowed_cidrs        = var.api_allowed_cidrs
  nativelink_license_token = var.nativelink_license_token
}

variable "api_allowed_cidrs" {
  description = "Public CIDRs that may reach the cluster API: your IP as a /32, or your office or VPN egress range."
  type        = list(string)
}

variable "nativelink_license_token" {
  sensitive = true
}
```

To read the module's outputs from the shell, as the steps below do, export the
ones you need from your configuration too:

```hcl
output "kubeconfig_command" { value = module.nativelink.kubeconfig_command }
output "cas_endpoint_command" { value = module.nativelink.cas_endpoint_command }
output "bazel_flags" { value = module.nativelink.bazel_flags }
```

Then deploy. The first apply takes about 15 minutes:

```sh
export TF_VAR_nativelink_license_token="..."
# Your public IPv4 address, which https://ipinfo.io/ip also shows in a browser.
# Use your office or VPN egress range instead if you have one.
export TF_VAR_api_allowed_cidrs="[\"$(curl -4 -s https://ipinfo.io/ip)/32\"]"
terraform init
terraform apply
```

Check that everything came up:

```sh
$(terraform output -raw kubeconfig_command)
bash .terraform/modules/nativelink/scripts/verify-deployment.sh
```

The provider token above lasts an hour, which is enough for an apply. If a
long apply fails with `Unauthorized`, run `terraform apply` again.

## Point a build at it

The CAS load balancer is internal by default. From a machine in the VPC, or
one routed into it, `terraform output -raw cas_endpoint_command` prints a
command that returns its address. From anywhere else, forward the port through
the Kubernetes API:

```sh
kubectl -n nativelink port-forward svc/nativelink-cas 50051:50051
```

Then run a build against it:

```sh
bazel build //... \
  --remote_executor=grpc://localhost:50051 \
  --remote_cache=grpc://localhost:50051 \
  --remote_instance_name=main
```

`terraform output bazel_flags` prints the same flags with `CAS_HOST` in place
of the address. Workers run `worker_image`, `buildpack-deps:bookworm` unless you
set it, so replace it with an image that carries your toolchain.

To reach the CAS without a port-forward, set `cas_load_balancer = "public"`.
It still accepts only `api_allowed_cidrs`.

## Tiers

- **`mvp`:** the CAS and RBE scheduler, two build workers, and the CAS on a
  Persistent Disk volume.
- **`full`:** adds the Web UI, self-service API, BEP processing, Redis,
  Postgres and MongoDB, the worker provisioner, and GCS as the durable CAS.

For tier `full`, set `tier = "full"` and give the module a full CA bundle.
The chart's own bundle holds Amazon roots only, and GCS presents Google Trust
Services roots, so without it every write fails with `UnknownIssuer`:

```sh
curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt
```

```hcl
  tier           = "full"
  ca_bundle_file = "${path.root}/ca-certificates.crt"
```

Its `bazel_flags` also send build events (`--bes_backend`), link results in
the UI (`UI_HOST`, from `ui_endpoint_command`) and name the worker image each
action runs in (`container-image`).

To move an `mvp` install to `full`, make the changes above, then replace the Helm
release (`nativelink` is the module block's name in the Usage example):

```sh
terraform apply -replace=module.nativelink.helm_release.nativelink
```

A plain `terraform apply` fails with `PASSWORDS ERROR`: the chart's MongoDB
creates its password only on a first install, and moving to `full` adds it to a
release that already exists. The replace uninstalls the release and installs it
again, so builds stop for a few minutes, the CAS load balancer can get a new
address, and the `mvp` cache is lost. The cluster and its nodes stay.

The [examples](https://github.com/TraceMachina/terraform-google-nativelink/tree/main/examples)
show both tiers with explicit node sizes:
[`mvp`](https://github.com/TraceMachina/terraform-google-nativelink/tree/main/examples/mvp) and
[`full`](https://github.com/TraceMachina/terraform-google-nativelink/tree/main/examples/full).

## Good to know

**GCS access needs no keys.** In tier `full` the `nativelink` Kubernetes
service account is annotated with a Google service account that holds
`roles/storage.objectAdmin` on the one bucket, and the CAS, scheduler and all
workers run under it. NativeLink fetches its first token when it starts and,
if that fails, carries on anonymously, so the module waits a minute after the
IAM grants before installing the chart. A CAS log full of `Anonymous caller`
means the token fetch failed: fix the binding, then restart the CAS.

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
Worker CPU and memory sizes are derived from the machine type, and scratch
size from the local SSDs or, without them, the boot disk.

**Chart source and version.** To install a chart you've already pulled, set
`chart_source` to its directory or `.tgz`. The module is written against chart
**1.10.2** (NativeLink **v1.10.2**); `chart_version` selects another.

## Removing it

`terraform destroy` removes everything the module created, including the GCS
bucket and the cache in it. The APIs it turned on stay on. Set
`deletion_protection = true` on a cluster you mean to keep.

## Contributing

This repository is a read-only mirror, published from NativeLink's own source
tree on each release. Pull requests here can't be merged, since the next sync
would overwrite them. To report a problem or suggest a change, open an issue.

## License

Apache 2.0. See [LICENSE](https://github.com/TraceMachina/terraform-google-nativelink/blob/main/LICENSE).
The NativeLink Enterprise chart and images are licensed separately.
