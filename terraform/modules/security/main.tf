# =============================================================================
# Security module: Artifact Registry, a REAL KMS-backed Binary Authorization
# attestor (no simulated verification), the phased admission policy
# (ADR-0006), and least-privilege IAM for node SAs and the keyless CI signer.
# =============================================================================

# --- Artifact Registry ----------------------------------------------------------

resource "google_artifact_registry_repository" "platform" {
  project       = var.project_id
  location      = var.region
  repository_id = var.repository_id
  description   = "Docker images for the multi-cluster mesh platform. Only attested images are admitted once Binary Authorization enforcement is enabled."
  format        = "DOCKER"
  # Attestations bind to image DIGESTS; immutable tags prevent a tag from
  # being moved to unattested content after admission.
  docker_config {
    immutable_tags = true
  }

}

# --- KMS: the image-signing key (the private key never leaves Cloud KMS) -------

resource "google_kms_key_ring" "attestor" {
  project  = var.project_id
  name     = var.key_ring_name
  location = var.region

}

resource "google_kms_crypto_key" "signer" {
  name     = var.signing_key_name
  key_ring = google_kms_key_ring.attestor.id
  purpose  = "ASYMMETRIC_SIGN"

  version_template {
    algorithm = "EC_SIGN_P256_SHA256"
  }

  # Deleting the key would make every historical attestation unverifiable.
  lifecycle {
    prevent_destroy = true
  }
}

# Fetch the public half of every RETAINED key version to bind into the
# attestor. Asymmetric keys have no primary version; each version is selected
# EXPLICITLY via the data source's `version` argument.
data "google_kms_crypto_key_version" "signer" {
  for_each = { for v in var.retained_signing_key_versions : tostring(v) => v }

  crypto_key = google_kms_crypto_key.signer.id
  version    = each.value
}

# --- Attestor: Container Analysis note + Binary Authorization attestor ----------

resource "google_container_analysis_note" "attestation" {
  project = var.project_id
  name    = "${var.attestor_name}-note"

  attestation_authority {
    hint {
      human_readable_name = "Mesh platform image attestation (KMS-signed)"
    }
  }

}

resource "google_binary_authorization_attestor" "attestor" {
  project = var.project_id
  name    = var.attestor_name

  attestation_authority_note {
    # Provider 8.x: reference the note rather than naming it inline.
    note_reference = google_container_analysis_note.attestation.name

    # One public key per RETAINED version — rotation overlap keeps old and new
    # keys simultaneously so attestations signed by either verify at admission.
    dynamic "public_keys" {
      for_each = data.google_kms_crypto_key_version.signer
      content {
        pkix_public_key {
          # public_key is a list of {algorithm, pem} objects (provider schema).
          public_key_pem      = try(public_keys.value.public_key[0].pem, "")
          signature_algorithm = "ECDSA_P256_SHA256"
        }
      }
    }
  }

}

# --- Admission policy: PHASED BOOTSTRAP (ADR-0006) ------------------------------
# global_policy_evaluation_mode = ENABLE lets Google-provided system images
# (GKE/Cloud Service Mesh components) run without attestations. Platform
# images must come through the default rule below.

resource "google_binary_authorization_policy" "policy" {
  project                       = var.project_id
  global_policy_evaluation_mode = "ENABLE"

  # Phase 0: ALWAYS_ALLOW (enforcement wired, zero workload impact).
  # Phase 1 (binary_authz_enforce = true): only attested images admitted.
  # Provider contract: require_attestations_by must be EMPTY unless
  # evaluation_mode is REQUIRE_ATTESTATION — hence the conditional.
  default_admission_rule {
    evaluation_mode  = var.binary_authz_enforce ? "REQUIRE_ATTESTATION" : "ALWAYS_ALLOW"
    enforcement_mode = "ENFORCED_BLOCK_AND_AUDIT_LOG"
    # Full attestor resource path is required here (short names are rejected).
    require_attestations_by = var.binary_authz_enforce ? ["projects/${var.project_id}/attestors/${var.attestor_name}"] : []
  }

}

# --- IAM: least privilege -------------------------------------------------------

# Node service accounts may pull (read) from the registry only. Keyed by
# cluster name (known at plan time) because SA emails resolve after apply.
resource "google_project_iam_member" "registry_reader" {
  for_each = var.node_service_accounts

  project = var.project_id
  role    = "roles/artifactregistry.reader"
  member  = "serviceAccount:${each.value}"
}

# Keyless CI principal (Stage 11 binds GitHub WIF to this SA — never export
# keys for it). Exactly the permissions the build/sign/attest/push flow needs:
resource "google_service_account" "ci_signer" {
  project      = var.project_id
  account_id   = "ci-image-signer"
  display_name = "CI image builder/signer (keyless; WIF only)"
}

# CI signer bindings are scoped to the EXACT resources the workflow touches —
# not the project. Each binding maps to one step of build → push → sign →
# attest:
#   push      -> roles/artifactregistry.writer      on the repository
#   sign      -> roles/cloudkms.signerVerifier      on the signing key
#   attest    -> roles/containeranalysis.notes.attacher on the attestation note
#   (verify)  -> roles/binaryauthorization.attestorsVerifier on the attestor
resource "google_artifact_registry_repository_iam_member" "ci_writer" {
  project    = var.project_id
  location   = var.region
  repository = google_artifact_registry_repository.platform.name
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.ci_signer.email}"
}

