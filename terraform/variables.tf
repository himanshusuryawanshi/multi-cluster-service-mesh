variable "project_id" {
  description = "Google Cloud project ID that hosts the entire platform (clusters, VPC, fleet, registry)."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "project_id must be a valid GCP project ID (lowercase letters, digits, hyphens; 6-30 chars)."
  }
}

variable "region" {
  description = "Primary Google Cloud region for the VPC, Cloud NAT, Artifact Registry, and regional resources."
  type        = string
  default     = "us-central1"

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]$", var.region))
    error_message = "region must be a valid GCP region name, e.g. us-central1."
  }
}

variable "zone" {
  description = "Default zone for zonal resources. Individual clusters specify their own location."
  type        = string
  default     = "us-central1-a"

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]-[a-z]$", var.zone))
    error_message = "zone must be a valid GCP zone name, e.g. us-central1-a."
  }
}

variable "config_sync" {
  description = <<-EOT
    Config Sync Git configuration (Stage 8). Leave sync_repo empty ("") until
    the GitHub remote exists — the fleet feature is enabled either way, and
    GitOps activates the moment a repo is set.
  EOT
  type = object({
    sync_repo   = optional(string, "")
    sync_branch = optional(string, "main")
    policy_dir  = optional(string, "config-sync")
    secret_type = optional(string, "ssh")
  })
  default = {}
}

variable "alert_email" {
  description = "Email address for monitoring alert notifications (optional; empty = console-only alerts)."
  type        = string
  default     = ""
}

variable "github_wif" {
  description = "GitHub Actions WIF configuration (Stage 11). Disabled until the real GitHub repository exists — see docs/ci-cd-setup.md."
  type = object({
    enabled             = optional(bool, false)
    github_organization = optional(string, "")
    github_repository   = optional(string, "")
  })
  default = {}
}

variable "authorized_networks" {
  description = <<-EOT
    CIDR ranges allowed to reach the GKE control planes (e.g. ["203.0.113.7/32"]).
    Nodes are private regardless; this only governs control-plane access.
    Keep this tight: one /32 per developer workstation or office egress IP.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for cidr in var.authorized_networks : can(cidrnetmask(cidr))
    ])
    error_message = "Every entry in authorized_networks must be a valid CIDR, e.g. 203.0.113.7/32."
  }

  validation {
    condition     = !contains(var.authorized_networks, "0.0.0.0/0") && !contains(var.authorized_networks, "::/0")
    error_message = "The open internet (0.0.0.0/0, ::/0) must never appear in authorized_networks: that would expose every control plane publicly (ADR-0007)."
  }
}

variable "additional_clusters" {
  description = <<-EOT
    Additional GKE clusters beyond the three permanent ones (development,
    staging, production). Each entry provisions a full cluster (and network
    allocation from the reserved 10.10.96.0/19 pool) without editing any
    module.

    Example:
      additional_clusters = {
        testing = {
          location        = "us-central1-a"
          environment     = "testing"
          machine_type    = "e2-small"
          node_count      = 1
          labels          = { team = "qa" }
        }
      }

    `location` may be a zone (zonal cluster, e.g. us-central1-a) or a region
    (regional cluster, e.g. us-central1).
  EOT
  type = map(object({
    location        = string
    environment     = optional(string)
    machine_type    = optional(string, "e2-small")
    node_count      = optional(number, 1)
    autoscaling     = optional(bool, true)
    min_node_count  = optional(number)
    max_node_count  = optional(number)
    release_channel = optional(string, "REGULAR")
    labels          = optional(map(string), {})
  }))
  default = {}

  validation {
    condition = alltrue([
      for name in keys(var.additional_clusters) :
      !contains(["development", "staging", "production"], name)
    ])
    error_message = "development, staging and production are permanent cluster names and cannot be overridden via additional_clusters."
  }

  validation {
    condition     = length(var.additional_clusters) <= 8
    error_message = "The IP allocation plan (docs/networking.md) reserves 10.10.96.0/19 for at most 8 additional clusters."
  }

  validation {
    condition = alltrue([
      for name, cfg in var.additional_clusters :
      contains(["RAPID", "REGULAR", "STABLE", "EXTENDED"], cfg.release_channel)
    ])
    error_message = "release_channel must be one of RAPID, REGULAR, STABLE, EXTENDED."
  }

  validation {
    condition = alltrue([
      for name, cfg in var.additional_clusters :
      coalesce(cfg.max_node_count, cfg.node_count) >= coalesce(cfg.min_node_count, cfg.node_count)
    ])
    error_message = "max_node_count must be greater than or equal to min_node_count (both default to node_count)."
  }

  # Pod capacity: GKE allocates a /24 pod CIDR block per node at the default
  # 110 pods/node. Additional clusters receive a /23 pod range = 2 x /24
  # blocks = 2 nodes maximum. (Four-node additional clusters would require
  # max_pods_per_node = 64 in the Stage 4 GKE configuration — a /25 per node
  # allows 4 — which is NOT assumed here. See docs/networking.md §Pod capacity.)
  validation {
    condition = alltrue([
      for name, cfg in var.additional_clusters :
      coalesce(cfg.max_node_count, cfg.node_count) <= 2
    ])
    error_message = "Additional clusters are limited to 2 nodes: at the default 110 pods/node GKE allocates a /24 pod block per node, and additional clusters get a /23 pod range (= 2 node blocks). See docs/networking.md §Pod capacity."
  }

  validation {
    condition = alltrue([
      for name, cfg in var.additional_clusters :
      cfg.machine_type == "e2-small" || cfg.machine_type == "e2-medium" || cfg.machine_type == "e2-standard-2"
    ])
    error_message = "machine_type is restricted to e2-small, e2-medium or e2-standard-2 to keep the platform within the CPUS_ALL_REGIONS quota and cost envelope (see docs/adr/ADR-0001)."
  }
}
