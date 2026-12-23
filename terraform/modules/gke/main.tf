# =============================================================================
# GKE module: one private, fleet-ready cluster per entry of var.clusters.
#
# Reusability contract: nothing here knows cluster names — everything is keyed
# by var.clusters, so permanent and additional clusters are provisioned
# identically (add a map entry, get a cluster).
#
# Stage 3 contract honored: every node pool carries the network tag
# "gke-nodes" (firewall rules in the networking module target it).
# =============================================================================

locals {
  # GKE per-node pod CIDR block size implied by max_pods_per_node
  # (mirrors the arithmetic in terraform/locals.tf; kept in sync via the
  # max_pods_per_node variable validation).
  node_pod_block_prefix = var.max_pods_per_node == 110 ? 24 : 25

  # Regional detection: a location with two hyphen-separated parts
  # ("us-central1") is a region; three parts ("us-central1-a") is a zone.
  # For regional node pools, min/max node_count are PER ZONE (a max of 2 would
  # mean 2 x zones nodes). We therefore use total_min/total_max_node_count for
  # regional pools so that max_node_count always means TOTAL nodes — keeping
  # the root pod-capacity arithmetic (nodes vs pod-range node blocks) uniform
  # and safe for both profiles.
  is_regional = {
    for name, cfg in var.clusters : name => length(split("-", cfg.location)) == 2
  }

  # Least-privilege roles for node service accounts. Artifact Registry read
  # access is granted by the security module (Stage 6) once the registry
  # exists — deliberately not granted here.
  #
  # roles/container.defaultNodeServiceAccount (GA) is Google's replacement for
  # the broad default Compute SA permissions: it carries exactly what a node
  # needs to register and operate (logging.logEntries.create,
  # monitoring.metricDescriptors.*, monitoring.timeSeries.*,
  # autoscaling.sites.writeMetrics). The extra roles below remain for
  # monitoring correlation (viewer) and resource-metadata writing, per
  # Google's custom-node-SA guidance.
  node_roles = [
    "roles/container.defaultNodeServiceAccount",
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/monitoring.viewer",
    "roles/stackdriver.resourceMetadata.writer",
  ]
}

# --- Guard: every cluster must have a subnet and a control-plane CIDR --------

resource "terraform_data" "cluster_network_completeness" {
  input = {
    clusters     = keys(var.clusters)
    subnets      = keys(var.subnets)
    controlplane = keys(var.control_plane_cidrs)
  }

  lifecycle {
    precondition {
      condition     = length(setsubtract(keys(var.clusters), keys(var.subnets))) == 0
      error_message = "Missing subnet for cluster(s): ${join(", ", setsubtract(keys(var.clusters), keys(var.subnets)))}."
    }

    precondition {
      condition     = length(setsubtract(keys(var.clusters), keys(var.control_plane_cidrs))) == 0
      error_message = "Missing control-plane CIDR for cluster(s): ${join(", ", setsubtract(keys(var.clusters), keys(var.control_plane_cidrs)))}."
    }
  }
}

# --- Per-cluster node service accounts (least privilege, no default SA) ------

resource "google_service_account" "nodes" {
  for_each = var.clusters

  project      = var.project_id
  account_id   = "gke-nodes-${each.key}"
  display_name = "GKE node service account for ${each.key} (least privilege)"
  description  = "Node SA for the ${each.key} cluster. Created by Terraform; roles granted explicitly."
}

resource "google_project_iam_member" "node_roles" {
  for_each = {
    for pair in setproduct(keys(var.clusters), local.node_roles) :
    "${pair[0]}-${replace(pair[1], "/", "-")}" => pair
  }

  project = var.project_id
  role    = each.value[1]
  member  = "serviceAccount:${google_service_account.nodes[each.value[0]].email}"

  depends_on = [google_service_account.nodes]
}

# --- Clusters -----------------------------------------------------------------

