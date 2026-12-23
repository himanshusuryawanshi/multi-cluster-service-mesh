output "enabled_apis" {
  description = "APIs enabled by this configuration."
  value       = sort(keys(google_project_service.required))
}

output "planned_clusters" {
  description = "The full cluster set (permanent + additional) with the network allocation each will receive. Useful as a dry preview before the gke module exists."
  value = {
    for name, cfg in local.clusters : name => {
      environment         = cfg.environment
      location            = cfg.location
      machine_type        = cfg.machine_type
      node_count          = cfg.node_count
      autoscaling         = cfg.autoscaling
      min_max_node_count  = [cfg.min_node_count, cfg.max_node_count]
      release_channel     = cfg.release_channel
      deletion_protection = cfg.deletion_protection
      network = {
        subnet        = local.cluster_networks[name].subnet
        pods          = local.cluster_networks[name].pods
        services      = local.cluster_networks[name].services
        control_plane = local.cluster_networks[name].control_plane
      }
    }
  }
}

output "control_plane_authorized_networks" {
  description = "CIDRs allowed to reach the GKE control planes. Empty means: configure this before clusters exist (variable authorized_networks)."
  value       = var.authorized_networks
}

output "network_name" {
  description = "Platform VPC name."
  value       = module.networking.network_name
}

output "subnets" {
  description = "Per-cluster subnet and secondary-range details."
  value       = module.networking.subnets
}

output "nat_ip" {
  description = "Static egress IP shared by all private nodes and pods."
  value       = module.networking.nat_ip
}

output "clusters" {
  description = "Provisioned GKE clusters (name, location, endpoint, node SAs)."
  value       = module.gke.clusters
}

output "fleet_memberships" {
  description = "Fleet membership details per cluster (membership_id, location, resource_link)."
  value       = module.fleet.memberships
}

output "registry_url" {
  description = "Artifact Registry path for platform images (immutable tags)."
  value       = module.security.registry_url
}

output "binary_authz_state" {
  description = "Current Binary Authorization bootstrap phase."
  value       = module.security.policy_evaluation_mode
}

output "ci_signer_email" {
  description = "Keyless CI image-signer service account (WIF target for Stage 11)."
  value       = module.security.ci_signer_email
}

output "mesh_enrollments" {
  description = "Managed Cloud Service Mesh enrollment per cluster."
  value       = module.service_mesh.managed_memberships
}

output "config_sync_state" {
  description = "Config Sync state per cluster (gitops_active reflects whether a sync repo is set)."
  value = {
    gitops_active = module.config_management.gitops_active
    clusters      = module.config_management.configured_memberships
  }
}
