variable "project_id" {
  description = "GCP project ID hosting the security resources."
  type        = string
}

variable "region" {
  description = "Region for the Artifact Registry repository and the KMS key ring."
  type        = string
}

variable "repository_id" {
  description = "Artifact Registry (Docker) repository ID for platform images."
  type        = string
  default     = "mesh-platform"
}

variable "attestor_name" {
  description = "Binary Authorization attestor name."
  type        = string
  default     = "mesh-platform-attestor"
}

variable "key_ring_name" {
  description = "Cloud KMS key ring holding the image-signing key."
  type        = string
  default     = "mesh-attestors"
}

variable "signing_key_name" {
  description = "Cloud KMS asymmetric signing key used to attest images."
  type        = string
  default     = "mesh-image-signer"
}

variable "attestor_signing_key_version" {
  description = <<-EOT
    The KMS key VERSION CI signs attestations with. Asymmetric keys have NO
    primary version — every signing operation must specify the version
    explicitly (Google docs: sign-and-create takes --keyversion).
    Bump this in a reviewed change during rotation; the version must remain
    in retained_signing_key_versions.
  EOT
  type        = number
  default     = 1

  validation {
    condition     = var.attestor_signing_key_version >= 1 && var.attestor_signing_key_version <= 100
    error_message = "attestor_signing_key_version must be a positive key version number."
  }
}

variable "retained_signing_key_versions" {
  description = <<-EOT
    Key versions whose PUBLIC keys stay bound to the attestor. During rotation
    this holds BOTH the old and new versions (overlap window) so attestations
    signed by either verify at admission. Old versions are removed only in a
    separate reviewed change once no deployable image needs them.
  EOT
  type        = list(number)
  default     = [1]

  validation {
    condition     = length(var.retained_signing_key_versions) >= 1
    error_message = "At least one key version's public key must remain in the attestor."
  }

  validation {
    condition     = contains(var.retained_signing_key_versions, var.attestor_signing_key_version)
    error_message = "The signing key version must be among the retained versions — its public key must be bound to the attestor, otherwise new attestations cannot verify."
  }
}

variable "binary_authz_enforce" {
  description = <<-EOT
    PHASED BOOTSTRAP (ADR-0006). false = default admission rule is
    ALWAYS_ALLOW (Phase 0: platform deploys freely while CI proves the
    attestation pipeline). true = REQUIRE_ATTESTATION (Phase 1: only images
    with a valid attestation are admitted). Flip in a reviewed change only
    after the CI attestation workflow demonstrably works.
  EOT
  type        = bool
  default     = false
}

variable "node_service_accounts" {
  description = "Node service accounts that need Artifact Registry read access, keyed by CLUSTER NAME (stable at plan time; emails may only be known after apply)."
  type        = map(string)
}

variable "github_wif" {
  description = <<-EOT
    GitHub Actions Workload Identity Federation (Stage 11). DISABLED by
    default so the plan is unchanged until a real GitHub repository exists.
    When enabled, requires the REAL repository identity — names AND numeric
    IDs (rename-proof; IDs come from the repository's settings/API):
      - ci-image-signer: impersonatable ONLY by the release-sign.yml workflow
        running on refs/heads/main (job_workflow_ref trust)
      - terraform-executor: impersonatable ONLY by terraform-apply.yml on
        refs/heads/main (roles/owner — documented learning trade-off;
        least-privilege set in docs/ci-cd-setup.md)
  EOT
  type = object({
    enabled              = optional(bool, false)
    github_organization  = optional(string, "")
    github_repository    = optional(string, "")
    github_owner_id      = optional(string, "") # numeric GitHub owner ID
    github_repository_id = optional(string, "") # numeric GitHub repository ID
  })
  default = {}

  validation {
    condition = (!var.github_wif.enabled) || (
      var.github_wif.github_organization != "" &&
      var.github_wif.github_repository != "" &&
      can(regex("^[0-9]+$", var.github_wif.github_owner_id)) &&
      can(regex("^[0-9]+$", var.github_wif.github_repository_id))
    )
    error_message = "Enabling github_wif requires the REAL github_organization, github_repository, AND their numeric github_owner_id / github_repository_id (no placeholders, no names-as-identity)."
  }
}
