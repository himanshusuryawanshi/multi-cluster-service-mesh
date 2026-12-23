# Tests for the networking module's blocking CIDR validation.
# Run from terraform/modules/networking: terraform test
# The google provider is mocked: these tests exercise validation logic only
# and never contact GCP.

mock_provider "google" {}

variables {
  project_id = "test-project"
  region     = "us-central1"
  vpc_name   = "test-vpc"
  vpc_cidr   = "10.10.0.0/16"
}

# The real, valid allocation from docs/networking.md.
run "valid_allocation_passes" {
  command = plan

  variables {
    subnets = {
      development = {
        cidr     = "10.10.0.0/22"
        pods     = "10.10.8.0/21"
        services = "10.10.16.0/22"
      }
      staging = {
        cidr     = "10.10.32.0/22"
        pods     = "10.10.40.0/21"
        services = "10.10.48.0/22"
      }
      production = {
        cidr     = "10.10.64.0/22"
        pods     = "10.10.72.0/21"
        services = "10.10.80.0/22"
      }
    }
    reserved_ranges = {
      "development-control-plane" = "172.16.0.0/28"
      "staging-control-plane"     = "172.16.1.0/28"
      "production-control-plane"  = "172.16.2.0/28"
    }
  }

  assert {
    condition     = length(local.overlapping_pairs) == 0
    error_message = "The documented valid allocation must produce no overlapping pairs."
  }
}

# Adjacent ranges with a shared boundary edge are NOT overlapping.
# Uses the minimum valid sizes (nodes /24, pods /23, services /24).
run "adjacent_ranges_pass" {
  command = plan

  variables {
    subnets = {
      a = {
        cidr     = "10.10.0.0/24"
        pods     = "10.10.2.0/23"
        services = "10.10.1.0/24"
      }
    }
  }

  assert {
    condition     = length(local.overlapping_pairs) == 0
    error_message = "Adjacent (non-overlapping) ranges must pass."
  }
}

# Invalid: development pods range overlaps staging pods range.
run "overlapping_pod_ranges_fail" {
  command = plan

  variables {
    subnets = {
      development = {
        cidr     = "10.10.0.0/22"
        pods     = "10.10.8.0/21"
        services = "10.10.16.0/22"
      }
      staging = {
        cidr     = "10.10.32.0/22"
        pods     = "10.10.14.0/23" # inside development's pods /21
        services = "10.10.48.0/22"
      }
    }
  }

  expect_failures = [terraform_data.cidr_validation]
}

# Invalid: a secondary (services) range overlaps a primary (nodes) range.
run "services_overlapping_nodes_fail" {
  command = plan

  variables {
    subnets = {
      a = {
        cidr     = "10.10.0.0/22"
        pods     = "10.10.8.0/21"
        services = "10.10.2.0/24" # inside the nodes /22
      }
    }
  }

  expect_failures = [terraform_data.cidr_validation]
}

# Invalid: a control-plane (reserved) range overlaps a pods range.
run "control_plane_overlapping_pods_fail" {
  command = plan

  variables {
    subnets = {
      a = {
        cidr     = "10.10.0.0/22"
        pods     = "10.10.8.0/21"
        services = "10.10.16.0/22"
      }
    }
    reserved_ranges = {
      "a-control-plane" = "10.10.9.0/28" # inside the pods /21
    }
  }

  expect_failures = [terraform_data.cidr_validation]
}

# Invalid: pod range too small for GKE (/24 < /23 minimum).
run "undersized_pod_range_fails_size_validation" {
  command = plan

  variables {
    subnets = {
      a = {
        cidr     = "10.10.0.0/22"
        pods     = "10.10.8.0/24"
        services = "10.10.16.0/22"
      }
    }
  }

  expect_failures = [var.subnets]
}

# Positive: the additional-cluster allocation shape (nodes /24, services /24,
# pods /23) is valid at the module's enforced minimums.
run "additional_cluster_shape_passes" {
  command = plan

  variables {
    subnets = {
      analytics = {
        cidr     = "10.10.96.0/24"
        pods     = "10.10.98.0/23"
        services = "10.10.97.0/24"
      }
    }
  }

  assert {
    condition     = length(local.overlapping_pairs) == 0
    error_message = "The additional-cluster allocation shape (nodes /24, services /24, pods /23) must pass."
  }
}

# The error message names the conflicting ranges.
run "overlap_error_names_conflicts" {
  command = plan

  variables {
    subnets = {
      development = {
        cidr     = "10.10.0.0/22"
        pods     = "10.10.8.0/21"
        services = "10.10.16.0/22"
      }
      staging = {
        cidr     = "10.10.32.0/22"
        pods     = "10.10.14.0/23"
        services = "10.10.48.0/22"
      }
    }
  }

  expect_failures = [terraform_data.cidr_validation]

  assert {
    condition     = contains(local.overlapping_pairs, "staging/pods overlaps development/pods")
    error_message = "The overlapping pair list must name the conflicting ranges explicitly."
  }
}
