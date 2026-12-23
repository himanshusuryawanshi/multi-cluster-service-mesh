# CI/CD Setup — GitHub Actions with Workload Identity Federation

This platform's CI/CD is **keyless**: GitHub Actions OIDC tokens federate into
GCP through Workload Identity Federation. No service-account JSON keys exist
anywhere. Two identities are used (created by Terraform when `github_wif` is
enabled):

| Identity | Purpose | Complete composite identity (`attribute.ci_identity`) |
|---|---|---|
| `terraform-executor` (plan binding) | plan job of `terraform-validate.yml` | `<repo_id>\|<org>/<repo>/.github/workflows/terraform-validate.yml@refs/heads/main\|push\|` |
| `terraform-executor` (apply binding) | `terraform-apply.yml` | `<repo_id>\|<org>/<repo>/.github/workflows/terraform-apply.yml@refs/heads/main\|workflow_dispatch\|gcp-platform` |
| `ci-image-signer` | `release-sign.yml` | `<repo_id>\|<org>/<repo>/.github/workflows/release-sign.yml@refs/heads/main\|workflow_dispatch\|` |

### Why a composite attribute (and how it is evaluated)

Google's "by attribute" principal identifier is a **single**
`attribute.NAME/VALUE` pair — multiple attribute pairs chained in one
principalSet are NOT an AND condition (independent members in a binding are
alternatives). Conjunctive trust therefore uses ONE **composite mapped
attribute**, `attribute.ci_identity`, defined in the provider mapping as CEL:

```
assertion.repository_id + "|" + assertion.workflow_ref + "|" +
assertion.event_name + "|" + (has(assertion.environment) ? assertion.environment : '')
```

The delimiter `|` cannot occur in any component. GitHub's `environment` claim
is optional and is handled with CEL **presence testing** (`has()`): absent →
empty segment. If any *required* claim is missing, the CEL expression fails,
`ci_identity` is unset, and the credential matches **no** binding (fail
closed). A present-but-null environment claim also fails closed (string
concatenation with null errors in CEL) — no unintended identity is possible.
A credential matches a binding only when its ENTIRE composite is equal —
any different workflow, ref, event, environment, or repository produces a
different composite and is rejected. The provider-level condition
additionally requires the exact repository name AND numeric repository and
owner IDs.

Principal identifiers use the **project NUMBER** (not project ID), per
Google's documented format:

```
principalSet://iam.googleapis.com/projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/github-actions/attribute.ci_identity/<percent-encoded composite>
```

(`/` → `%2F`, `|` → `%7C`, `@` → `%40`.)

The matching semantics over representative OIDC claim fixtures are tested by
`scripts/test-wif-matching.py` (15 fixtures: 3 positive identities, 12
rejections including partial-attribute and ID-mismatch cases) —
configuration semantics, not live-token evidence.

### `workflow_ref` vs `job_workflow_ref` (distinct claims — do not mix)

- **`workflow_ref`** identifies the workflow FILE executing the job
  (`<org>/<repo>/.github/workflows/<file>@<ref>`) — the correct claim for
  **directly invoked** workflows, which is all this platform uses.
- **`job_workflow_ref`** identifies a job's position within a **reusable
  workflow** call chain. This platform has no reusable workflows, so
  `job_workflow_ref` is deliberately **not mapped and not trusted** — trusting
  it here would have authorized the wrong identity surface.
- All three authed bindings chain `workflow_ref` + `event_name` (and
  `environment` for apply) in the principalSet = AND semantics:
  pull-request runs (`refs/pull/*`, `event_name: pull_request`), other
  workflows on main, and dispatches from non-main branches never match.
  Abuse would require modifying the named workflow file — a reviewed-change
  vector. Each workflow also guards its authed job with
  `if: github.ref == 'refs/heads/main'`, and `id-token: write` is granted
  ONLY to the authenticated jobs.

The matching semantics over representative OIDC claim fixtures are tested by
`scripts/test-wif-matching.py` (11 fixtures: 3 positive, 8 rejections) —
configuration semantics, not live-token evidence.

### One-time real-token inspection (required after WIF is enabled)

GitHub's documented claim shapes can drift; verify with the FIRST real run
before trusting the encoded bindings end-to-end:

1. Add a temporary debug step to the failing workflow that decodes the OIDC
   JWT payload locally in the runner and prints **only selected claim names
   and their values** (`workflow_ref`, `event_name`, `repository_id`,
   `repository_owner_id`, `environment`) — **never print the complete token
   or credential to workflow logs**.
2. If the observed `workflow_ref` format differs from the encoded binding
   value, adjust the one-line binding in `modules/security/main.tf` and
   re-apply.
