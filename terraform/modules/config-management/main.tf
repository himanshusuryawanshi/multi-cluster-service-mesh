# =============================================================================
# config-management module: Config Sync via the fleet feature (ADR-0005).
#
# Every cluster (permanent and additional) gets the same root sync from this
# repository's config-sync/ directory (unstructured format). Environment
# differences are selected IN Git via the configmanagement.gke.io/cluster-name
# annotation — no per-cluster Terraform config.
#
# secret_type = ssh expects a read-only deploy key stored as the git-creds
# Secret in each cluster's config-management-system namespace (bootstrap
# documented in config-sync/README.md; the private key never touches Git).
# =============================================================================

locals {
  # GitOps is active only once a sync repo is configured; until then the
  # feature is enabled but clusters sync nothing (keeps apply unblocked).
  gitops_active = var.config_sync.sync_repo != ""
}

resource "google_gke_hub_feature" "configmanagement" {
  project  = var.project_id
  name     = "configmanagement"
  location = "global"
}

resource "google_gke_hub_feature_membership" "config_sync" {
  for_each = var.memberships

  project    = var.project_id
  feature    = google_gke_hub_feature.configmanagement.name
  location   = "global"
  membership = each.value.membership_id

  # Disambiguates the regional membership lookup.
  membership_location = each.value.location

  configmanagement {
    # MANAGEMENT_MANUAL: Google no longer supports auto-upgrade for NEW
    # Config Sync installations (API error at first apply, 2026-12). Version
    # upgrades are managed by us via the version field / fleet releases.
    management = "MANAGEMENT_MANUAL"

    config_sync {
      enabled       = true
      source_format = "unstructured"

      # prevent_drift = false (deliberate, semantics per the Stage 8
      # correction review):
      #   - disables ONLY the Config Sync admission webhook;
      #   - built-in self-healing stays ON: fields DECLARED in Git keep being
      #     reconciled back to the declared state;
      #   - it does NOT arbitrate controller fights: if Config Sync and
      #     another controller (e.g. GKE's NEG controller) both write a field,
      #     conflicts remain possible with or without the webhook;
      #   - hence the ownership contract for cloud.google.com/neg: leave the
      #     controller-owned annotations UNDECLARED in Git (or declare values
      #     that agree with the GKE controller config), and have Stage 12
      #     verify Config Sync and GKE do not fight over Service annotations.
      prevent_drift = false

      dynamic "git" {
        for_each = local.gitops_active ? [1] : []
        content {
          sync_repo   = var.config_sync.sync_repo
          sync_branch = var.config_sync.sync_branch
          policy_dir  = var.config_sync.policy_dir
          secret_type = var.config_sync.secret_type
        }
      }
    }
  }
}
