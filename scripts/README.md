# Platform scripts

All scripts are safe-by-default. Nothing here provisions anything without
explicit confirmation, and no script ever touches the project's pre-existing
`default` VPC.

| Script | Mutates GCP? | Purpose |
|---|---|---|
| `setup.sh` | **never** | Pre-flight: tooling, auth, active project (must match `terraform.tfvars`), billing, API readiness |
| `validate.sh` | **never** | Full local validation: fmt, validate, all Terraform tests (mocked provider), config-sync selector checks, YAML structure, script syntax |
| `deploy.sh` | **via reviewed Terraform apply only** | validate → plan → refuse destructive plans → typed project-ID + `apply` confirmations → apply |
| `destroy.sh` | **yes — double-confirmed** | destroy plan shown in full → typed project ID + `destroy` ×2 → apply. Production's deletion protection makes it fail by design until the flag is flipped in a reviewed change. Never deletes state |
| `bootstrap-backend.sh` | **yes — requires `--yes`** | One-time GCS state bucket (versioned, UBLA, PAP) + printed migration steps; decoupled from the state it stores |
| `sign-attest.sh` | attestations only | Stable-channel build→sign→attest→verify with the exact-version key and position-independent public-key-ID selection |
| `validate-config-sync.py` | **never** | Selector/scope governance for `config-sync/` (exit 1 on any violation) |

## Typical flows

```bash
scripts/setup.sh                 # before anything
scripts/validate.sh              # before every commit/PR
scripts/deploy.sh                # the ONLY routine way to change infrastructure
scripts/destroy.sh               # full teardown (learning cycles)
scripts/bootstrap-backend.sh --project cycleft-517515 --yes   # once, when adopting GCS state
```

CI/CD equivalents live in `.github/workflows/` (PRs plan-only; applies behind
a protected environment) — setup in `docs/ci-cd-setup.md`.
