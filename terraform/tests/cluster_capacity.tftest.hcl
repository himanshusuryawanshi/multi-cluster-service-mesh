# Root-level tests: cluster pod-capacity guards.
# Run from terraform/: terraform test
# The google provider is mocked: no GCP contact.

mock_provider "google" {}

variables {
  project_id          = "test-project"
  region              = "us-central1"
  zone                = "us-central1-a"
  authorized_networks = ["203.0.113.10/32"]
}

# GKE allocation arithmetic (documented): /24 pod block per node at 110
# pods/node; /25 at 64. Node capacity = 2^(block prefix - pod range prefix).
run "capacity_arithmetic_is_per_node_block_not_ip_count" {
  command = plan

  assert {
    condition     = local.pod_range_node_capacity["development"] == 8 # /21 = 8 x /24 blocks
    error_message = "A /21 pod range at 110 pods/node must support exactly 8 nodes (8 x /24 node blocks)."
  }

  assert {
    condition     = local.max_pods_per_node == 110 && local.node_pod_block_prefix == 24
    error_message = "The default allocation must be 110 pods/node -> /24 per node."
  }
}

# Invalid: an additional cluster's /23 pod range holds only TWO /24 node
# blocks at 110 pods/node — a four-node cluster must NOT pass, even though the
# /23 contains 510 IP addresses.
run "additional_cluster_four_nodes_over_capacity_fails" {
  command = plan

  variables {
    additional_clusters = {
      analytics = {
        location       = "us-central1-a"
        environment    = "analytics"
        machine_type   = "e2-small"
        node_count     = 2
        max_node_count = 4 # /23 = 2 node blocks -> must fail
      }
    }
  }

  # The variable validation (<= 2 nodes) fires first and aborts planning
  # before the root precondition is evaluated, so only the variable is
  # reported as failed. The precondition itself is exercised by the locals
  # capacity assertions in the passing runs below.
  expect_failures = [var.additional_clusters]
}

# Valid: an additional cluster at the true capacity limit (2 node blocks).
run "additional_cluster_two_nodes_at_capacity_passes" {
  command = plan

  variables {
    additional_clusters = {
      analytics = {
        location       = "us-central1-a"
        environment    = "analytics"
        machine_type   = "e2-small"
        node_count     = 1
        max_node_count = 2
      }
    }
  }

  assert {
    condition     = local.pod_range_node_capacity["analytics"] == 2
    error_message = "A /23 pod range at 110 pods/node must support exactly 2 nodes."
  }

  assert {
    condition     = local.cluster_networks["analytics"].pods == "10.10.98.0/23"
    error_message = "The first additional cluster must receive pods range 10.10.98.0/23."
  }

  assert {
    condition     = local.cluster_networks["analytics"].subnet == "10.10.96.0/24"
    error_message = "The first additional cluster must receive node range 10.10.96.0/24."
  }
}

# Valid: permanent clusters have /21 pod ranges (8 node blocks), well above
# their planned autoscaling max of 2 nodes.
run "permanent_clusters_within_pod_capacity" {
  command = plan

  assert {
    condition = alltrue([
      for name in ["development", "staging", "production"] :
      local.clusters[name].max_node_count <= local.pod_range_node_capacity[name]
    ])
    error_message = "All permanent clusters must stay within their /21 pod-range capacity (8 nodes)."
  }
}

# Invalid: a REGIONAL additional cluster with max_node_count = 3 would host 3
# nodes TOTAL (module uses total_max_node_count) — more than the 2 node blocks
# its /23 pod range supports at 110 pods/node. Must fail.
run "regional_additional_cluster_over_pod_capacity_fails" {
  command = plan

  variables {
    additional_clusters = {
      analytics = {
        location       = "us-central1" # regional
        environment    = "analytics"
        machine_type   = "e2-small"
        node_count     = 1
        max_node_count = 3 # /23 = 2 node blocks -> must fail
      }
    }
  }

  expect_failures = [var.additional_clusters]
}

# Valid: a regional additional cluster at the true TOTAL capacity limit (2).
run "regional_additional_cluster_at_capacity_passes" {
  command = plan

  variables {
    additional_clusters = {
      analytics = {
        location       = "us-central1" # regional
        environment    = "analytics"
        machine_type   = "e2-small"
        node_count     = 1
        max_node_count = 2
      }
    }
  }

  assert {
    condition     = local.pod_range_node_capacity["analytics"] == 2
    error_message = "A /23 pod range at 110 pods/node supports exactly 2 nodes TOTAL."
  }

  # Regional surge is per zone (worst case +max_node_count): a /23 regional
  # cluster at max 2 would need 2 + 2 = 4 node blocks with surge — it must be
  # forced surge-free (2 <= 2).
  assert {
    condition     = local.upgrade_surge_allowed["analytics"] == false
    error_message = "A regional /23 cluster at max 2 must NOT use surge upgrades (per-zone surge worst case needs 4 node blocks, 2 available)."
  }
}

# Surge capacity: permanent clusters (/21 = 8 blocks, max 2, +1 zonal surge)
# have headroom for surge upgrades.
run "permanent_clusters_allow_surge_upgrades" {
  command = plan

  assert {
    condition = alltrue([
      for name in ["development", "staging", "production"] :
      local.upgrade_surge_allowed[name] == true
    ])
    error_message = "Permanent clusters (/21, max 2) must have headroom for surge upgrades (need 3 node blocks, have 8)."
  }
}

# A /23 additional cluster at max 2 has NO surge headroom (2 blocks, would need
# 3 with surge) — it must be forced to surge-free upgrades, which fit: 2 <= 2.
run "additional_cluster_at_capacity_upgrades_surge_free" {
  command = plan

  variables {
    additional_clusters = {
      testing = {
        location       = "us-central1-a"
        environment    = "testing"
        machine_type   = "e2-small"
        node_count     = 1
        max_node_count = 2
      }
    }
  }

  assert {
    condition     = local.upgrade_surge_allowed["testing"] == false
    error_message = "A /23 cluster at max 2 must NOT use surge upgrades (3 temporary node blocks needed, 2 available)."
  }

  assert {
    condition     = local.upgrade_temporary_nodes["testing"] == 3
    error_message = "Zonal surge math: 2 steady-state + 1 surge node."
  }
}

# A /23 additional cluster at max 1 DOES have surge headroom (1 + 1 = 2 <= 2).
run "additional_cluster_below_capacity_keeps_surge" {
  command = plan

  variables {
    additional_clusters = {
      testing = {
        location       = "us-central1-a"
        environment    = "testing"
        machine_type   = "e2-small"
        node_count     = 1
        max_node_count = 1
      }
    }
  }

  assert {
    condition     = local.upgrade_surge_allowed["testing"] == true
    error_message = "A /23 cluster at max 1 keeps surge upgrades (2 node blocks needed, 2 available)."
  }
}

# Zonal permanent clusters surge +1 node; the subnet-region derivation must
# return actual regions (regression guard for the slice(0,3) bug that made
# zones masquerade as regions).
run "zonal_surge_and_region_derivation" {
  command = plan

  variables {
    additional_clusters = {}
  }

  assert {
    condition     = local.surge_upgrade_extra_nodes["production"] == 1
    error_message = "The default production cluster is zonal: surge adds exactly 1 node."
  }

  assert {
    condition = alltrue([
      for name in ["development", "staging", "production"] :
      local.subnet_regions[name] == "us-central1"
    ])
    error_message = "Zonal cluster locations must derive to the region us-central1 (not the zone)."
  }
}
