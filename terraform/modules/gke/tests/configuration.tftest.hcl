# Tests for the gke module.
# Run from terraform/modules/gke: terraform test
# The google provider is mocked: these tests exercise validation logic and
# planned configuration only — no GCP contact.

mock_provider "google" {}

variables {
  project_id   = "test-project"
  network_name = "test-vpc"
  subnets = {
    development = {
      name             = "development-subnet"
      secondary_ranges = { pods = "development-pods", services = "development-services" }
    }
  }
  control_plane_cidrs = {
    development = "172.16.0.0/28"
  }
  clusters = {
    development = {
      environment           = "development"
      location              = "us-central1-a"
      machine_type          = "e2-small"
      node_count            = 1
      autoscaling           = true
      min_node_count        = 1
      max_node_count        = 2
      release_channel       = "RAPID"
      deletion_protection   = false
      upgrade_surge_allowed = true
      labels                = { environment = "development" }
    }
  }
}

# Every cluster's node SA must receive roles/container.defaultNodeServiceAccount
# (GA role carrying exactly the node-operation permissions Google defines).
run "default_node_service_account_role_granted" {
  command = plan

  assert {
    condition = alltrue([
      for name in keys(var.clusters) :
      contains(keys(google_project_iam_member.node_roles), "${name}-roles-container.defaultNodeServiceAccount")
    ])
    error_message = "Every cluster's node service account must be bound to roles/container.defaultNodeServiceAccount."
  }
}

# The complete expected role set is bound.
run "full_node_sa_role_set" {
  command = plan

  assert {
    condition = alltrue([
      for name in keys(var.clusters) :
      alltrue([
        for role in ["container.defaultNodeServiceAccount", "logging.logWriter", "monitoring.metricWriter", "monitoring.viewer", "stackdriver.resourceMetadata.writer"] :
        contains(keys(google_project_iam_member.node_roles), "${name}-roles-${role}")
      ])
    ])
    error_message = "Each node SA must have: container.defaultNodeServiceAccount, logging.logWriter, monitoring.metricWriter, monitoring.viewer, stackdriver.resourceMetadata.writer."
  }
}

# Zonal clusters use per-zone counts.
run "zonal_profile_uses_per_zone_counts" {
  command = plan

  assert {
    condition     = output.autoscaling_profile["development"].mode == "per-zone"
    error_message = "Zonal clusters must use per-zone min/max node counts."
  }

  assert {
    condition     = output.autoscaling_profile["development"].initial_node_count == 1
    error_message = "Zonal clusters start with node_count nodes."
  }
}

# Regional clusters use TOTAL counts across zones — this is the safety
# mechanism that keeps pod-range node capacity truthful (a /23 supports 2
# nodes TOTAL at 110 pods/node, regardless of zone count).
run "regional_profile_uses_total_counts" {
  command = plan

  variables {
    subnets = {
      prodregional = {
        name             = "prodregional-subnet"
        secondary_ranges = { pods = "prodregional-pods", services = "prodregional-services" }
      }
    }
    control_plane_cidrs = {
      prodregional = "172.16.1.0/28"
    }
    clusters = {
      prodregional = {
        environment           = "production"
        location              = "us-central1"
        machine_type          = "e2-small"
        node_count            = 1
        autoscaling           = true
        min_node_count        = 1
        max_node_count        = 2
        release_channel       = "REGULAR"
        deletion_protection   = true
        upgrade_surge_allowed = true
        labels                = {}
      }
    }
  }

  assert {
    condition     = output.autoscaling_profile["prodregional"].mode == "total-across-zones"
    error_message = "Regional clusters must use total_min/total_max_node_count so max_node_count means TOTAL nodes."
  }

  assert {
    condition     = output.autoscaling_profile["prodregional"].initial_node_count == 0
    error_message = "Regional pools must start empty (initial_node_count = 0) so creation cannot exceed pod capacity before autoscaling applies."
  }
}

# Invalid: a regional cluster without autoscaling would fall back to per-zone
# static counts and could exceed pod-range capacity. Must fail validation.
run "regional_static_pool_rejected" {
  command = plan

  variables {
    clusters = {
      prodregional = {
        environment           = "production"
        location              = "us-central1"
        machine_type          = "e2-small"
        node_count            = 2
        autoscaling           = false
        min_node_count        = 2
        max_node_count        = 2
        release_channel       = "REGULAR"
        deletion_protection   = true
        upgrade_surge_allowed = true
        labels                = {}
      }
    }
  }

  expect_failures = [var.clusters]
}

# Invalid: open-internet authorized network must never pass.
run "open_authorized_network_rejected" {
  command = plan

  variables {
    authorized_networks = ["0.0.0.0/0"]
  }

  expect_failures = [var.authorized_networks]
}

# Surge-capable cluster (root computed pod-range headroom): create-before-drain.
run "surge_upgrade_profile_when_headroom_exists" {
  command = plan

  assert {
    condition     = output.upgrade_profile["development"].max_surge == 1 && output.upgrade_profile["development"].max_unavailable == 0
    error_message = "A cluster with pod-range headroom must use max_surge = 1 / max_unavailable = 0."
  }

  assert {
    condition     = output.upgrade_profile["development"].strategy == "surge (create-before-drain)"
    error_message = "Strategy label must reflect surge mode."
  }
}

# Capacity-tight cluster: surge-free (drain-before-create) — no extra pod
# blocks needed during upgrades.
run "surge_free_upgrade_profile_when_capacity_tight" {
  command = plan

  variables {
    clusters = {
      tiny = {
        environment           = "testing"
        location              = "us-central1-a"
        machine_type          = "e2-small"
        node_count            = 1
        autoscaling           = true
        min_node_count        = 1
        max_node_count        = 2
        release_channel       = "REGULAR"
        deletion_protection   = false
        upgrade_surge_allowed = false # /23 pod range at max 2: no surge headroom
        labels                = {}
      }
    }
    subnets = {
      tiny = {
        name             = "tiny-subnet"
        secondary_ranges = { pods = "tiny-pods", services = "tiny-services" }
      }
    }
    control_plane_cidrs = {
      tiny = "172.16.9.0/28"
    }
  }

  assert {
    condition     = output.upgrade_profile["tiny"].max_surge == 0 && output.upgrade_profile["tiny"].max_unavailable == 1
    error_message = "A capacity-tight cluster must upgrade surge-free: max_surge = 0 / max_unavailable = 1."
  }
}
