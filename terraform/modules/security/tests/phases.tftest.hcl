# Tests for the security module.
# Run from terraform/modules/security: terraform test
# The google provider is mocked: no GCP contact.

mock_provider "google" {}

variables {
  project_id            = "cycleft-517515"
  region                = "us-central1"
  node_service_accounts = { development = "gke-nodes-development@cycleft-517515.iam.gserviceaccount.com" }
}

# Phase 0: policy allows all (bootstrap), enforcement still wired.
# Asserts the EXACT planned admission-rule values, including that
# require_attestations_by is EMPTY (provider contract: it must be empty
# unless evaluation_mode is REQUIRE_ATTESTATION).
run "phase0_bootstrap_allows_all" {
  command = plan

  assert {
    condition     = output.policy_evaluation_mode == "ALWAYS_ALLOW (Phase 0: bootstrap)"
    error_message = "With binary_authz_enforce = false the policy must be in Phase 0 (ALWAYS_ALLOW)."
  }

  assert {
    condition     = google_binary_authorization_policy.policy.default_admission_rule[0].evaluation_mode == "ALWAYS_ALLOW"
    error_message = "Phase 0 evaluation_mode must be exactly ALWAYS_ALLOW."
  }

  assert {
    condition     = length(google_binary_authorization_policy.policy.default_admission_rule[0].require_attestations_by) == 0
    error_message = "Phase 0 must have an EMPTY require_attestations_by (provider contract)."
  }

  assert {
    condition     = google_binary_authorization_policy.policy.default_admission_rule[0].enforcement_mode == "ENFORCED_BLOCK_AND_AUDIT_LOG"
    error_message = "Enforcement mode must be ENFORCED_BLOCK_AND_AUDIT_LOG in both phases."
  }

  assert {
    condition     = google_binary_authorization_policy.policy.global_policy_evaluation_mode == "ENABLE"
    error_message = "Google system images must remain allowed (global_policy_evaluation_mode = ENABLE)."
  }
}

# Phase 1: flipping one variable enforces attestation, with the complete
# project-scoped attestor resource name.
run "phase1_enforces_attestation" {
  command = plan

  variables {
    binary_authz_enforce = true
  }

  assert {
    condition     = output.policy_evaluation_mode == "REQUIRE_ATTESTATION (Phase 1: enforce)"
    error_message = "With binary_authz_enforce = true the policy must require attestations."
  }

  assert {
    condition     = google_binary_authorization_policy.policy.default_admission_rule[0].evaluation_mode == "REQUIRE_ATTESTATION"
    error_message = "Phase 1 evaluation_mode must be exactly REQUIRE_ATTESTATION."
  }

  assert {
    condition     = length(google_binary_authorization_policy.policy.default_admission_rule[0].require_attestations_by) == 1 && contains(google_binary_authorization_policy.policy.default_admission_rule[0].require_attestations_by, "projects/cycleft-517515/attestors/mesh-platform-attestor")
    error_message = "Phase 1 must reference the COMPLETE attestor resource name: projects/<project>/attestors/<attestor>."
  }

  assert {
    condition     = google_binary_authorization_policy.policy.default_admission_rule[0].enforcement_mode == "ENFORCED_BLOCK_AND_AUDIT_LOG"
    error_message = "Phase 1 enforcement mode must be ENFORCED_BLOCK_AND_AUDIT_LOG."
  }

  assert {
    condition     = google_binary_authorization_policy.policy.global_policy_evaluation_mode == "ENABLE"
    error_message = "Phase 1 must still allow Google system images."
  }
}

# Registry URL and identity wiring.
run "registry_and_attestor_wiring" {
  command = plan

  assert {
    condition     = output.registry_url == "us-central1-docker.pkg.dev/cycleft-517515/mesh-platform"
    error_message = "Registry URL must follow region-docker.pkg.dev/project/repo."
  }

  assert {
    condition     = output.attestor_name == "projects/cycleft-517515/attestors/mesh-platform-attestor"
    error_message = "Attestor name must be the project-scoped attestor path."
  }

  assert {
    condition     = strcontains(output.signing_key, "keyRings/mesh-attestors/") && strcontains(output.signing_key, "cryptoKeys/mesh-image-signer")
    error_message = "The signing key must live in the dedicated key ring."
  }
}

