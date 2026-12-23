output "feature_name" {
  description = "The servicemesh fleet feature name."
  value       = google_gke_hub_feature.servicemesh.name
}

output "managed_memberships" {
  description = "Fleet memberships with managed Cloud Service Mesh enabled, keyed by cluster."
  value = {
    for name, fm in google_gke_hub_feature_membership.mesh : name => {
      membership          = fm.membership
      management          = fm.mesh[0].management
      membership_location = fm.membership_location
    }
  }
}
