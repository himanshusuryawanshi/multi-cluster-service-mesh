# Tests for the observability module.
# Run from terraform/modules/observability: terraform test
# The google provider is mocked: no GCP contact.

mock_provider "google" {}

variables {
  project_id = "cycleft-517515"
}

# 30-day retention on the _Default bucket, three alerts, two dashboards, no
# notification channel without an email.
run "default_configuration" {
  command = plan

  assert {
    condition     = google_logging_project_bucket_config.default.retention_days == 30
    error_message = "_Default log bucket retention must be 30 days."
  }

  assert {
    condition     = google_logging_project_bucket_config.default.bucket_id == "_Default"
    error_message = "Retention must target the _Default bucket (the _Required bucket is Google-managed)."
  }

  assert {
    condition     = length([google_monitoring_alert_policy.mesh_5xx_rate, google_monitoring_alert_policy.container_restarts, google_monitoring_alert_policy.node_cpu_saturation]) == 3
    error_message = "Three alert policies must exist."
  }

  assert {
    condition     = google_monitoring_alert_policy.mesh_5xx_rate.severity == "ERROR" && google_monitoring_alert_policy.container_restarts.severity == "WARNING" && google_monitoring_alert_policy.node_cpu_saturation.severity == "WARNING"
    error_message = "Alert severities: 5xx = ERROR, restarts/node CPU = WARNING."
  }

  assert {
    condition = alltrue([
      for p in [google_monitoring_alert_policy.mesh_5xx_rate, google_monitoring_alert_policy.container_restarts, google_monitoring_alert_policy.node_cpu_saturation] :
      length(p.notification_channels) == 0
    ])
    error_message = "No notification channel must exist when alert_email is empty."
  }

  assert {
    condition     = strcontains(google_monitoring_dashboard.fleet_health.dashboard_json, "Fleet Health") && strcontains(google_monitoring_dashboard.service_mesh.dashboard_json, "Service Mesh")
    error_message = "Both dashboards must exist."
  }
}

# With an alert email: an email channel exists and is attached to all policies.
run "notification_channel_with_email" {
  command = plan

  variables {
    alert_email = "alerts@example.com"
  }

  assert {
    condition     = length(google_monitoring_notification_channel.email) == 1
    error_message = "One email channel must be created when alert_email is set."
  }

  assert {
    condition = alltrue([
      for p in [google_monitoring_alert_policy.mesh_5xx_rate, google_monitoring_alert_policy.container_restarts, google_monitoring_alert_policy.node_cpu_saturation] :
      length(p.notification_channels) == 1
    ])
    error_message = "Every alert policy must be attached to the notification channel."
  }
}

# Invalid: retention beyond the 30-day platform target must be rejected (cost
# decision, not a default).
run "retention_over_30_rejected" {
  command = plan

  variables {
    log_retention_days = 90
  }

  expect_failures = [var.log_retention_days]
}
