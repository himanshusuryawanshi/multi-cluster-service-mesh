output "feature_name" {
  description = "The configmanagement fleet feature name."
  value       = google_gke_hub_feature.configmanagement.name
}

output "gitops_active" {
  description = "Whether GitOps syncing is configured (a sync_repo is set)."
  value       = local.gitops_active
}

output "configured_memberships" {
  description = "Config Sync state per cluster."
  value = {
    for name, fm in google_gke_hub_feature_membership.config_sync : name => {
      membership          = fm.membership
      management          = fm.configmanagement[0].management
      sync_repo           = try(fm.configmanagement[0].config_sync[0].git[0].sync_repo, null)
      policy_dir          = try(fm.configmanagement[0].config_sync[0].git[0].policy_dir, null)
      membership_location = fm.membership_location
    }
  }
}
