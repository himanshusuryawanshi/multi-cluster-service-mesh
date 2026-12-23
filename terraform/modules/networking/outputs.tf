output "network_name" {
  description = "Name of the platform VPC."
  value       = google_compute_network.vpc.name
}

output "network_self_link" {
  description = "Self-link of the platform VPC."
  value       = google_compute_network.vpc.self_link
}

output "network_id" {
  description = "ID of the platform VPC (projects/<id>/global/networks/<name>)."
  value       = google_compute_network.vpc.id
}

output "subnets" {
  description = "Per-cluster subnet details for the GKE module, keyed by cluster name."
  value = {
    for name, subnet in google_compute_subnetwork.cluster : name => {
      name      = subnet.name
      self_link = subnet.self_link
      region    = subnet.region
      cidr      = subnet.ip_cidr_range
      secondary_ranges = {
        pods     = "${name}-pods"
        services = "${name}-services"
      }
    }
  }
}

output "nat_router_name" {
  description = "Cloud Router name."
  value       = google_compute_router.nat_router.name
}

output "nat_name" {
  description = "Cloud NAT gateway name."
  value       = google_compute_router_nat.nat.name
}

output "nat_ip" {
  description = "Static external IP used for private-node egress (the only platform egress address)."
  value       = google_compute_address.nat.address
}
