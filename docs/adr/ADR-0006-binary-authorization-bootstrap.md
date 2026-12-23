# ADR-0006: Binary Authorization with a Phased Bootstrap

- Status: Accepted (2026-12-15)

## Context

The brief demands a *practical* image admission workflow — no fake attestors,
no pretend verification — and a bootstrap design that doesn't deadlock (a
policy that blocks all images would also block deploying the tooling needed to
create attestations).

## Design

Components (implemented Stage 6):

1. **Artifact Registry** repository `mesh-platform` (docker, us-central1) —
   the only image source the clusters should use.
2. **Attestor**: a real attestation chain — Cloud KMS asymmetric key pair +
   `google_binary_authorization_attestor` + note in Container Analysis. The
   private key lives **only in GitHub Actions** (as a WIF-protected secret
   reference to the KMS key, never exported); the public key is bound to the
   attestor.
3. **Policy**: `google_binary_authorization_policy` scoped to our three
   clusters, with:
   - `admissionWhitelistPatterns` for system images (GKE system components),
   - cluster-specific rules requiring one valid attestation from our attestor,
   - **global evaluation mode `REQUIRE_ATTESTATION`, but rollout in two
     phases** (below).

## Phased bootstrap (the anti-deadlock design)

| Phase | Policy state | What works |
|---|---|---|
| 0 (immediately after apply) | Default rule `ALWAYS_ALLOW` (dry-run style); system whitelist present | Platform deploys freely; CI pipeline (Stage 11) is set up and produces the first signed+attested image |
| 1 (once CI attestation demonstrably works) | Default rule switches to `REQUIRE_ATTESTATION` (enforce) | Only attested images deploy; unattested images rejected with an audit-log reason |

The phase transition is one Terraform variable (`binary_authz_enforce =
true`) flipped after CI evidence exists — an explicit, documented decision
point, not a hidden default. Enforcement state is visible via
`gcloud container binauthz policy export`.

## Deployment path for an image (documented, then automated in CI)

build (Cloud Build/GH Actions) → push to Artifact Registry → **sign** the
digest with the KMS private key → **create attestation** (occurrence on the
note) → deploy (Config Sync or kubectl) → Binary Authorization checks the
attestation at admission → pod admitted only if valid.

## Rejected approaches

- Platform policies only (org-level, more org-governance oriented; we use the
  project policy for direct Terraform control).
- "Attestor" with no signing key or a public no-op verifier — explicitly
  forbidden by the brief.
- Enforce-on-apply with no bootstrap — would block the platform's own
  workloads (deadlock).

## Consequences

- Demo manifests must reference images by **digest** once enforcement starts
  (tags are mutable; attestations bind to digests).
- Any image outside Artifact Registry (e.g. public `istio` images) is handled
  by the system whitelist or explicit exemptImages entries — kept minimal and
  listed in security.md.
- Enforcement toggle changes are Terraform-reviewed changes — governance in
  practice.
