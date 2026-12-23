# =============================================================================
# Composition root. Modules are wired here as they are implemented:
#   Stage 3 networking, Stage 4 gke, Stage 5 fleet, Stage 6 security,
#   Stage 7 service-mesh, Stage 9 observability.
# =============================================================================

# --- Project APIs -------------------------------------------------------------

# Enable the APIs this platform depends on. disable_on_destroy = false is
# deliberate: destroying the Terraform config must not disable APIs the
# project may still need (and re-enabling them later is the approval-gated
# action, not disabling).
resource "google_project_service" "required" {
  for_each = toset(local.required_apis)

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false

  # Modules implicitly depend on their APIs; the explicit dependency here
  # covers resources that Google's service agents themselves create.
}

# --- Modules -------------------------------------------------------------------

module "networking" {
  source = "./modules/networking"

  project_id = var.project_id
  region     = var.region
  vpc_name   = local.vpc_name
  vpc_cidr   = local.vpc_cidr

  subnets = {
    for name, net in local.cluster_networks : name => {
      cidr     = net.subnet
      pods     = net.pods
      services = net.services
      region   = local.subnet_regions[name]
    }
  }

  # Control-plane /28s join the blocking overlap check (module input
  # reserved_ranges), so primary + secondary + control-plane ranges are all
  # validated together.
  reserved_ranges = {
    for name, net in local.cluster_networks : "${name}-control-plane" => net.control_plane
  }

  # On a fresh project the Compute API must finish enabling before network
  # resources can be created — this is one of the few cases where an explicit
  # depends_on is the right tool.
  depends_on = [google_project_service.required]
}

module "gke" {
  source = "./modules/gke"

  project_id          = var.project_id
  network_name        = module.networking.network_name
  subnets             = module.networking.subnets
  control_plane_cidrs = { for name, net in local.cluster_networks : name => net.control_plane }
  authorized_networks = var.authorized_networks
  max_pods_per_node   = local.max_pods_per_node

  clusters = {
    for name, cfg in local.clusters : name => {
      environment           = cfg.environment
      location              = cfg.location
      machine_type          = cfg.machine_type
      node_count            = cfg.node_count
      autoscaling           = cfg.autoscaling
      min_node_count        = cfg.min_node_count
      max_node_count        = cfg.max_node_count
      release_channel       = cfg.release_channel
      deletion_protection   = cfg.deletion_protection
      upgrade_surge_allowed = local.upgrade_surge_allowed[name]
      labels                = local.cluster_labels[name]
    }
  }

  # Clusters need the VPC/subnets to exist and their APIs enabled. (Node SAs
  # and IAM are handled inside the module.)
  depends_on = [
    google_project_service.required,
    module.networking,
  ]
}

module "fleet" {
  source = "./modules/fleet"

  project_id = var.project_id
  clusters   = { for name, cluster in module.gke.clusters : name => { name = cluster.name, location = cluster.location } }

  # Memberships need the clusters to exist.
  depends_on = [module.gke]
}

module "security" {
  source = "./modules/security"

  project_id            = var.project_id
  region                = var.region
  node_service_accounts = { for name, cluster in module.gke.clusters : name => cluster.node_sa }
  github_wif            = var.github_wif

  # CI image signing (build → sign → attest → push) is automated in Stage 11.
  # Flip binary_authz_enforce = true only after that pipeline demonstrably
  # produces valid attestations (ADR-0006).

  depends_on = [
    google_project_service.required,
    module.gke, # node SAs must exist before IAM grants
  ]
}

module "service_mesh" {
  source = "./modules/service-mesh"

  project_id  = var.project_id
  memberships = module.fleet.memberships

  # Mesh enrollment needs the fleet memberships (and their clusters) to exist.
  depends_on = [
    google_project_service.required,
    module.fleet,
  ]
}

module "config_management" {
  source = "./modules/config-management"

  project_id  = var.project_id
  memberships = module.fleet.memberships
  config_sync = var.config_sync

  depends_on = [
    google_project_service.required,
    module.fleet,
  ]
}

module "observability" {
  source = "./modules/observability"

  project_id         = var.project_id
  log_retention_days = 30 # platform target (brief §H); overridable in-module
  alert_email        = var.alert_email

  # Dashboards/alerts reference metrics exported by the clusters; the module
  # itself only needs the monitoring/logging APIs.
  depends_on = [google_project_service.required]
}

# --- Governance guards -----------------------------------------------------------

# BLOCKING pod-capacity validation. GKE allocates a /24 pod CIDR block per node
# at the default 110 pods/node, so a pod range of prefix P supports
# 2^(24 - P) nodes — fewer than the raw IP count suggests. Any cluster whose
# max_node_count exceeds its pod range's node capacity fails the plan.
resource "terraform_data" "pod_capacity_validation" {
  input = {
    violations      = local.pod_capacity_violations
    temporary_nodes = local.upgrade_temporary_nodes
    surge_allowed   = local.upgrade_surge_allowed
  }

  lifecycle {
    precondition {
      condition     = length(local.pod_capacity_violations) == 0
      error_message = "Cluster pod ranges cannot host the configured maximum node counts: ${join("; ", local.pod_capacity_violations)}."
    }

    # Upgrade-time guard: steady state plus (surge only if the pod range can
    # host the temporary upgrade nodes). Since surge_allowance is derived from
    # the same arithmetic, this asserts internal consistency — e.g. if a range
    # is later shrunk while surge mode was assumed.
    precondition {
      condition = alltrue([
        for name, cfg in local.clusters :
        local.pod_range_node_capacity[name] >=
        (local.upgrade_surge_allowed[name] ? local.upgrade_temporary_nodes[name] : cfg.max_node_count)
      ])
      error_message = "A cluster's pod range cannot host its upgrade surge configuration: ${join("; ", [for name, cfg in local.clusters : "${name} needs ${local.upgrade_temporary_nodes[name]} node blocks (with surge) but has ${local.pod_range_node_capacity[name]}"])}."
    }
  }
}
