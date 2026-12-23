output "log_retention_days" {
  description = "Configured retention for the _Default log bucket."
  value       = google_logging_project_bucket_config.default.retention_days
}

output "dashboards" {
  description = "Created dashboard display names."
  value = [
    jsondecode(google_monitoring_dashboard.fleet_health.dashboard_json).displayName,
    jsondecode(google_monitoring_dashboard.service_mesh.dashboard_json).displayName,
  ]
}

output "alert_policies" {
  description = "Created alert policies (name + severity)."
  value = [
    for p in [
      google_monitoring_alert_policy.mesh_5xx_rate,
      google_monitoring_alert_policy.container_restarts,
      google_monitoring_alert_policy.node_cpu_saturation,
    ] : { display_name = p.display_name, severity = p.severity }
  ]
}

output "notification_channel" {
  description = "Notification channel id, or null when no alert email is configured."
  value       = var.alert_email != "" ? google_monitoring_notification_channel.email[0].id : null
}