resource "google_kms_crypto_key_iam_member" "ci_signer" {
  crypto_key_id = google_kms_crypto_key.signer.id
  role          = "roles/cloudkms.signerVerifier"
  member        = "serviceAccount:${google_service_account.ci_signer.email}"
}

resource "google_container_analysis_note_iam_member" "ci_attacher" {
  project = var.project_id
  note    = google_container_analysis_note.attestation.name
  role    = "roles/containeranalysis.notes.attacher"
  member  = "serviceAccount:${google_service_account.ci_signer.email}"
}

resource "google_binary_authorization_attestor_iam_member" "ci_verifier" {
  project  = var.project_id
  attestor = google_binary_authorization_attestor.attestor.name
  role     = "roles/binaryauthorization.attestorsVerifier"
  member   = "serviceAccount:${google_service_account.ci_signer.email}"
}

# --- Occurrence creation (Part A) ------------------------------------------------
# Google's attestation instructions require occurrences.editor on the
# attestation project, because `gcloud container binauthz attestations
# (sign-and-)create` POSTs to containeranalysis .../occurrences/ (CreateOccurrence)
# and verification lists occurrences (occurrences.list).
# The predefined occurrences.editor role is broader than needed (full
# occurrences CRUD: create/delete/get/list/update) — so we use a custom role
# with only the workflow's permissions. Occurrences are project-scoped
# resources: no narrower IAM scope exists for occurrence creation.
resource "google_project_iam_custom_role" "attestation_creator" {
  project     = var.project_id
  role_id     = "binauthzAttestationCreator"
  title       = "Binary Authorization attestation creator (CI)"
  description = "Minimal permissions to create and verify Binary Authorization attestation occurrences. Custom role: the predefined containeranalysis.occurrences.editor also grants delete/update, which this workflow never needs."

  permissions = [
    "containeranalysis.occurrences.create", # POST .../occurrences/ — the attestation itself
    "containeranalysis.occurrences.update", # re-attestation of an already-attested digest follows a read-modify-write path; included per Google's documented attestation-creation permission set
    "containeranalysis.occurrences.get",    # read back the created occurrence
    "containeranalysis.occurrences.list",   # gcloud container binauthz attestations list (verification step)
  ]
}

resource "google_project_iam_member" "ci_occurrence_creator" {
  project = var.project_id
  role    = google_project_iam_custom_role.attestation_creator.id
  member  = "serviceAccount:${google_service_account.ci_signer.email}"
}

# --- GitHub Workload Identity Federation (Stage 11; disabled by default) --------
# Keyless CI: GitHub's OIDC tokens are federated into GCP — no exported keys.
# All resources here are count-gated; enabling requires real org/repo values.

resource "google_iam_workload_identity_pool" "github" {
  count = var.github_wif.enabled ? 1 : 0

  project                   = var.project_id
  workload_identity_pool_id = "github-actions"
  display_name              = "GitHub Actions (mesh governance)"
  description               = "Federates GitHub Actions OIDC tokens for this repository."
}

