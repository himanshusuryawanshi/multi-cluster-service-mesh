variable "project_id" {
  description = "GCP project ID hosting the clusters."
  type        = string
}

variable "network_name" {
  description = "Name of the platform VPC (from the networking module)."
  type        = string
}

variable "subnets" {
  description = "Per-cluster subnet details keyed by cluster name (from the networking module)."
  type = map(object({
    name             = string
    secondary_ranges = map(string) # { pods = "<name>", services = "<name>" }
  }))
}

variable "control_plane_cidrs" {
  description = "Per-cluster control-plane /28 CIDRs keyed by cluster name."
  type        = map(string)

  validation {
    condition     = alltrue([for name, cidr in var.control_plane_cidrs : can(cidrnetmask(cidr)) && split("/", cidr)[1] == "28"])
    error_message = "Control-plane ranges must be valid /28 CIDRs."
  }
}

variable "authorized_networks" {
  description = "CIDRs allowed to reach the (public, restricted) control-plane endpoints."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.authorized_networks : can(cidrnetmask(cidr))])
    error_message = "authorized_networks entries must be valid CIDRs."
  }

  validation {
    condition     = !contains(var.authorized_networks, "0.0.0.0/0") && !contains(var.authorized_networks, "::/0")
    error_message = "The open internet (0.0.0.0/0, ::/0) must never appear in authorized_networks: that would expose every control plane publicly (ADR-0007)."
  }
}

variable "max_pods_per_node" {
  description = "GKE max pods per node. MUST stay in sync with terraform/locals.tf (pod-capacity arithmetic: 110 -> /24 per node, 64 -> /25)."
  type        = number
  default     = 110

  validation {
    condition     = contains([110, 64], var.max_pods_per_node)
    error_message = "max_pods_per_node must be 110 (-> /24 per node) or 64 (-> /25 per node), matching the capacity arithmetic in terraform/locals.tf."
  }
}

variable "node_disk_size_gb" {
  description = "Boot disk size (GB) per node. Small by design: e2-small demo workloads need far less than the 100 GB default."
  type        = number
  default     = 25

  validation {
    condition     = var.node_disk_size_gb >= 10 && var.node_disk_size_gb <= 100
    error_message = "node_disk_size_gb must be between 10 and 100."
  }
}

variable "clusters" {
  description = <<-EOT
    Cluster definitions keyed by cluster name. Produced by the root module by
    merging the permanent clusters (locals.tf) with var.additional_clusters.
    `location` may be a zone (zonal cluster) or a region (regional cluster);
    node counts are per zone for regional clusters.
  EOT
  type = map(object({
    environment           = string
    location              = string
    machine_type          = string
    node_count            = number
    autoscaling           = bool
    min_node_count        = number
    max_node_count        = number
    release_channel       = string
    deletion_protection   = bool
    upgrade_surge_allowed = bool # pod-range headroom for +surge nodes (root-computed)
    labels                = map(string)
  }))

  validation {
    condition     = length(var.clusters) > 0
    error_message = "At least one cluster must be defined."
  }

  validation {
    condition = alltrue([
      for name, cfg in var.clusters : contains(["RAPID", "REGULAR", "STABLE", "EXTENDED"], cfg.release_channel)
    ])
    error_message = "release_channel must be RAPID, REGULAR, STABLE or EXTENDED."
  }

  validation {
    condition = alltrue([
      for name, cfg in var.clusters : cfg.max_node_count >= cfg.min_node_count
    ])
    error_message = "max_node_count must be >= min_node_count for every cluster."
  }

  validation {
    condition = alltrue([
      for name, cfg in var.clusters :
      cfg.autoscaling || length(split("-", cfg.location)) != 2
    ])
    error_message = "Regional clusters (location = region) must enable autoscaling: the module uses total_min/total_max_node_count for them so node counts stay TOTAL and pod-capacity-safe. Static regional node pools use per-zone counts and could silently exceed the pod CIDR capacity."
  }
}