# --- Key-version selection and rotation overlap ---------------------------------

# The signing version is EXPLICIT (asymmetric keys have no primary version)
# and defaults to version 1, whose public key is retained.
run "explicit_signing_key_version_default" {
  command = plan

  assert {
    condition     = output.signing_key_version == 1
    error_message = "Default signing version must be 1, selected explicitly."
  }

  assert {
    condition     = keys(data.google_kms_crypto_key_version.signer) == ["1"]
    error_message = "Exactly one data source (version 1) must be fetched for the default retained set."
  }

  assert {
    condition     = length(google_binary_authorization_attestor.attestor.attestation_authority_note[0].public_keys) == 1
    error_message = "The attestor must hold exactly one public key by default."
  }
}

# Rotation overlap: two versions retained -> TWO public keys in the attestor
# simultaneously, signing switched to the new version via the explicit input.
run "rotation_overlap_retains_two_public_keys" {
  command = plan

  variables {
    attestor_signing_key_version  = 2
    retained_signing_key_versions = [1, 2]
  }

  assert {
    condition     = output.signing_key_version == 2
    error_message = "Signing must be switchable to the new version via the explicit input."
  }

  assert {
    condition     = length(google_binary_authorization_attestor.attestor.attestation_authority_note[0].public_keys) == 2
    error_message = "During the overlap window the attestor must retain BOTH public keys (old + new)."
  }

  assert {
    condition     = toset(keys(data.google_kms_crypto_key_version.signer)) == toset(["1", "2"])
    error_message = "Public keys must be fetched for every retained version (explicit version selection)."
  }
}

# Retirement is a SEPARATE reviewed transition: dropping the old version from
# the retained set leaves only the new public key.
run "old_version_removed_in_separate_transition" {
  command = plan

  variables {
    attestor_signing_key_version  = 2
    retained_signing_key_versions = [2]
  }

  assert {
    condition     = length(google_binary_authorization_attestor.attestor.attestation_authority_note[0].public_keys) == 1
    error_message = "After retirement only the new version's public key remains."
  }

  assert {
    condition     = keys(data.google_kms_crypto_key_version.signer) == ["2"]
    error_message = "Only the new version may be fetched after retirement."
  }
}

# Invalid: signing with a version whose public key is not retained must fail —
# new attestations could never verify. (The cross-variable check lives on
# retained_signing_key_versions, so that variable reports the failure.)
run "signing_version_outside_retained_set_fails" {
  command = plan

  variables {
    attestor_signing_key_version  = 3
    retained_signing_key_versions = [1, 2]
  }

  expect_failures = [var.retained_signing_key_versions]
}

# --- Complete IAM permission contract --------------------------------------------

# The custom occurrence-creation role contains EXACTLY the four permissions
# from Google's documented attestation-creation set (create, update, get,
# list) — everything the predefined occurrences.editor has EXCEPT delete,
# which this workflow never performs.
run "custom_occurrence_role_is_minimal" {
  command = plan

  assert {
    condition     = toset(google_project_iam_custom_role.attestation_creator.permissions) == toset(["containeranalysis.occurrences.create", "containeranalysis.occurrences.update", "containeranalysis.occurrences.get", "containeranalysis.occurrences.list"])
    error_message = "The custom role must contain exactly: occurrences.create, occurrences.update, occurrences.get, occurrences.list."
  }

  assert {
    condition     = !contains(google_project_iam_custom_role.attestation_creator.permissions, "containeranalysis.occurrences.delete")
    error_message = "The custom role must NOT grant occurrences.delete."
  }

  assert {
    condition     = google_project_iam_custom_role.attestation_creator.role_id == "binauthzAttestationCreator"
    error_message = "The custom role id must be binauthzAttestationCreator (the binding references this role resource, so the membership follows it structurally)."
  }
}

