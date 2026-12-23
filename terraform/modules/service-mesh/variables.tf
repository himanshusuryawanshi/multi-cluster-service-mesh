variable "project_id" {
  description = "GCP project ID (fleet host project)."
  type        = string
}

variable "memberships" {
  description = <<-EOT
    Fleet memberships to enroll in the mesh, keyed by cluster name:
    { membership_id, location }. Every entry gets managed Cloud Service Mesh;
    additional clusters enroll automatically because they appear in the same
    map (from the fleet module output).
  EOT
  type = map(object({
    membership_id = string
    location      = string
  }))

  validation {
    condition     = length(var.memberships) > 0
    error_message = "At least one fleet membership is required."
  }
}
