# Terraform — Multi-Cluster Service Mesh Governance

Infrastructure-as-code root for the platform. Full operating guide:
[`docs/terraform-guide.md`](../docs/terraform-guide.md). Architecture decisions:
[`docs/adr/`](../docs/adr/).

## Quick start

```bash
cp terraform.tfvars.example terraform.tfvars   # then edit values
terraform init
terraform validate
terraform plan -out=tfplan                     # inspect!
terraform apply tfplan                         # explicit approval required
```

## What lives here

| File | Purpose |
|---|---|
| `versions.tf` | provider constraints (`google ~> 8.0`), backend stub |
| `provider.tf` | google provider configuration |
| `variables.tf` | inputs with validation — incl. `additional_clusters` (cannot shadow permanent clusters) |
| `locals.tf` | permanent clusters, merged cluster map, IP allocation plan, API list |
| `main.tf` | composition root (API enablement; module wiring lands per stage) |
| `outputs.tf` | planned-cluster preview and API outputs |
| `modules/` | networking (S3), gke (S4), fleet (S5), security (S6), service-mesh (S7), observability (S9) |

`terraform.tfvars` is gitignored — never commit real values or credentials.