# Every binding uses a resource-scoped IAM resource type (repository_/key_/
# note_/attestor_ iam_member), with the role fixed at plan time. The target
# resource identities are structural references that resolve at apply.
run "resource_scoped_ci_bindings" {
  command = plan

  assert {
    condition     = google_artifact_registry_repository_iam_member.ci_writer.role == "roles/artifactregistry.writer"
    error_message = "Registry write must be the repository-scoped artifactregistry.writer binding."
  }

  assert {
    condition     = google_kms_crypto_key_iam_member.ci_signer.role == "roles/cloudkms.signerVerifier"
    error_message = "KMS signing must be the key-scoped signerVerifier binding."
  }

  assert {
    condition     = google_container_analysis_note_iam_member.ci_attacher.role == "roles/containeranalysis.notes.attacher"
    error_message = "Occurrence attachment must be the note-scoped notes.attacher binding."
  }

  assert {
    condition     = google_binary_authorization_attestor_iam_member.ci_verifier.role == "roles/binaryauthorization.attestorsVerifier"
    error_message = "Attestor verification must be the attestor-scoped attestorsVerifier binding."
  }

  assert {
    condition = length([for r in concat(
      [google_artifact_registry_repository_iam_member.ci_writer.role],
      [google_kms_crypto_key_iam_member.ci_signer.role],
      [google_container_analysis_note_iam_member.ci_attacher.role],
      [google_binary_authorization_attestor_iam_member.ci_verifier.role]
    ) : r]) == 4
    error_message = "Exactly four resource-scoped CI bindings must exist."
  }
}

# WIF (Stage 11): disabled by default (zero resources); enabling requires the
# REAL names AND numeric repository identity.
run "github_wif_disabled_by_default" {
  command = plan

  assert {
    condition     = length(google_iam_workload_identity_pool.github) == 0
    error_message = "The WIF pool must not exist while github_wif is disabled."
  }

  assert {
    condition     = length(google_iam_workload_identity_pool_provider.github) == 0
    error_message = "The OIDC provider must not exist while github_wif is disabled."
  }

  assert {
    condition     = output.github_wif_state == null
    error_message = "WIF state output must be null while disabled."
  }
}

run "github_wif_requires_numeric_identity" {
  command = plan

  variables {
    github_wif = {
      enabled             = true
      github_organization = "example-org"
      github_repository   = "multi-cluster-service-mesh"
      # numeric IDs MISSING -> must fail
    }
  }

  expect_failures = [var.github_wif]
}