3. Remove the debug step.

## One-time setup (after the GitHub repository exists)

### 1. Collect the repository identity (Settings → General, or the API)

```bash
gh api repos/<org>/<repo> --jq '{name: .name, id: .id, owner_id: .owner.id}'
```

### 2. Enable WIF in Terraform (reviewed change)

```hcl
# terraform.tfvars (REAL values — names AND numeric IDs; never placeholders)
github_wif = {
  enabled              = true
  github_organization  = "<your-github-org>"
  github_repository    = "<your-repo-name>"
  github_owner_id      = "<numeric owner id>"
  github_repository_id = "<numeric repo id>"
}
```

Apply (via `scripts/deploy.sh`). This creates the WIF pool (`github-actions`),
the OIDC provider (condition: repository name **and** numeric IDs), the two
service accounts, and the `job_workflow_ref`-scoped impersonation bindings.

### 2. Capture the provider resource name

```bash
terraform -chdir=terraform output github_wif_state
# WIF_PROVIDER = <pool.name>/providers/github-oidc  (full path from this output)
```

### 3. Configure repository variables (Settings → Secrets and variables → Actions → Variables)

| Variable | Example |
|---|---|
| `GCP_PROJECT` | `cycleft-517515` |
| `GCP_REGION` | `us-central1` |
| `WIF_PROVIDER` | `projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/github-actions/providers/github-oidc` |
| `DEPLOY_SA` | `terraform-executor@cycleft-517515.iam.gserviceaccount.com` |
| `CI_SIGNER_SA` | `ci-image-signer@cycleft-517515.iam.gserviceaccount.com` |

No secrets — WIF needs none.

### 3b. Verify the OIDC claim shapes (one-time, honest caveat)

The `job_workflow_ref` trust condition encodes GitHub's documented claim
format (`<org>/<repo>/.github/workflows/<file>@<ref>`). If the first run of a
workflow fails authentication, print the actual token claims once (temporary
debug step: decode `${{ github.token }}`-independent
`ACTIONS_ID_TOKEN_REQUEST_TOKEN` JWT) and align the binding's encoded value —
the Terraform binding is a one-line fix.

### 4. Configure the approval gate (this cannot live in code)

Settings → Environments → create **`gcp-platform`** → check
"Required reviewers" → add yourself. The `terraform-apply.yml` job targets
this environment, so every apply pauses for your approval in the Actions UI.

### 5. First release

```bash
# Build/sign/attest/push (workflow_dispatch):
gh workflow run release-sign -f app=backend -f tag=<sha>-<run> -f build_context=kubernetes/apps/backend

# Then point the Config Sync manifests at the attested digest the workflow
# prints (digest references — Binary Authorization Phase 1 readiness).
```

## Workflow inventory

| Workflow | Trigger | Auth | Behavior |
|---|---|---|---|
| `terraform-validate.yml` | PR / push main | WIF (plan job) | fmt, validate, all module+root tests (mocked), config-sync + YAML checks; **plan only** — posted as artifact + summary |
| `terraform-apply.yml` | manual (`workflow_dispatch`) | WIF as `terraform-executor` | runs in the protected `gcp-platform` environment (human approval); re-plans, **refuses destructive plans**, applies |
| `release-sign.yml` | manual | WIF as `ci-image-signer` | build → push (immutable tags) → sign (`kms asymmetric-sign --version`) → attest (`attestations create --validate`) → prints the digest |

## Trust boundaries

- The WIF provider's `attribute_condition` rejects tokens from any other repository.
- The executor identity federates **only from `refs/heads/main`** — PRs cannot apply.
- The apply workflow aborts on any destructive plan; teardown is manual
  (`scripts/destroy.sh`) by design.
- The signer's IAM is narrowly scoped (repository/key/note/attestor-level
  bindings + the 4-permission custom occurrence role) — see
  `modules/security/README.md`.

## Least-privilege hardening path (for the executor)

`roles/owner` on `terraform-executor` is a deliberate single-maintainer
trade-off. The hardened replacement set (documented, not implemented):

`roles/compute.networkAdmin`, `roles/compute.instanceAdmin.v1`,
`roles/container.admin`, `roles/gkehub.admin`, `roles/artifactregistry.admin`,
`roles/cloudkms.admin`, `roles/binaryauthorization.policyEditor`,
`roles/monitoring.admin`, `roles/logging.admin`,
`roles/iam.serviceAccountAdmin` + `iam.serviceAccountUser`,
`roles/resourcemanager.projectIamAdmin`, `roles/storage.admin`.
