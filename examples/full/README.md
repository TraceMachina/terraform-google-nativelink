# Full example: NativeLink on Google Kubernetes Engine

Tier `full`: everything in `mvp`, plus the Web UI, self-service API, BEP ETL,
Redis, Postgres and MongoDB, the worker provisioner, and GCS as the CAS backend,
reached through Workload Identity with no keys.

## Run it

```sh
cp terraform.tfvars.example terraform.tfvars   # set project_id, region and zones
curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt   # CA bundle for object storage
export TF_VAR_nativelink_license_token="..."
export TF_VAR_api_allowed_cidrs="[\"$(curl -4 -s https://ipinfo.io/ip)/32\"]"   # or set it in terraform.tfvars
terraform init
terraform apply
```

What you need before you start, and how to check the deployment afterwards,
are in the [module README](https://github.com/TraceMachina/terraform-google-nativelink#readme).
