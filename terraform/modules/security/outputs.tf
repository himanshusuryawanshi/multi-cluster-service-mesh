output "registry_url" {
  description = "Full registry path for docker push/pull (immutable tags enabled)."
  value       = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.platform.repository_id}"
}

output "attestor_name" {
  description = "Binary Authorization attestor full name."
  value       = "projects/${var.project_id}/attestors/${var.attestor_name}"
}

output "policy_evaluation_mode" {
  description = "Current admission policy evaluation mode (phased bootstrap state)."
  value       = var.binary_authz_enforce ? "REQUIRE_ATTESTATION (Phase 1: enforce)" : "ALWAYS_ALLOW (Phase 0: bootstrap)"
}

output "ci_signer_email" {
  description = "Keyless CI signer service account (bind GitHub WIF to it in Stage 11)."
  value       = google_service_account.ci_signer.email
}

output "signing_key" {
  description = "KMS key used for image signing (private material never leaves KMS)."
  value       = "projects/${var.project_id}/locations/${var.region}/keyRings/${var.key_ring_name}/cryptoKeys/${var.signing_key_name}"
}

output "signing_key_version" {
  description = "The EXPLICIT key version CI signs attestations with (asymmetric keys have no primary version)."
  value       = var.attestor_signing_key_version
}

output "github_wif_state" {
  description = "GitHub WIF configuration (pool/provider names, trust conditions; null when disabled)."
  value = var.github_wif.enabled ? {
    pool                = google_iam_workload_identity_pool.github[0].name
    provider            = google_iam_workload_identity_pool_provider.github[0].name
    attribute_condition = google_iam_workload_identity_pool_provider.github[0].attribute_condition
    signer_sa           = google_service_account.ci_signer.email
    signer_binding      = google_service_account_iam_member.ci_signer_wif[0].member
    executor_sa         = google_service_account.terraform_executor[0].email
    plan_binding        = google_service_account_iam_member.terraform_executor_plan_wif[0].member
    apply_binding       = google_service_account_iam_member.terraform_executor_apply_wif[0].member
  } : null
}

output "retained_signing_key_versions" {
  description = "Key versions whose public keys are bound to the attestor (rotation overlap window)."
  value       = sort(var.retained_signing_key_versions)
}
