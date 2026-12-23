variable "project_id" {
  description = "GCP project ID hosting the fleet (fleet host project = this project)."
  type        = string
}

variable "clusters" {
  description = <<-EOT
    Cluster identity map keyed by cluster name (from the gke module output):
    name, location (zone or region). Every entry is registered to the fleet.
  EOT
  type = map(object({
    name     = string
    location = string
  }))

  validation {
    condition     = length(var.clusters) > 0
    error_message = "At least one cluster must be provided for fleet registration."
  }
}
