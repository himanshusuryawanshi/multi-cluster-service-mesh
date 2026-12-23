variable "project_id" {
  description = "GCP project ID that owns the network resources."
  type        = string
}

variable "region" {
  description = "Default region for the Cloud Router and Cloud NAT (subnets may override)."
  type        = string
}

variable "vpc_name" {
  description = "Name of the dedicated custom VPC."
  type        = string
}

variable "vpc_cidr" {
  description = "Overall CIDR budget of the VPC; used as the source range for internal firewall rules."
  type        = string

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr))
    error_message = "vpc_cidr must be a valid CIDR, e.g. 10.10.0.0/16."
  }
}

variable "subnets" {
  description = <<-EOT
    One subnet per cluster, keyed by cluster name. `region` overrides the
    default region for clusters hosted in another region (regional clusters
    or zonal clusters outside the default region).
  EOT
  type = map(object({
    cidr     = string # primary range: GKE nodes
    pods     = string # secondary range: pod IPs
    services = string # secondary range: ClusterIPs
    region   = optional(string)
  }))

  validation {
    condition = alltrue(concat([
      for name, s in var.subnets : [
        can(cidrnetmask(s.cidr)),
        can(cidrnetmask(s.pods)),
        can(cidrnetmask(s.services)),
      ]
    ]...))
    error_message = "Every subnet, pods and services value must be a valid CIDR."
  }

  validation {
    condition = alltrue([
      for name, s in var.subnets :
      tonumber(split("/", s.cidr)[1]) <= 24 &&
      tonumber(split("/", s.pods)[1]) <= 23 &&
      tonumber(split("/", s.services)[1]) <= 24
    ])
    error_message = "Ranges are too small for GKE (minimum sizing: nodes /24, pods /23, services /24). Primary clusters use nodes /22 + pods /21; additional clusters use nodes /24 + services /24 + pods /23. See docs/networking.md."
  }
}

variable "reserved_ranges" {
  description = <<-EOT
    Additional CIDRs that must not overlap any subnet range, included in the
    blocking overlap validation. The root module passes each cluster's GKE
    control-plane /28 here, so primary, secondary, AND control-plane ranges
    are all covered by one check.
  EOT
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for name, cidr in var.reserved_ranges : can(cidrnetmask(cidr))])
    error_message = "Every reserved_ranges value must be a valid CIDR."
  }
}