run "github_wif_trust_conditions_and_bindings" {
  command = plan

  variables {
    github_wif = {
      enabled              = true
      github_organization  = "example-org"
      github_repository    = "multi-cluster-service-mesh"
      github_owner_id      = "11111111"
      github_repository_id = "22222222"
    }
  }

  assert {
    condition     = google_iam_workload_identity_pool.github[0].workload_identity_pool_id == "github-actions"
    error_message = "Enabling WIF must create the github-actions pool."
  }

  # Double identity: name AND numeric IDs in the provider condition.
  assert {
    condition     = strcontains(google_iam_workload_identity_pool_provider.github[0].attribute_condition, "assertion.repository == \"example-org/multi-cluster-service-mesh\"")
    error_message = "The condition must pin the repository name."
  }

  assert {
    condition     = strcontains(google_iam_workload_identity_pool_provider.github[0].attribute_condition, "assertion.repository_id == \"22222222\"") && strcontains(google_iam_workload_identity_pool_provider.github[0].attribute_condition, "assertion.repository_owner_id == \"11111111\"")
    error_message = "The condition must pin the NUMERIC repository and owner IDs (rename-proof)."
  }

  # The environment claim is OPTIONAL: presence tested with has(), NOT ==null.
  assert {
    condition     = strcontains(google_iam_workload_identity_pool_provider.github[0].attribute_mapping["attribute.ci_identity"], "has(assertion.environment) ? assertion.environment : ''")
    error_message = "ci_identity must use CEL presence testing (has()) for the optional environment claim."
  }

  assert {
    condition     = !strcontains(google_iam_workload_identity_pool_provider.github[0].attribute_mapping["attribute.ci_identity"], "== null")
    error_message = "The optional environment must NOT be handled with an == null comparison."
  }

  # The composite concatenates exactly the four designed components.
  assert {
    condition = alltrue([
      for component in ["assertion.repository_id", "assertion.workflow_ref", "assertion.event_name"] :
      strcontains(google_iam_workload_identity_pool_provider.github[0].attribute_mapping["attribute.ci_identity"], component)
    ])
    error_message = "ci_identity must concatenate repository_id, workflow_ref and event_name."
  }

  # job_workflow_ref must NOT be mapped or trusted (no reusable workflows).
  assert {
    condition     = !strcontains(google_iam_workload_identity_pool_provider.github[0].attribute_condition, "job_workflow_ref") && !strcontains(google_iam_workload_identity_pool_provider.github[0].attribute_condition, "job_workflow")
    error_message = "job_workflow_ref must not appear in the trust condition (direct workflows use workflow_ref)."
  }

  # PLAN: ONE complete composite identity (repo_id|workflow_ref|push|<empty env>).
  assert {
    condition     = strcontains(google_service_account_iam_member.terraform_executor_plan_wif[0].member, "attribute.ci_identity/22222222%7Cexample-org%2Fmulti-cluster-service-mesh%2F.github%2Fworkflows%2Fterraform-validate.yml%40refs%2Fheads%2Fmain%7Cpush%7C")
    error_message = "Plan impersonation must be bound to the COMPLETE plan composite identity."
  }

  # APPLY: complete composite with workflow_dispatch + gcp-platform.
  assert {
    condition     = strcontains(google_service_account_iam_member.terraform_executor_apply_wif[0].member, "attribute.ci_identity/22222222%7Cexample-org%2Fmulti-cluster-service-mesh%2F.github%2Fworkflows%2Fterraform-apply.yml%40refs%2Fheads%2Fmain%7Cworkflow_dispatch%7Cgcp-platform")
    error_message = "Apply impersonation must be bound to the COMPLETE apply composite identity (dispatch + gcp-platform)."
  }

  # SIGNER: one binding, one complete composite identity.
  assert {
    condition     = strcontains(google_service_account_iam_member.ci_signer_wif[0].member, "attribute.ci_identity/22222222%7Cexample-org%2Fmulti-cluster-service-mesh%2F.github%2Fworkflows%2Frelease-sign.yml%40refs%2Fheads%2Fmain%7Cworkflow_dispatch%7C")
    error_message = "Signer impersonation must be bound to its ONE complete composite identity."
  }

  # The composite attribute is the ONLY trust attribute in every member.
  assert {
    condition = alltrue([
      for m in [google_service_account_iam_member.ci_signer_wif[0].member, google_service_account_iam_member.terraform_executor_plan_wif[0].member, google_service_account_iam_member.terraform_executor_apply_wif[0].member] :
      strcontains(m, "/attribute.ci_identity/") &&
      !strcontains(m, "attribute.workflow_ref/") &&
      !strcontains(m, "attribute.event_name/") &&
      !strcontains(m, "attribute.environment/") &&
      !strcontains(m, "attribute.repository_id/") &&
      !strcontains(m, "job_workflow_ref")
    ])
    error_message = "Bindings must use the single composite ci_identity attribute — no multi-attribute principalSet chaining, no job_workflow_ref."
  }

  # Members use the PROJECT NUMBER path (docs mandate), not the project ID.
  assert {
    condition = alltrue([
      for m in [google_service_account_iam_member.ci_signer_wif[0].member, google_service_account_iam_member.terraform_executor_plan_wif[0].member, google_service_account_iam_member.terraform_executor_apply_wif[0].member] :
      strcontains(m, "principalSet://iam.googleapis.com/projects/${data.google_project.this.number}/locations/global/workloadIdentityPools/github-actions/attribute.ci_identity/")
    ])
    error_message = "Principal identifiers must use the project NUMBER (not ID), per Google's documented format."
  }

  # Three mutually distinct bindings.
  assert {
    condition     = google_service_account_iam_member.ci_signer_wif[0].member != google_service_account_iam_member.terraform_executor_plan_wif[0].member && google_service_account_iam_member.terraform_executor_plan_wif[0].member != google_service_account_iam_member.terraform_executor_apply_wif[0].member && google_service_account_iam_member.ci_signer_wif[0].member != google_service_account_iam_member.terraform_executor_apply_wif[0].member
    error_message = "Signer, plan, and apply trust must be three DISTINCT complete identities."
  }

  assert {
    condition     = output.github_wif_state != null
    error_message = "WIF state must be reported when enabled."
  }
}
