# Tests for the fleet module.
# Run from terraform/modules/fleet: terraform test
# The google provider is mocked: no GCP contact.

mock_provider "google" {}

variables {
  project_id = "cycleft-517515"

  # One zonal and one regional cluster.
  clusters = {
    development = {
      name     = "development"
      location = "us-central1-a"
    }
    prodregional = {
      name     = "prodregional"
      location = "us-central1"
    }
  }
}

# Every cluster gets a membership with a correctly-formed resource link.
run "membership_resource_links" {
  command = plan

  assert {
    condition     = length(keys(google_gke_hub_membership.member)) == 2
    error_message = "There must be one membership per cluster."
  }

  assert {
    condition     = output.memberships["development"].resource_link == "//container.googleapis.com/projects/cycleft-517515/locations/us-central1-a/clusters/development"
    error_message = "Zonal clusters must use their zone in the resource link."
  }

  assert {
    condition     = output.memberships["prodregional"].resource_link == "//container.googleapis.com/projects/cycleft-517515/locations/us-central1/clusters/prodregional"
    error_message = "Regional clusters must use their region in the resource link."
  }
}

# Memberships live in the cluster's REGION, never the zone, never 'global'.
run "membership_locations_are_regions" {
  command = plan

  assert {
    condition     = output.memberships["development"].location == "us-central1"
    error_message = "A zonal cluster's membership must be registered in its region."
  }

  assert {
    condition     = output.memberships["prodregional"].location == "us-central1"
    error_message = "A regional cluster's membership must be registered in its region."
  }

  assert {
    condition = alltrue([
      for name, m in output.memberships : m.location != "global"
    ])
    error_message = "Memberships must use regional locations for consistency with the mesh fleet API."
  }
}

# The OIDC issuer must be a single-prefixed URL (regression guard against
# doubling the //container.googleapis.com prefix).
run "issuer_url_format" {
  command = plan

  assert {
    condition     = strcontains(output.memberships["development"].resource_link, "//container.googleapis.com/projects/")
    error_message = "Resource link sanity check."
  }

  assert {
    condition = alltrue([
      for name, m in output.memberships :
      startswith(m.resource_link, "//container.googleapis.com/") &&
      !strcontains(m.resource_link, "https://")
    ])
    error_message = "Resource links use the //container.googleapis.com/... scheme."
  }

  assert {
    condition     = output.memberships["development"].issuer == "https://container.googleapis.com/v1/projects/cycleft-517515/locations/us-central1-a/clusters/development"
    error_message = "Issuer URL must be exactly https://container.googleapis.com/v1/projects/... with no doubled prefix."
  }

  assert {
    condition = alltrue([
      for name, m in output.memberships :
      !strcontains(m.issuer, "//container.googleapis.com//")
    ])
    error_message = "Issuer must never contain a doubled provider prefix."
  }
}
