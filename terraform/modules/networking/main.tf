# =============================================================================
# Networking module: dedicated custom VPC, one subnet per cluster with
# secondary pod/service ranges, Cloud Router + NAT for private-node egress,
# and the firewall rules documented in docs/networking.md.
#
# The existing `default` VPC of the project is never touched by this module.
# =============================================================================

# --- Locals: blocking CIDR overlap validation ---------------------------------
# Terraform (1.15) has no cidrcontains function, so overlap is tested
# arithmetically: convert each range's first and last host to an integer and
# check pairwise interval intersection. Unlike a `check` block (warning-only),
# the lifecycle precondition below FAILS plan/apply.

locals {
  # All ranges (nodes + pods + services + reserved/control-plane) flattened
  # for the overlap check.
  all_ranges = merge(
    {
      for name, s in var.subnets : "${name}/nodes" => [cidrhost(s.cidr, 0), cidrhost(s.cidr, -1)]
    },
    {
      for name, s in var.subnets : "${name}/pods" => [cidrhost(s.pods, 0), cidrhost(s.pods, -1)]
    },
    {
      for name, s in var.subnets : "${name}/services" => [cidrhost(s.services, 0), cidrhost(s.services, -1)]
    },
    {
      for name, cidr in var.reserved_ranges : name => [cidrhost(cidr, 0), cidrhost(cidr, -1)]
    }
  )

  # Dotted-quad -> 32-bit integer so bounds compare numerically, not lexically.
  all_ranges_int = {
    for name, bounds in local.all_ranges : name => [
      sum([for i, octet in split(".", bounds[0]) : tonumber(octet) * pow(256, 3 - i)]),
      sum([for i, octet in split(".", bounds[1]) : tonumber(octet) * pow(256, 3 - i)]),
    ]
  }

  overlapping_pairs = [
    for pair in setproduct(keys(local.all_ranges_int), keys(local.all_ranges_int)) :
    "${pair[0]} overlaps ${pair[1]}"
    if pair[0] != pair[1] &&
    local.all_ranges_int[pair[0]][0] <= local.all_ranges_int[pair[1]][1] &&
    local.all_ranges_int[pair[1]][0] <= local.all_ranges_int[pair[0]][1]
  ]
}

# BLOCKING validation. Preconditions abort plan/apply on failure (check blocks
# only warn). The input embeds the range map, so any change to any range
# re-evaluates the condition.
resource "terraform_data" "cidr_validation" {
  input = {
    ranges      = local.all_ranges_int
    overlapping = local.overlapping_pairs
  }

  lifecycle {
    precondition {
      condition     = length(local.overlapping_pairs) == 0
      error_message = "Overlapping CIDR ranges detected: ${join("; ", local.overlapping_pairs)}. See docs/networking.md for the allocation plan."
    }
  }
}

# --- VPC ----------------------------------------------------------------------

resource "google_compute_network" "vpc" {
  name                    = var.vpc_name
  project                 = var.project_id
  description             = "Dedicated VPC for the multi-cluster service mesh governance platform. Never peered; holds all GKE clusters (docs/networking.md)."
  auto_create_subnetworks = false # custom mode: explicit subnets only
  routing_mode            = "REGIONAL"
}

# --- Subnets (one per cluster) ------------------------------------------------

resource "google_compute_subnetwork" "cluster" {
  for_each = var.subnets

  name          = "${each.key}-subnet"
  project       = var.project_id
  region        = coalesce(each.value.region, var.region)
  network       = google_compute_network.vpc.id
  ip_cidr_range = each.value.cidr
  description   = "Primary range (nodes) for the ${each.key} GKE cluster."

  # Lets private-node VMs reach Google APIs over private routing.
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = "${each.key}-pods"
    ip_cidr_range = each.value.pods
  }

  secondary_ip_range {
    range_name    = "${each.key}-services"
    ip_cidr_range = each.value.services
  }

  # VPC Flow Logs (docs/networking.md): 5s aggregation, 50% sampling,
  # full metadata. Lands in the _Default log bucket (30-day retention is
  # configured by the observability module).
  log_config {
    aggregation_interval = "INTERVAL_5_SEC"
    flow_sampling        = 0.5
    metadata             = "INCLUDE_ALL_METADATA"
  }
}

# --- Cloud Router + NAT (private-node internet egress) ------------------------

resource "google_compute_router" "nat_router" {
  name        = "${var.vpc_name}-router"
  project     = var.project_id
  region      = var.region
  network     = google_compute_network.vpc.id
  description = "Cloud Router hosting the platform Cloud NAT for private node egress."
}

# Static NAT IP: predictable egress address for allowlisting by external
# services, and survives NAT gateway recreation.
resource "google_compute_address" "nat" {
  name        = "${var.vpc_name}-nat-ip"
  project     = var.project_id
  region      = var.region
  description = "Static external IP used by the platform Cloud NAT."
}

