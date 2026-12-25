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
└── modules/
    ├── networking/           # VPC, subnets, secondary ranges, NAT, firewall
    ├── gke/                  # cluster and node-pool provisioning
    ├── fleet/                # Fleet membership and governance
    ├── security/             # Artifact Registry, KMS, Binary Authorization
    ├── service-mesh/         # managed Cloud Service Mesh configuration
    └── observability/        # dashboards, alerts, log retention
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
  Pull-request workflows run static validation (formatting, tests, Config Sync
checks) without GCP credentials. Authenticated Terraform planning remains
gated until a remote backend and WIF are configured. Deployment is manual
and approval-gated.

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

### Phase 2 (available): GCS backend bootstrap

The script `scripts/bootstrap-backend.sh` creates a versioned, access-
controlled GCS bucket for Terraform state. It is a **separate, billable GCP
operation** — running it creates a real bucket and requires explicit
approval. The script refuses to run without the `--yes` flag.

**Prerequisites**: `gcloud` authenticated with Owner (or equivalent storage
admin) on the target project.

**Invocation**:

```bash
PROJECT_ID="your-gcp-project-id"
STATE_BUCKET="${PROJECT_ID}-tfstate"

scripts/bootstrap-backend.sh --project "$PROJECT_ID" --yes
```

**What the script does**:
1. Creates `gs://<PROJECT_ID>-tfstate` with uniform bucket-level access and
   public-access prevention.
2. Enables object versioning.
3. Prints the follow-up steps (below).

**What it does NOT do**: modify IAM, enable APIs, or touch Terraform state.
State migration is a separate, reviewed operation — back up the local state
file before proceeding.

**After the script completes** (manual, reviewed steps):

1. **Back up local state securely outside the repository** (restrictive
   permissions; the state file contains resource metadata and must never be
   committed):

   ```bash
   cp terraform/terraform.tfstate /secure-off-repo-location/terraform.tfstate.pre-migration
   chmod 600 /secure-off-repo-location/terraform.tfstate.pre-migration
   ```

2. **Edit `terraform/versions.tf`**: uncomment the backend block, leaving the
   bucket name to be supplied at init time (do not hardcode it in HCL):

   ```hcl
   backend "gcs" {
     prefix = "mesh-governance/terraform"
   }
   ```

3. **Migrate state** — keep this interactive so Terraform can ask for
   confirmation if the bucket is not empty:

   ```bash
   cd terraform
   terraform init \
     -migrate-state \
     -backend-config="bucket=${STATE_BUCKET}"
   ```

   Use the `STATE_BUCKET` value defined in the Invocation section above.
   Do not use `-force-copy` unless you have reviewed the destination bucket
   and are certain no state exists there.

4. **Review the post-migration plan** for unexpected changes:

   ```bash
   terraform plan
   ```

   Expected: **0 to add, 0 to destroy**. The only previously observed
   difference was etag-only drift on the two `google_monitoring_dashboard`
   resources (the Monitoring API re-tags dashboards on access) — harmless,
   no apply needed. **Do not run `terraform apply` automatically**; review
   any diff manually before acting.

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
