# =============================================================================
# Fleet module: registers every cluster as a member of the GKE Fleet hosted in
# this project (ADR-0004).
#
# Boundary: this module owns MEMBERSHIPS only. Fleet-level features
# (servicemesh, configmanagement) are owned by their consumer modules
# (service-mesh, config-management) so that feature settings live next to the
# code that depends on them. Cloud Service Mesh endpoint discovery is enabled
# by the mesh enrollment, not here.
#
# Reusability contract: no cluster names — memberships follow var.clusters,
# so additional clusters join the fleet automatically.
# =============================================================================

locals {
  # Membership location: GKE cluster memberships are registered in the
  # cluster's REGION (a zonal cluster's membership lives in its region).
  # Derivation mirrors terraform/locals.tf: a region has two hyphen-separated
  # parts, a zone has three.
  membership_location = {
    for name, cfg in var.clusters : name =>
    length(split("-", cfg.location)) > 2
    ? join("-", slice(split("-", cfg.location), 0, 2))
    : cfg.location
  }

  # Fully-qualified cluster resource link used by the membership endpoint.
  resource_link = {
    for name, cfg in var.clusters : name =>
    "//container.googleapis.com/projects/${var.project_id}/locations/${cfg.location}/clusters/${name}"
  }

  # OIDC issuer URL — note the single "v1/projects/..." path (no double
  # provider prefix; regression-tested).
  issuer_url = {
    for name, cfg in var.clusters : name =>
    "https://container.googleapis.com/v1/projects/${var.project_id}/locations/${cfg.location}/clusters/${name}"
  }
}

resource "google_gke_hub_membership" "member" {
  for_each = var.clusters

  membership_id = each.key
  project       = var.project_id
  location      = local.membership_location[each.key]

  endpoint {
    gke_cluster {
      resource_link = local.resource_link[each.key]
    }
  }

  # OIDC issuer for cluster identity within the fleet.
  authority {
    issuer = local.issuer_url[each.key]
  }
}
