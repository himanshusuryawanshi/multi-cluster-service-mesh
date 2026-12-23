locals {
  # ---------------------------------------------------------------------------
  # Naming and labels
  # ---------------------------------------------------------------------------
  name_prefix = "mesh"

  common_labels = {
    managed-by  = "terraform"
    project     = "mesh-governance"
    environment = null # set per cluster below
  }

  # ---------------------------------------------------------------------------
  # Permanent primary clusters (docs/adr/ADR-0001-cluster-topology-and-sizing.md)
  # ---------------------------------------------------------------------------
  # deletion_protection is true only for production: an accidental
  # `terraform destroy` fails against a protected cluster unless the flag is
  # explicitly flipped in a reviewed change. dev/staging stay unprotected so
  # the learning workflow can tear them down cheaply.
  primary_clusters = {
    development = {
      environment         = "development"
      location            = "us-central1-a"
      machine_type        = "e2-small"
      node_count          = 1
      autoscaling         = true
      min_node_count      = 1
      max_node_count      = 2
      # RAPID postponed (ADR-0001 amendment, Stage 12): managed CSM
      # provisioning on the rapid channel failed repeatedly with Google-side
      # internal errors in this project; REGULAR is proven on staging/production.
      release_channel     = "REGULAR"
      deletion_protection = false
      labels              = {}
    }

    staging = {
      environment         = "staging"
      location            = "us-central1-b"
      machine_type        = "e2-small"
      node_count          = 1
      autoscaling         = true
      min_node_count      = 1
      max_node_count      = 2
      release_channel     = "REGULAR"
      deletion_protection = false
      labels              = {}
    }

    production = {
      environment         = "production"
      location            = "us-central1-c"
      machine_type        = "e2-small"
      node_count          = 1
      autoscaling         = true
      min_node_count      = 1
      max_node_count      = 2
      release_channel     = "REGULAR"
      deletion_protection = true
      labels              = {}
    }
  }

  # ---------------------------------------------------------------------------
  # Merged cluster map: the single source consumed by the gke, fleet, and
  # service-mesh modules. Additional clusters therefore join the fleet and the
  # mesh automatically (ADR-0004).
  # ---------------------------------------------------------------------------
  clusters = merge(
    local.primary_clusters,
    {
      for name, cfg in var.additional_clusters : name => {
        environment         = coalesce(cfg.environment, name)
        location            = cfg.location
        machine_type        = cfg.machine_type
        node_count          = cfg.node_count
        autoscaling         = cfg.autoscaling
        min_node_count      = coalesce(cfg.min_node_count, cfg.node_count)
        max_node_count      = coalesce(cfg.max_node_count, cfg.node_count)
        release_channel     = cfg.release_channel
        deletion_protection = false # only permanent production is protected
        labels              = cfg.labels
      }
    }
  )

  cluster_labels = {
    for name, cfg in local.clusters : name => merge(
      local.common_labels,
      { environment = cfg.environment },
      cfg.labels
    )
  }

  # ---------------------------------------------------------------------------
  # IP allocation (docs/networking.md). Verified non-overlapping in Stage 1.
  # Consumed by the networking module (Stage 3).
  # ---------------------------------------------------------------------------
  vpc_name = "${local.name_prefix}-vpc"
  vpc_cidr = "10.10.0.0/16"

  # Region each cluster's subnet lives in. A region ("us-central1") has two
  # hyphen-separated parts; a zone ("us-central1-a") has three — keep the
  # FIRST TWO parts to derive the region. (Regression guard: an earlier
  # version sliced 0..3, silently returning the zone as the "region".)
  subnet_regions = {
    for name, cfg in local.clusters : name =>
    length(split("-", cfg.location)) > 2
    ? join("-", slice(split("-", cfg.location), 0, 2))
    : cfg.location
  }

  primary_networks = {
    development = {
      subnet        = "10.10.0.0/22"
      pods          = "10.10.8.0/21"
      services      = "10.10.16.0/22"
      control_plane = "172.16.0.0/28"
    }
    staging = {
      subnet        = "10.10.32.0/22"
      pods          = "10.10.40.0/21"
      services      = "10.10.48.0/22"
      control_plane = "172.16.1.0/28"
    }
    production = {
      subnet        = "10.10.64.0/22"
      pods          = "10.10.72.0/21"
      services      = "10.10.80.0/22"
      control_plane = "172.16.2.0/28"
    }
  }

  additional_network_pool = "10.10.96.0/19" # room for 8 clusters, /22 each

  # Deterministic allocation: index i (by sorted name) carves a /22 into
  # nodes /24, services /24 and pods /23, plus control plane 172.16.{3+i}.0/28.
  # Adding a cluster appends the next index; removing one leaves a harmless gap.
  additional_networks = {
    for i, name in sort(keys(var.additional_clusters)) : name => {
      subnet        = cidrsubnet(local.additional_network_pool, 5, i * 4) # nodes /24
      services      = cidrsubnet(local.additional_network_pool, 5, i * 4 + 1)
      pods          = cidrsubnet(local.additional_network_pool, 4, i * 2 + 1) # /23 (upper half of the /22)
      control_plane = format("172.16.%d.0/28", 3 + i)
    }
  }

  cluster_networks = merge(local.primary_networks, local.additional_networks)

  # ---------------------------------------------------------------------------
  # Pod CIDR capacity — GKE documented per-node allocation rules.
  # GKE carves a pod CIDR block PER NODE out of the cluster's pod range:
  #   110 pods/node (GKE default) -> /24 per node
  #   64 pods/node                -> /25 per node
  # Node capacity of a pod range = 2^(per-node block prefix - pod range prefix).
  # It is NOT total pod IPs divided by pods-per-node (a /23 holds 510 IPs, but
  # only two /24 node blocks).
  # ---------------------------------------------------------------------------
  max_pods_per_node     = 110 # must match the Stage 4 GKE setting (GKE default)
  node_pod_block_prefix = 24  # the /24 GKE allocates per node at 110 pods/node

  # Per-cluster node capacity implied by the pod range prefix.
  pod_range_node_capacity = {
    for name, net in local.cluster_networks : name =>
    pow(2, local.node_pod_block_prefix - tonumber(split("/", net.pods)[1]))
  }

  # Human-readable violations consumed by the blocking precondition in main.tf.
  pod_capacity_violations = [
    for name, cfg in local.clusters :
    format(
      "%s: max_node_count = %d exceeds pod-range capacity %d (pod range %s, /%d per node at %d pods/node)",
      name, cfg.max_node_count, local.pod_range_node_capacity[name],
      local.cluster_networks[name].pods, local.node_pod_block_prefix, local.max_pods_per_node
    )
    if cfg.max_node_count > local.pod_range_node_capacity[name]
  ]

  # ---------------------------------------------------------------------------
  # Surge-upgrade capacity. Surge upgrade nodes consume a pod CIDR block each,
  # exactly like steady-state nodes. With max_surge = 1:
  #   zonal pools   -> +1 temporary node during upgrades
  #   regional pools -> surge is PER ZONE; worst case each node sits in its own
  #                     zone, so up to +max_node_count temporary nodes.
  # A cluster may use surge upgrades only if its pod range can host the
  # temporary node count; capacity-tight clusters (e.g. a /23 additional
  # cluster at max 2) fall back to surge-free upgrades
  # (max_surge = 0, max_unavailable = 1) which need no extra pod blocks.
  # ---------------------------------------------------------------------------
  surge_upgrade_extra_nodes = {
    for name, cfg in local.clusters : name =>
    cfg.location == local.subnet_regions[name] ? cfg.max_node_count : 1
  }

  upgrade_temporary_nodes = {
    for name, cfg in local.clusters : name =>
    cfg.max_node_count + local.surge_upgrade_extra_nodes[name]
  }

  upgrade_surge_allowed = {
    for name, cfg in local.clusters : name =>
    local.pod_range_node_capacity[name] >= local.upgrade_temporary_nodes[name]
  }

  # ---------------------------------------------------------------------------
  # APIs enabled at the project level. Added stage-gated: Stage 2 (foundation),
  # Stage 6 (security), Stage 7 (mesh — transitively enables meshconfig, meshca,
  # trafficdirector, networkservices, networksecurity, connectgateway).
  # ---------------------------------------------------------------------------
  required_apis = [
    "binaryauthorization.googleapis.com",
    "cloudkms.googleapis.com",
    "anthosconfigmanagement.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "compute.googleapis.com",
    "containeranalysis.googleapis.com",
    "container.googleapis.com",
    "gkehub.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "logging.googleapis.com",
    "mesh.googleapis.com",
    "monitoring.googleapis.com",
    "serviceusage.googleapis.com",
    "storage.googleapis.com",
  ]
}
