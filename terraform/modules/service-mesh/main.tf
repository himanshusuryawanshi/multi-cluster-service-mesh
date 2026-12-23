# =============================================================================
# service-mesh module: managed Cloud Service Mesh via the fleet API
# (ADR-0003, verified against cloud.google.com/service-mesh/docs in Stages 1/3).
#
# Architecture: managed control plane with Istio APIs. Google selects the
# TRAFFIC_DIRECTOR implementation for new users (managed ISTIOD is deprecated);
# we set management = MANAGEMENT_AUTOMATIC and do NOT pin control_plane — the
# implementation is verified post-apply via `gcloud container fleet mesh
# describe` (implementation field must read TRAFFIC_DIRECTOR).
#
# What this module does NOT do (deliberately):
#   - Namespace injection: applied per-namespace via the istio-injection=enabled
#     label, managed by Config Sync (Stages 8/10) — not by this module.
#   - mTLS modes / AuthorizationPolicy / traffic routing: Istio CRs, delivered
#     through Config Sync (Stage 10).
#   - Cross-cluster firewall ports: Stage 3 (allow-mesh, 15001-15090).
# =============================================================================

resource "google_gke_hub_feature" "servicemesh" {
  project  = var.project_id
  name     = "servicemesh"
  location = "global"

  # No fleet_default_member_config: enabling fleet-level defaults requires GKE
  # Enterprise (anthos.googleapis.com). Per-cluster configuration (below)
  # avoids that dependency (verified in the provisioning doc).
}

resource "google_gke_hub_feature_membership" "mesh" {
  for_each = var.memberships

  project    = var.project_id
  feature    = google_gke_hub_feature.servicemesh.name
  location   = "global" # feature memberships live at fleet scope
  membership = each.value.membership_id

  # The memberships themselves are regional (fleet module); disambiguate for
  # regional membership lookups.
  membership_location = each.value.location

  mesh {
    # Google provisions and continuously manages the control plane (and can
    # manage data-plane proxy upgrades). New-user implementation: TRAFFIC_DIRECTOR.
    management = "MANAGEMENT_AUTOMATIC"
  }
}
