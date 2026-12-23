# Tests for the config-management module.
# Run from terraform/modules/config-management: terraform test
# The google provider is mocked: no GCP contact.

mock_provider "google" {}

variables {
  project_id = "cycleft-517515"
  memberships = {
    development = { membership_id = "development", location = "us-central1" }
    staging     = { membership_id = "staging", location = "us-central1" }
  }
}

# Default (no sync_repo): feature enabled, GitOps not yet active.
run "feature_enabled_without_git" {
  command = plan

  assert {
    condition     = google_gke_hub_feature.configmanagement.name == "configmanagement"
    error_message = "The configmanagement fleet feature must be enabled."
  }

  assert {
    condition     = google_gke_hub_feature.configmanagement.location == "global"
    error_message = "The feature must be enabled at global (fleet) scope."
  }

  assert {
    condition     = output.gitops_active == false
    error_message = "With no sync_repo, GitOps must be inactive."
  }

  assert {
    condition = alltrue([
      for name, fm in google_gke_hub_feature_membership.config_sync :
      fm.configmanagement[0].config_sync[0].enabled == true &&
      fm.configmanagement[0].management == "MANAGEMENT_MANUAL" &&
      length(fm.configmanagement[0].config_sync[0].git) == 0
    ])
    error_message = "Every membership must have Config Sync enabled with manual upgrade management and NO git block until a repo is set."
  }
}

# With a sync_repo: the full git block appears on every membership.
run "gitops_active_with_repo" {
  command = plan

  variables {
    config_sync = {
      sync_repo   = "git@github.com:example/multi-cluster-service-mesh.git"
      sync_branch = "main"
      policy_dir  = "config-sync"
      secret_type = "ssh"
    }
  }

  assert {
    condition     = output.gitops_active == true
    error_message = "With a sync_repo, GitOps must be active."
  }

  assert {
    condition = alltrue([
      for name, fm in google_gke_hub_feature_membership.config_sync :
      fm.configmanagement[0].config_sync[0].git[0].sync_repo == "git@github.com:example/multi-cluster-service-mesh.git" &&
      fm.configmanagement[0].config_sync[0].git[0].sync_branch == "main" &&
      fm.configmanagement[0].config_sync[0].git[0].policy_dir == "config-sync" &&
      fm.configmanagement[0].config_sync[0].git[0].secret_type == "ssh"
    ])
    error_message = "Every membership must sync config-sync/ from main via the ssh deploy key."
  }

  assert {
    condition = alltrue([
      for name, fm in google_gke_hub_feature_membership.config_sync :
      fm.configmanagement[0].config_sync[0].source_format == "unstructured"
    ])
    error_message = "source_format must be unstructured (plain Kubernetes YAML)."
  }
}

# Invalid: unsupported secret type must be rejected.
run "invalid_secret_type_rejected" {
  command = plan

  variables {
    config_sync = {
      sync_repo   = "git@github.com:example/multi-cluster-service-mesh.git"
      secret_type = "plaintext"
    }
  }

  expect_failures = [var.config_sync]
}

# Invalid: malformed repo URL must be rejected.
run "invalid_repo_url_rejected" {
  command = plan

  variables {
    config_sync = {
      sync_repo   = "ftp://not-a-git-remote"
      secret_type = "ssh"
    }
  }

  expect_failures = [var.config_sync]
}
