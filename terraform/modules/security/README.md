# security

Supply-chain security: Artifact Registry, a **real** KMS-backed Binary
Authorization attestor, the phased admission policy, and least-privilege IAM.

## Components

| Resource | Purpose |
|---|---|
| `google_artifact_registry_repository` | Docker repo, **immutable tags** (attestations bind to digests), cleanup keeps 20 recent versions |
| `google_kms_key_ring` + `google_kms_crypto_key` | `EC_SIGN_P256_SHA256` signing key; `prevent_destroy` — deleting it would orphan historical attestations; private material never leaves KMS |
| `google_container_analysis_note` + `google_binary_authorization_attestor` | Attestation note + attestor whose public key is the KMS key's public half (fetched via data source) |
| `google_binary_authorization_policy` | Project policy: Google system images allowed (`global_policy_evaluation_mode = ENABLE`); default rule per the bootstrap phase |
| `google_project_iam_member.registry_reader` | Node SAs: `roles/artifactregistry.reader` only |
| `google_service_account.ci_signer` + 4 **resource-scoped** bindings | Keyless CI principal: `artifactregistry.writer` **on the repository**, `cloudkms.signerVerifier` **on the signing key**, `containeranalysis.notes.attacher` **on the note**, `binaryauthorization.attestorsVerifier` **on the attestor** — no project-level grants |
| `google_project_iam_custom_role.binauthzAttestationCreator` + binding | CI principal, project scope (occurrences have no narrower scope): exactly `occurrences.create`, `occurrences.get`, `occurrences.list`. Google documents `containeranalysis.occurrences.editor` on the attestation project for this step, but that predefined role also grants `delete`/`update` — never needed here, hence the custom role |

## Phased bootstrap (ADR-0006)

| Phase | `binary_authz_enforce` | Default rule | Meaning |
|---|---|---|---|
| 0 (current) | `false` | `ALWAYS_ALLOW` | Policy + attestor exist and are wired into every cluster; platform deploys freely while CI proves the attestation flow |
| 1 | `true` | `REQUIRE_ATTESTATION` | Only images with a valid attestation from our attestor are admitted |

Cluster side: the gke module sets
`binary_authorization { evaluation_mode = PROJECT_SINGLETON_POLICY_ENFORCE }`
on every cluster, so flipping the variable changes behavior with no other
edits. Verify anytime: `gcloud container binauthz policy export`.

## Build → sign → attest → deploy workflow

**Use the script**: [`scripts/sign-attest.sh`](../../../scripts/sign-attest.sh) implements
the full workflow with the flags verified against gcloud 567.0.0 and
position-independent public-key-ID selection (correct with one OR multiple
retained keys). Reference commands:

```bash
REGISTRY="<region>-docker.pkg.dev/<project>/<repo>"   # terraform output registry_url
KEY="<kms key id>"                                    # terraform output signing_key
VERSION=$(terraform output signing_key_version)       # EXPLICIT version — asymmetric keys have no primary

# 1. Build + push (tags are immutable — collect the digest)
docker build -t $REGISTRY/app:1.0.0 . && docker push $REGISTRY/app:1.0.0
DIGEST=$(docker inspect --format='{{index .RepoDigests 0}}' $REGISTRY/app:1.0.0)
IMAGE=".../app@${DIGEST}"

# 2. Signature payload (GA)
gcloud container binauthz create-signature-payload --artifact-url=$IMAGE > payload.json

# 3. Sign — flag is --version (NOT --key-version); version EXPLICIT (GA)
gcloud kms asymmetric-sign \
  --location=us-central1 --keyring=mesh-attestors --key=mesh-image-signer \
  --version=$VERSION \
  --digest-algorithm=sha256 --input-file=payload.json --signature-file=signature.sig

# 4. public-key-id: the ID of the EXACT version that signed — fetch that
#    version's PEM from KMS and match it against the attestor's publicKeys
#    list (never publicKeys[0]: during rotation multiple keys are retained).
SIGNING_PEM=$(gcloud kms keys versions describe $VERSION \
  --key=mesh-image-signer --keyring=mesh-attestors --location=us-central1 \
  --project=<project> --format='value(publicKey.pem)')
#   -> match SIGNING_PEM against `gcloud container binauthz attestors describe
#      mesh-platform-attestor --format=json` publicKeys[].pkixPublicKey.publicKeyPem
#      (the script automates this; IDs have the form ni:///sha-256;<b64url>)

# 5. Create the attestation (GA; needs occurrences.create + notes.attachOccurrence)
gcloud container binauthz attestations create \
  --project=<project> --attestor=projects/<project>/attestors/mesh-platform-attestor \
  --artifact-url=$IMAGE \
  --signature-file=signature.sig \
  --public-key-id=$PUBLIC_KEY_ID \
  --validate

# 6. Verify the attestation exists (occurrences.list; GA)
gcloud container binauthz attestations list \
  --project=<project> --attestor=projects/<project>/attestors/mesh-platform-attestor \
  --artifact-url=$IMAGE

