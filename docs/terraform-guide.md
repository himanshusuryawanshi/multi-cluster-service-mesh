# Terraform Guide

How the Terraform in this repository is structured, how to operate it safely,
and how state is managed.

## Layout

```
terraform/
├── versions.tf               # provider constraints (google ~> 8.0), backend stub
├── provider.tf               # google provider, project/region/zone
├── variables.tf              # inputs + validation (project, authorized networks, additional_clusters)
├── locals.tf                 # permanent clusters, merged cluster map, IP allocation, API list
├── main.tf                   # composition root: APIs now; module wiring per stage
├── outputs.tf                # planned clusters preview, enabled APIs
├── terraform.tfvars          # real values — gitignored, never commit
├── terraform.tfvars.example  # tracked template
└── modules/                  # implemented stage by stage
    ├── networking/           # Stage 3
    ├── gke/                  # Stage 4
    ├── fleet/                # Stage 5
    ├── security/             # Stage 6
    ├── service-mesh/         # Stage 7
    └── observability/        # Stage 9
```

## Operating workflow

```bash
cd terraform
terraform fmt -recursive       # format
terraform init                 # install providers (also after version changes)
terraform validate             # syntax/type checks
terraform plan -out=tfplan     # ALWAYS inspect the plan
terraform apply tfplan         # only after you have reviewed and approved
```

- `terraform.tfvars` is gitignored. Commit only `terraform.tfvars.example`.
- Every apply is a deliberate, human-approved action. The GitHub Actions
  workflow (Stage 11) enforces plan-on-PR and manual-approval apply.

## Cluster lifecycle model

- `development`, `staging`, `production` are defined in `locals.tf` and can
  never be replaced by additional-cluster configuration (variable validation
  rejects those names).
- Additional clusters come from the `additional_clusters` variable. **Add** an
  entry → next `apply` creates cluster, network allocation, fleet membership,
  mesh enrollment. **Remove** an entry → next `apply` destroys exactly that
  cluster (see the safe removal procedure in
  the teardown safety notes in `scripts/destroy.sh` and the README cleanup section).
- Production has `deletion_protection = true`: a `terraform destroy` that
  would delete it fails unless the flag is explicitly set to `false` in a
  reviewed change.

## State management

### Phase 1 (current): local state

`terraform.tfstate` stays on this machine, gitignored. Acceptable for a single
developer; it means state is not shareable and can be lost.

### Phase 2 (documented bootstrap): GCS backend

Run **once**, before switching backends (deliberately decoupled to avoid the
circular dependency of defining the state bucket inside the state):

```bash
# 1. Create a versioned, access-controlled bucket (script arrives in Stage 11):
gcloud storage buckets create gs://cycleft-517515-tfstate \
  --location=us-central1 \
  --uniform-bucket-level-access \
  --public-access-prevention

gcloud storage buckets update gs://cycleft-517515-tfstate --versioning

# 2. Uncomment the backend "gcs" block in terraform/versions.tf,
#    set bucket = "cycleft-517515-tfstate"

# 3. Migrate state:
terraform init -migrate-state
```

Terraform authenticates to GCS with your `gcloud` ADC credentials — no keys
involved. State may contain non-secret resource metadata but never contains
the kinds of credentials this platform uses (none are created; CI uses WIF).

## Provider version policy (ADR-0008)

- `hashicorp/google ~> 8.0` (latest major at pinning time: 8.12.0).
- `google-beta` is not configured. Re-introduce only for a specific beta-only
  feature, with the reason recorded in the relevant ADR/stage report.
- `terraform.required_version >= 1.9`.
- The lock file `.terraform.lock.hcl` **is** committed: it pins exact provider
  versions for reproducible runs across machines and CI.

## Conventions

- Every resource gets a `description` where the schema allows it.
- Labels: `managed-by=terraform`, `project=mesh-governance`,
  `environment=<cluster environment>`.
- IPs are never hardcoded in modules — they flow from `locals.tf`
  (single source, documented in [networking.md](./networking.md)).
