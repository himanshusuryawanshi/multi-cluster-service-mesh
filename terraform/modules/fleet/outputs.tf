output "memberships" {
  description = "Fleet memberships keyed by cluster name."
  value = {
    for name, membership in google_gke_hub_membership.member : name => {
      membership_id = membership.membership_id
      location      = membership.location
      resource_link = local.resource_link[name]
      issuer        = local.issuer_url[name]
    }
  }
}

output "fleet_host_project" {
  description = "Project hosting the fleet (all clusters in the mesh must share it)."
  value       = var.project_id
}