resource "google_container_cluster" "cluster" {
  for_each = var.clusters

  name     = each.key
  project  = var.project_id
  location = each.value.location # zone -> zonal cluster, region -> regional cluster

  network    = var.network_name
  subnetwork = var.subnets[each.key].name

  # VPC-native (alias IP) clusters using the pre-allocated secondary ranges.
  ip_allocation_policy {
    cluster_secondary_range_name  = var.subnets[each.key].secondary_ranges.pods
    services_secondary_range_name = var.subnets[each.key].secondary_ranges.services
  }

  # Private nodes: no node ever gets a public IP. Control plane stays public
  # but restricted to authorized networks (ADR-0007); flip
  # enable_private_endpoint = true for the full-private hardening step.
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
    master_ipv4_cidr_block  = var.control_plane_cidrs[each.key]
  }

  # ADR-0007 amendment: with authorized_networks = [] the block is OMITTED
  # entirely (an enabled-but-empty config would deny every source). The
  # control plane is then Google-managed-public: TLS + IAM + audit logs.
  dynamic "master_authorized_networks_config" {
    for_each = length(var.authorized_networks) > 0 ? [1] : []
    content {
      dynamic "cidr_blocks" {
        for_each = var.authorized_networks
        content {
          cidr_block   = cidr_blocks.value
          display_name = "authorized-${replace(cidr_blocks.value, "/[^a-zA-Z0-9]/", "-")}"
        }
      }
    }
  }

  # Dataplane V2: eBPF-based networking with built-in NetworkPolicy
  # enforcement and richer telemetry. The legacy network_policy addon block is
  # deliberately NOT set (mutually exclusive with Dataplane V2).
  datapath_provider = "ADVANCED_DATAPATH"

  # Release channel drives master + node auto-upgrades (no manual version
  # pinning; RAPID on development acts as the fleet's early-adopter channel).
  release_channel {
    channel = each.value.release_channel
  }

  # Pod density: pinned explicitly to keep the Stage 3 pod-capacity arithmetic
  # truthful (110 pods/node -> /24 pod block per node).
  default_max_pods_per_node = var.max_pods_per_node

  # Workload Identity: workloads assume GSA roles via Kubernetes SAs.
  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  # Full-fidelity telemetry (mesh observability depends on this).
  logging_config {
    enable_components = ["SYSTEM_COMPONENTS", "WORKLOADS"]
  }
  monitoring_config {
    enable_components = ["SYSTEM_COMPONENTS", "APISERVER", "SCHEDULER", "CONTROLLER_MANAGER", "DEPLOYMENT", "STATEFULSET", "DAEMONSET"]
  }

  # Cost allocation labels in billing exports (cost-awareness requirement).
  cost_management_config {
    enabled = true
  }

  # Binary Authorization: every cluster enforces the project singleton policy.
  # Phase 0 of the bootstrap (ADR-0006) keeps the policy at ALWAYS_ALLOW, so
  # this is behavior-neutral until the CI attestation pipeline proves out and
  # the policy flips via the security module's binary_authz_enforce variable.
  binary_authorization {
    evaluation_mode = "PROJECT_SINGLETON_POLICY_ENFORCE"
  }

  resource_labels = each.value.labels

  deletion_protection = each.value.deletion_protection

  # Modern GKE (>= 1.36.4) pattern: initial_node_count = 0 creates the
  # cluster with an empty default pool; the explicit, tagged, autoscaling
  # pool below provides all nodes. (remove_default_node_pool is deprecated.)
  initial_node_count = 0

  depends_on = [terraform_data.cluster_network_completeness]
}

# --- Node pools ----------------------------------------------------------------

resource "google_container_node_pool" "nodes" {
  for_each = var.clusters

  name     = "${each.key}-pool"
  project  = var.project_id
  location = google_container_cluster.cluster[each.key].location
  cluster  = google_container_cluster.cluster[each.key].name

  # Regional pools start empty: nodes come from the autoscaler under TOTAL
  # min/max semantics (a regional pool with initial_node_count = N would
  # create N nodes PER ZONE at start, which could exceed the pod-range node
  # capacity before autoscaling even applies).
  initial_node_count = local.is_regional[each.key] ? 0 : each.value.node_count

  node_count = (!local.is_regional[each.key] && !each.value.autoscaling) ? each.value.node_count : null

  dynamic "autoscaling" {
    for_each = each.value.autoscaling ? [1] : []
    content {
      # Zonal: per-zone counts (identical to totals for a single zone).
      min_node_count = local.is_regional[each.key] ? null : each.value.min_node_count
      max_node_count = local.is_regional[each.key] ? null : each.value.max_node_count

      # Regional: TOTAL counts across all zones — this is what keeps the
      # pod-capacity rule ("/23 supports at most 2 nodes at 110 pods/node")
      # true regardless of how many zones the region spans.
      total_min_node_count = local.is_regional[each.key] ? each.value.min_node_count : null
      total_max_node_count = local.is_regional[each.key] ? each.value.max_node_count : null

      location_policy = "BALANCED"
    }
  }

  management {
    auto_repair  = true
    auto_upgrade = true # redundant with release channels, but explicit
  }

  # Surge strategy is adaptive, driven by pod-CIDR headroom computed at the
  # root (surge nodes consume a /24 pod block each; regional pools surge per
  # zone):
  #   surge allowed    -> max_surge = 1, max_unavailable = 0 (create-before-drain)
  #   capacity-tight   -> max_surge = 0, max_unavailable = 1 (drain-before-create)
  upgrade_settings {
    max_surge       = each.value.upgrade_surge_allowed ? 1 : 0
    max_unavailable = each.value.upgrade_surge_allowed ? 0 : 1
  }

  node_config {
    machine_type = each.value.machine_type
    disk_type    = "pd-balanced"
    disk_size_gb = var.node_disk_size_gb
    image_type   = "COS_CONTAINERD"

    # Least-privilege node identity (not the Compute default SA).
    service_account = google_service_account.nodes[each.key].email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    # Stage 3 firewall contract: cross-cluster, mesh, and health-check rules
    # target this tag.
    tags = ["gke-nodes"]

    labels = {
      for k, v in each.value.labels : k => v
    }

    metadata = {
      disable-legacy-endpoints = "true"
    }

    # Workload Identity on the node pool (required for in-cluster WIF).
    workload_metadata_config {
      mode = "GKE_METADATA"
    }
  }

  depends_on = [
    google_container_cluster.cluster,
    google_project_iam_member.node_roles,
  ]
}