resource "google_compute_router_nat" "nat" {
  name    = "${var.vpc_name}-nat"
  project = var.project_id
  router  = google_compute_router.nat_router.name
  region  = var.region

  nat_ip_allocate_option = "MANUAL_ONLY"
  nat_ips                = [google_compute_address.nat.self_link]

  # Covers every subnet's primary AND secondary ranges, so both nodes and
  # pods egress through this single gateway.
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"

  # Higher per-VM port reserve: many pods per node would otherwise exhaust
  # the default 64 ports/VM.
  min_ports_per_vm = 2048

  log_config {
    enable = true
    filter = "ALL"
  }

  depends_on = [google_compute_router.nat_router]
}

# --- Firewall (default-deny posture; only explicit allows) ---------------------
# The VPC's implied rules deny all ingress and allow all egress. Everything
# below is an explicit, justified exception.
#
# Scope note (verified against cloud.google.com/service-mesh/docs/operate-and-
# maintain/multi-cluster): "GKE automatically adds firewall rules to each node
# to allow traffic within the same subnet." Intra-cluster traffic is therefore
# GKE-managed (per-cluster auto rules for control plane->nodes and same-subnet
# traffic). Only CROSS-SUBNET traffic needs rules here, because each cluster
# has its own subnet.

locals {
  # All clusters' pod CIDRs — the source ranges of Google's official
  # istio-multicluster-pods rule. Derived automatically, so adding a cluster
  # adds its pod range here.
  pod_cidrs = [for s in values(var.subnets) : s.pods]
}

# Cross-cluster pod traffic. This mirrors Google's official multi-cluster
# firewall guidance (istio-multicluster-pods, priority 900): allow
# tcp,udp,icmp,esp,ah,sctp from every cluster's pod CIDR to every cluster's
# nodes. Protocol rationale:
#   tcp  — all mesh traffic: HBONE/mTLS (15008), app ports, xDS (15012/15014),
#          telemetry (15020/15090); cross-cluster app connectivity
#   udp  — app UDP protocols and DNS traffic patterns covered by the same
#          official rule
#   icmp — path MTU discovery and diagnostics across subnets
#   esp,ah,sctp — included in Google's official rule; dropping them would
#          deviate from documented guidance (hardening option documented in
#          docs/networking.md §7)
# Source ranges are POD CIDRs (not the whole VPC), matching the official rule;
# traffic sourced from node IPs (hostNetwork pods) is unsupported by the mesh
# anyway. The gke module must tag node pools with "gke-nodes" (Stage 4
# contract) for this rule to apply.
resource "google_compute_firewall" "allow_cross_cluster_pods" {
  name          = "${var.vpc_name}-allow-cross-cluster-pods"
  project       = var.project_id
  network       = google_compute_network.vpc.name
  description   = "Cross-cluster pod traffic per official Cloud Service Mesh multi-cluster guidance (istio-multicluster-pods)."
  source_ranges = local.pod_cidrs
  target_tags   = ["gke-nodes"]
  priority      = 900

  allow {
    protocol = "tcp"
  }
  allow {
    protocol = "udp"
  }
  allow {
    protocol = "icmp"
  }
  allow {
    protocol = "esp"
  }
  allow {
    protocol = "ah"
  }
  allow {
    protocol = "sctp"
  }

  depends_on = [terraform_data.cidr_validation]
}

# The specific Cloud Service Mesh cross-cluster ports, kept as an explicit,
# auditable subset of the rule above. Port list from
# cloud.google.com/service-mesh/docs/operate-and-maintain/multi-cluster and
# Istio sidecar port conventions:
#   15008 HBONE/mTLS, 15012/15014 xDS + monitoring, 15020 proxy telemetry,
#   15001/15006 inbound/outbound capture, 15021 health, 15090 Envoy metrics.
resource "google_compute_firewall" "allow_mesh" {
  name          = "${var.vpc_name}-allow-mesh"
  project       = var.project_id
  network       = google_compute_network.vpc.name
  description   = "Cloud Service Mesh cross-cluster ports (explicit audit subset of allow-cross-cluster-pods)."
  source_ranges = local.pod_cidrs
  target_tags   = ["gke-nodes"]

  allow {
    protocol = "tcp"
    ports    = ["15001", "15006", "15008", "15012", "15014", "15020", "15021", "15090"]
  }
}

# Google health checkers for load balancers/NEGs. Scoped to nodes by tag;
# these source ranges are Google-owned and documented for LB health checks.
resource "google_compute_firewall" "allow_health_checks" {
  name          = "${var.vpc_name}-allow-health-checks"
  project       = var.project_id
  network       = google_compute_network.vpc.name
  description   = "Google health-checker ranges for LB/NEG backends."
  source_ranges = ["35.191.0.0/16", "130.211.0.0/22"]
  target_tags   = ["gke-nodes"]

  allow {
    protocol = "tcp"
  }
}

# IAP-tunnelled SSH. Dormant until a VM carries the tag — no node does.
resource "google_compute_firewall" "allow_iap_ssh" {
  name          = "${var.vpc_name}-allow-iap-ssh"
  project       = var.project_id
  network       = google_compute_network.vpc.name
  description   = "SSH via Identity-Aware Proxy only, for VMs explicitly tagged ssh-via-iap (dormant by default)."
  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["ssh-via-iap"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}
