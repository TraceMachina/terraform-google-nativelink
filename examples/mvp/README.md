# MVP example: NativeLink on Google Kubernetes Engine

Tier `mvp`: the CAS and RBE scheduler on the system node and two build workers,
one per worker node, in one zone, with the CAS on a pd-balanced persistent disk.
Every image this tier runs is public. The license token is still needed to pull
the chart.

## Run it

```sh
cp terraform.tfvars.example terraform.tfvars   # set project_id and region
export TF_VAR_nativelink_license_token="..."
export TF_VAR_api_allowed_cidrs="[\"$(curl -4 -s https://ipinfo.io/ip)/32\"]"   # or set it in terraform.tfvars
terraform init
terraform apply
```

What you need before you start, and how to check the deployment afterwards,
are in the [module README](https://github.com/TraceMachina/terraform-google-nativelink#readme).