resource "google_iam_workload_identity_pool_provider" "github" {
  count = var.github_wif.enabled ? 1 : 0

  project                            = var.project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.github[0].workload_identity_pool_id
  workload_identity_pool_provider_id = "github-oidc"
  display_name                       = "GitHub OIDC provider"
  description                        = "Trusts GitHub Actions OIDC tokens, restricted to ONE repository by name AND numeric IDs."

  attribute_mapping = {
    "google.subject"                = "assertion.sub"
    "attribute.repository"          = "assertion.repository"
    "attribute.repository_id"       = "assertion.repository_id"
    "attribute.repository_owner_id" = "assertion.repository_owner_id"
    "attribute.ref"                 = "assertion.ref"
    "attribute.event_name"          = "assertion.event_name"
    # DIRECTLY invoked workflows are identified by workflow_ref (the workflow
    # file + ref). job_workflow_ref applies to REUSABLE-workflow jobs — none
    # exist here, so it is deliberately not mapped or trusted.
    "attribute.workflow_ref" = "assertion.workflow_ref"
    "attribute.environment"  = "assertion.environment"

    # COMPOSITE identity (single principalSet attribute — Google's "by
    # attribute" principal format is ONE attribute name/value pair; multiple
    # pairs in one principalSet are not an AND). The delimiter `|` cannot
    # occur in any component. GitHub's environment claim is OPTIONAL: presence
    # is tested with has() (absent -> empty segment); if any REQUIRED claim is
    # missing, the CEL expression fails and the attribute is unset, so the
    # credential matches NO binding.
    "attribute.ci_identity" = join("", [
      "assertion.repository_id + \"|\" + assertion.workflow_ref",
      " + \"|\" + assertion.event_name + \"|\" + (has(assertion.environment) ? assertion.environment : '')",
    ])
  }

  # Double identity: repository NAME (readability) AND numeric IDs
  # (rename-proof). Both must match for ANY token to federate.
  attribute_condition = join(" && ", [
    "assertion.repository == \"${var.github_wif.github_organization}/${var.github_wif.github_repository}\"",
    "assertion.repository_id == \"${var.github_wif.github_repository_id}\"",
    "assertion.repository_owner_id == \"${var.github_wif.github_owner_id}\"",
  ])

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

# --- Impersonation bindings: composite ci_identity attribute -------------------
# Google's "by attribute" principal identifier is a SINGLE attribute
# name/value pair — multiple pairs in one principalSet are NOT an AND. Each
# permitted workflow therefore has ONE complete composite identity:
#
#   plan   : <repo_id>|<org>/<repo>/.github/workflows/terraform-validate.yml@refs/heads/main|push|
#   apply  : <repo_id>|<org>/<repo>/.github/workflows/terraform-apply.yml@refs/heads/main|workflow_dispatch|gcp-platform
#   signer : <repo_id>|<org>/<repo>/.github/workflows/release-sign.yml@refs/heads/main|workflow_dispatch|
#
# bound via attribute.ci_identity (CEL-concatenated in the provider mapping,
# delimiter |, absent environment -> empty segment). A credential matches a
# binding only when its ENTIRE composite identity is equal — a different
# workflow, ref, event, environment, or repository, or any missing required
# claim, produces a different/absent composite and matches nothing.
#
# NOTE (docs mandate): principal identifiers use the PROJECT NUMBER, not the
# project ID — hence the google_project data source below.

data "google_project" "this" {
  project_id = var.project_id
}

locals {
  # principal identifiers require the project NUMBER (not ID).
  wif_member_base = "principalSet://iam.googleapis.com/projects/${data.google_project.this.number}/locations/global/workloadIdentityPools/github-actions"

  ci_identity_values = {
    plan  = join("|", [var.github_wif.github_repository_id, "${var.github_wif.github_organization}/${var.github_wif.github_repository}/.github/workflows/terraform-validate.yml@refs/heads/main", "push", ""])
    apply = join("|", [var.github_wif.github_repository_id, "${var.github_wif.github_organization}/${var.github_wif.github_repository}/.github/workflows/terraform-apply.yml@refs/heads/main", "workflow_dispatch", "gcp-platform"])
    sign  = join("|", [var.github_wif.github_repository_id, "${var.github_wif.github_organization}/${var.github_wif.github_repository}/.github/workflows/release-sign.yml@refs/heads/main", "workflow_dispatch", ""])
  }

  # Percent-encode the composite for the principal identifier path
  # (Google's documented format: special characters percent-encoded, e.g.
  # / -> %2F; % first to avoid double-encoding).
  ci_identity_encoded = {
    for name, value in local.ci_identity_values : name =>
    replace(replace(replace(replace(value, "%", "%25"), "/", "%2F"), "|", "%7C"), "@", "%40")
  }
}

resource "google_service_account_iam_member" "ci_signer_wif" {
  count = var.github_wif.enabled ? 1 : 0

  service_account_id = google_service_account.ci_signer.name
  role               = "roles/iam.workloadIdentityUser"
  # ONE complete composite identity: release-sign.yml @ main via dispatch.
  member = "${local.wif_member_base}/attribute.ci_identity/${local.ci_identity_encoded.sign}"
}

# Executor identity for the Terraform plan (push) and apply (dispatch) jobs —
# two individually complete composite identities, both intentionally authorized.
resource "google_service_account" "terraform_executor" {
  count = var.github_wif.enabled ? 1 : 0

  project      = var.project_id
  account_id   = "terraform-executor"
  display_name = "Terraform executor via GitHub WIF (validate@push + apply@dispatch, main only)"
}

resource "google_service_account_iam_member" "terraform_executor_plan_wif" {
  count = var.github_wif.enabled ? 1 : 0

  service_account_id = google_service_account.terraform_executor[0].name
  role               = "roles/iam.workloadIdentityUser"
  # ONLY the complete plan composite identity (never pull_request).
  member = "${local.wif_member_base}/attribute.ci_identity/${local.ci_identity_encoded.plan}"
}

resource "google_service_account_iam_member" "terraform_executor_apply_wif" {
  count = var.github_wif.enabled ? 1 : 0

  service_account_id = google_service_account.terraform_executor[0].name
  role               = "roles/iam.workloadIdentityUser"
  # ONLY the complete apply composite identity (dispatch, protected env).
  member = "${local.wif_member_base}/attribute.ci_identity/${local.ci_identity_encoded.apply}"
}

# roles/owner on the executor is a deliberate learning-platform trade-off
# (single maintainer); docs/ci-cd-setup.md documents the least-privilege set
# for hardening. actAs on node SAs is included in editor/owner.
resource "google_project_iam_member" "terraform_executor_owner" {
  count = var.github_wif.enabled ? 1 : 0

  project = var.project_id
  role    = "roles/owner"
  member  = "serviceAccount:${google_service_account.terraform_executor[0].email}"
}
