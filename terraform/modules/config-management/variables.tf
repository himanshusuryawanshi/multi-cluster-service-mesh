variable "project_id" {
  description = "GCP project ID (fleet host project)."
  type        = string
}

variable "memberships" {
  description = "Fleet memberships to configure, keyed by cluster name (from the fleet module output)."
  type = map(object({
    membership_id = string
    location      = string
  }))

  validation {
    condition     = length(var.memberships) > 0
    error_message = "At least one fleet membership is required."
  }
}

variable "config_sync" {
  description = <<-EOT
    Config Sync Git configuration (ADR-0005). Leave sync_repo empty ("") to
    enable the fleet feature WITHOUT Git syncing — useful before a Git remote
    exists; fill sync_repo to activate GitOps on every cluster.
  EOT
  type = object({
    sync_repo   = optional(string, "")
    sync_branch = optional(string, "main")
    policy_dir  = optional(string, "config-sync")
    secret_type = optional(string, "ssh")
  })
  default = {}

  validation {
    condition = contains(
      ["ssh", "cookiefile", "token", "gcenode", "gcpserviceaccount"],
      var.config_sync.secret_type
    )
    error_message = "secret_type must be one of: ssh, cookiefile, token, gcenode, gcpserviceaccount. (ssh with a read-only deploy key is the documented choice for private GitHub repos.)"
  }

  validation {
    condition = var.config_sync.sync_repo == "" || can(
      regex("^(https://|ssh://|git@)", var.config_sync.sync_repo)
    )
    error_message = "sync_repo must be a valid Git remote URL (https://, ssh:// or git@...)."
  }
}
