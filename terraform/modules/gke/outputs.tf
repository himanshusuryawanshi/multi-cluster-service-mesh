output "clusters" {
  description = "Per-cluster identity details for the fleet module, keyed by cluster name."
  value = {
    for name, cluster in google_container_cluster.cluster : name => {
      name      = cluster.name
      location  = cluster.location
      self_link = cluster.self_link
      endpoint  = cluster.endpoint # public-but-authorized-networks-restricted (ADR-0007)
      ca_cert   = try(cluster.master_auth[0].cluster_ca_certificate, null)
      node_sa   = google_service_account.nodes[name].email
      node_tags = google_container_node_pool.nodes[name].node_config[0].tags
      max_pods  = cluster.default_max_pods_per_node
    }
  }
}

output "node_service_accounts" {
  description = "Node service account emails keyed by cluster name."
  value       = { for name, sa in google_service_account.nodes : name => sa.email }
}

output "autoscaling_profile" {
  description = "Per-cluster node-count semantics. Zonal: per-zone counts. Regional: TOTAL counts across zones (total_min/total_max_node_count) — this is what keeps pod-capacity arithmetic uniform and safe."
  value = {
    for name, cfg in var.clusters : name => {
      mode               = local.is_regional[name] ? "total-across-zones" : "per-zone"
      initial_node_count = local.is_regional[name] ? 0 : cfg.node_count
      min_node_count     = cfg.min_node_count
      max_node_count     = cfg.max_node_count
    }
  }
}

output "node_sa_roles" {
  description = "Roles granted to every node service account."
  value       = local.node_roles
}

output "upgrade_profile" {
  description = "Per-cluster node upgrade settings. Surge mode requires pod-range headroom for the temporary surge nodes (computed at the root); capacity-tight clusters upgrade surge-free."
  value = {
    for name, cfg in var.clusters : name => {
      max_surge       = cfg.upgrade_surge_allowed ? 1 : 0
      max_unavailable = cfg.upgrade_surge_allowed ? 0 : 1
      strategy        = cfg.upgrade_surge_allowed ? "surge (create-before-drain)" : "surge-free (drain-before-create)"
    }
  }
}
