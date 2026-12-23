# Tests for the service-mesh module.
# Run from terraform/modules/service-mesh: terraform test
# The google provider is mocked: no GCP contact.

mock_provider "google" {}

variables {
  project_id = "cycleft-517515"
  memberships = {
    development = { membership_id = "development", location = "us-central1" }
    staging     = { membership_id = "staging", location = "us-central1" }
    production  = { membership_id = "production", location = "us-central1" }
  }
}

# The servicemesh fleet feature exists at fleet scope.
run "servicemesh_feature" {
  command = plan

  assert {
    condition     = google_gke_hub_feature.servicemesh.name == "servicemesh"
    error_message = "Feature name must be servicemesh."
  }

  assert {
    condition     = google_gke_hub_feature.servicemesh.location == "global"
    error_message = "The mesh fleet feature must be enabled at global (fleet) scope."
  }

  assert {
    # No fleet_default_member_config: it would require GKE Enterprise.
    condition     = length(google_gke_hub_feature.servicemesh.fleet_default_member_config) == 0
    error_message = "Fleet default member config must NOT be set (requires GKE Enterprise; per-cluster config is used)."
  }
}

# Every membership gets managed Cloud Service Mesh.
run "mesh_enrollment_per_membership" {
  command = plan

  assert {
    condition     = length(keys(google_gke_hub_feature_membership.mesh)) == 3
    error_message = "Every fleet membership must have a mesh feature membership."
  }

  assert {
    condition = alltrue([
      for name, fm in google_gke_hub_feature_membership.mesh : fm.mesh[0].management == "MANAGEMENT_AUTOMATIC"
    ])
    error_message = "management must be MANAGEMENT_AUTOMATIC on every membership (Google-managed control plane)."
  }

  assert {
    condition = alltrue([
      for name, fm in google_gke_hub_feature_membership.mesh : coalesce(fm.mesh[0].control_plane, "unset") == "unset"
    ])
    error_message = "control_plane must NOT be pinned — Google selects TRAFFIC_DIRECTOR for new users; verify post-apply via fleet mesh describe."
  }

  assert {
    condition     = google_gke_hub_feature_membership.mesh["development"].membership_location == "us-central1"
    error_message = "Membership locations must be regional (disambiguates regional memberships)."
  }
}
