# ADR-0008: Terraform State and Provider Versions

- Status: Accepted (2026-12-15)

## Provider versions

Stage 0 audit found `google ~> 6.0` (resolving to 6.50.0). A registry query at
Stage 2 confirmed the current major is **8.x (8.12.0)** — the initial Stage 1
assumption of 7.x was corrected before implementation. Decision:

- **`google` provider: `~> 8.0`** (tracks 8.x without major jumps).
- **`google-beta` removed.** Re-added only if a specific Stage 3–9 resource
  requires a beta field; if so, the reason is documented in that stage's
  report and both providers are version-aligned.
- `random` kept (suffix-safe naming if needed); `time` dropped unless a stage
  actually uses it (avoid dead dependencies).
- `terraform` required version: `>= 1.9` (needed for modern `for_each` +
  precondition patterns; installed CLI is 1.15.2).

## State backend

- **Phase 1 (now): local state.** Single developer, learning project;
  `terraform.tfstate*` is gitignored (verified Stage 0).
- **Phase 2 (documented, not built yet): GCS backend** with versioning and
  uniform bucket-level access. Implemented as a *separate* bootstrap script
  (`scripts/bootstrap-backend.sh`, Stage 11) that creates the bucket first,
  then you flip the `backend "gcs"` block and run `terraform init -migrate-state`.
  The bootstrap is deliberately decoupled to avoid the circular dependency
  (backend bucket defined in the state it would store).

## Hygiene rules enforced from Stage 2

- `terraform.tfvars` stays untracked; `terraform.tfvars.example` is the tracked
  template.
- No service-account keys, tokens, or secrets in any `.tf` file or script;
  CI uses Workload Identity Federation (Stage 11).
- Every resource gets `description`, consistent labels
  (`project`, `environment`, `managed-by = terraform`), and deletion-protection
  enabled on production (`deletion_protection` variable, default true, with
  the destroy workflow documenting the explicit override).