# 7. Deploy — admission checks the attestation (Phase 1); always reference
#    the image BY DIGEST
```

(The beta-only `attestations sign-and-create` combines steps 3–5 and is
documented by Google, but this workflow deliberately uses only stable-channel
commands.)

Stage 11 automates this in GitHub Actions using the keyless `ci-image-signer`
SA via Workload Identity Federation.

## CI signer permission audit (verified against live IAM role definitions + current Google docs)

Google's attestation instructions ("Create attestations") require exactly:
`roles/containeranalysis.notes.attacher` on the note **and**
`roles/containeranalysis.occurrences.editor` on the attestation project,
because `gcloud container binauthz attestations (sign-and-)create` POSTs to
`containeranalysis.googleapis.com/v1/projects/<p>/occurrences/`
(CreateOccurrence). `notes.attachOccurrence` alone does **not** replace
occurrence creation — both are needed.

| Workflow step | Binding (scope) | Permissions that make it work |
|---|---|---|
| Push | `artifactregistry.writer` → repository | `artifactregistry.repositories.uploadArtifacts` |
| Sign | `cloudkms.signerVerifier` → crypto key | `cloudkms.cryptoKeyVersions.useToSign`, `.viewPublicKey` |
| Attach | `containeranalysis.notes.attacher` → note | `containeranalysis.notes.attachOccurrence`, `notes.get` |
| Create occurrence | custom `binauthzAttestationCreator` → project | `occurrences.create`, `occurrences.update`, `occurrences.get`, `occurrences.list` — the four permissions from Google's documented attestation-creation set, minus `delete` (never performed) |
| Attestor access | `binaryauthorization.attestorsVerifier` → attestor | `binaryauthorization.attestors.get` (reads attestor incl. public key), `.verifyImageAttested` |

The predefined `occurrences.editor` role grants the full occurrences CRUD
(`create/delete/get/list/update` + resourcemanager reads) — the custom role
drops only `delete`. (No runtime integration test has been run against this
identity yet — nothing is provisioned — so the role intentionally follows
Google's documented permission set rather than a guessed minimal subset.
After Stage 11 exercises the real pipeline, narrowing can be re-evaluated
with actual evidence.)

### Signing commands and release channels (verified against gcloud 567.0.0)

| Command | Channel |
|---|---|
| `gcloud container binauthz create-signature-payload` | **GA** |
| `gcloud kms asymmetric-sign --key-version=…` | **GA** (explicit version — asymmetric keys have no primary) |
| `gcloud container binauthz attestations create` | **GA** |
| `gcloud container binauthz attestations list` | **GA** |
| `gcloud container binauthz attestations sign-and-create` | **beta only** — the workflow deliberately avoids it |

## KMS key lifecycle

**Asymmetric keys have NO primary version** — every signing operation must
specify the version explicitly (`--key-version` on asymmetric-sign). This
module therefore takes:

- `attestor_signing_key_version` — the explicit version CI signs with
  (output `signing_key_version`; CI commands must use it).
- `retained_signing_key_versions` — versions whose **public keys** stay bound
  to the attestor (one `pkix_public_key` block per version, fetched via
  per-version data sources with an explicit `version` argument).

Validation enforces that the signing version is always among the retained
versions (otherwise new attestations could never verify).

### Safe rotation sequence

1. **Create new key version**:
   `gcloud kms keys versions create --key=mesh-image-signer --keyring=mesh-attestors --location=us-central1 --project=<project>`
   (note the new version number, e.g. 2; asymmetric versions do NOT become
   "primary" — there is no such concept for asymmetric keys).
2. **Add the new public key while retaining the old one**:
   `retained_signing_key_versions = [1, 2]` — the attestor now holds both
   `pkix_public_key` blocks.
3. **Apply the attestor update** (reviewed plan).
4. **Switch signing to the new version**: `attestor_signing_key_version = 2`.
5. **Re-attest deployed and rollback image digests** with the new version
   (attestations signed by v1 still verify — v1's public key remains bound).
6. **Verify new attestations**:
   `gcloud container binauthz attestations list --attestor=... --artifact-url=<digest>`.
7. **Remove the old public key only when no deployable image needs it**:
   `retained_signing_key_versions = [2]` — a separate reviewed change; old
   attestations for already-running pods are unaffected (admission evaluates
   only at pod creation), but any old-signed image would stop deploying.
8. **Retire the old KMS version afterward**, subject to retention
   requirements: `gcloud kms keys versions destroy` (scheduled, reversible
   until finalization).

- **prevent_destroy boundary**: the Terraform `lifecycle` block stops
  `terraform destroy` from deleting the `google_kms_crypto_key` *resource*. It
  does NOT protect against deleting the key via console/gcloud, destroying
  individual key *versions*, or project deletion. Any Terraform-side deletion
  first requires removing `prevent_destroy` in a reviewed change.

## Image tagging and deployment conventions (Stage 10/11 contract)

- Tags are **immutable** (plan-verified: `docker_config.immutable_tags = true`).
- CI must tag with **unique, non-reusable** identifiers: `<git-sha>-<build-run>`
  (a re-push of the same tag fails, by design).
- Deployment manifests must reference images **by digest**
  (`<registry>/app@sha256:...`) — attestations bind to digests, and digest
  references make admission deterministic. Stage 11's pipeline enforces this;
  Stage 10's demo manifests follow it.

## Notes

- The policy is project-wide (project hosts only this platform's clusters);
  per-cluster `cluster_admission_rules` are an available tightening, not used.
- `global_policy_evaluation_mode = ENABLE` covers GKE/Cloud Service Mesh
  system images — the only non-attested images permitted.
- The CI signer SA has **no keys**; it is inert until Stage 11 binds WIF.

## Tests

`terraform test` (mocked): phase-0 vs phase-1 evaluation mode, registry URL
format, attestor wiring.
