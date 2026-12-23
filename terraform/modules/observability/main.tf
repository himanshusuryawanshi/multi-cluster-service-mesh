# =============================================================================
# observability module: Cloud Logging retention, Cloud Monitoring dashboards
# (fleet health + service mesh), and alert policies.
#
# Telemetry sources (already flowing via earlier stages):
#   - GKE cluster/system/workload logs+metrics (Stage 4 monitoring_config)
#   - Cloud Service Mesh telemetry (istio.io/... metrics via the managed
#     control plane, resource type istio_canonical_service)
#   - VPC Flow Logs (Stage 3) — land in the _Default bucket
# =============================================================================

# --- Log retention: 30 days on the _Default bucket -----------------------------
# The _Required bucket (admin-activity etc.) is Google-managed and unaffected.
resource "google_logging_project_bucket_config" "default" {
  project        = var.project_id
  location       = "global"
  bucket_id      = "_Default"
  retention_days = var.log_retention_days
  description    = "Platform log retention (GKE, VPC flow logs, audit logs). Target: 30 days."
}

# --- Optional email notification channel ----------------------------------------
resource "google_monitoring_notification_channel" "email" {
  count = var.alert_email != "" ? 1 : 0

  project      = var.project_id
  type         = "email"
  display_name = "Mesh governance alerts"
  labels = {
    email_address = var.alert_email
  }
}

locals {
  # Attached to every alert policy when an email is configured, else empty.
  notification_channels = var.alert_email != "" ? [google_monitoring_notification_channel.email[0].id] : []

  # Metric types per Google's catalogues (GKE system metrics; managed CSM Istio
  # metrics). Metric-label response_code is INT64 on request_count — filters
  # use NUMERIC comparisons (never regex). Verify names in Metrics Explorer
  # post-apply; see README.
  gke_container_cpu      = "metric.type=\"kubernetes.io/container/cpu/core_usage_time\" resource.type=\"k8s_container\""
  gke_container_mem      = "metric.type=\"kubernetes.io/container/memory/used_bytes\" resource.type=\"k8s_container\""
  gke_node_cpu           = "metric.type=\"kubernetes.io/node/cpu/allocatable_utilization\" resource.type=\"k8s_node\""
  gke_container_restarts = "metric.type=\"kubernetes.io/container/restart_count\" resource.type=\"k8s_container\""
  mesh_requests          = "metric.type=\"istio.io/service/server/request_count\" resource.type=\"istio_canonical_service\""
  mesh_5xx               = "metric.type=\"istio.io/service/server/request_count\" resource.type=\"istio_canonical_service\" AND metric.label.response_code>=500 AND metric.label.response_code<=599"
  mesh_latency           = "metric.type=\"istio.io/service/server/response_latencies\" resource.type=\"istio_canonical_service\""
}

# --- Alert policies ---------------------------------------------------------------

resource "google_monitoring_alert_policy" "mesh_5xx_rate" {
  project      = var.project_id
  display_name = "Mesh: 5xx request rate (summed across services)"
  combiner     = "OR"
  severity     = "ERROR"

  documentation {
    content   = "Managed Cloud Service Mesh is serving 5xx responses (request_count with response_code 500-599). Check the Service Mesh dashboard and the destination service's pods/logs."
    mime_type = "text/markdown"
  }

  conditions {
    display_name = "5xx requests (summed) > 0.1/s for 5 minutes"
    condition_threshold {
      filter          = local.mesh_5xx
      comparison      = "COMPARISON_GT"
      threshold_value = 0.1
      duration        = "300s"

      aggregations {
        alignment_period     = "300s"
        per_series_aligner   = "ALIGN_RATE"
        cross_series_reducer = "REDUCE_SUM"
      }

      trigger {
        count = 1
      }
    }
  }

  alert_strategy {
    auto_close = "1800s"
  }

  notification_channels = local.notification_channels

  user_labels = {
    component      = "service-mesh"
    severity-class = "traffic-health"
  }
}

resource "google_monitoring_alert_policy" "container_restarts" {
  project      = var.project_id
  display_name = "GKE: container restarts (workload instability)"
  combiner     = "OR"
  severity     = "WARNING"

  documentation {
    content   = "A container has restarted multiple times in 10 minutes (CrashLoopBackOff or eviction churn). Inspect pod events and logs."
    mime_type = "text/markdown"
  }

  conditions {
    display_name = "restart_count delta > 3 in 10 minutes"
    condition_threshold {
      filter          = local.gke_container_restarts
      comparison      = "COMPARISON_GT"
      threshold_value = 3
      duration        = "600s"

      aggregations {
        alignment_period     = "600s"
        per_series_aligner   = "ALIGN_DELTA"
        cross_series_reducer = "REDUCE_SUM"
        # Identification for triage: which cluster/namespace/pod/container.
        group_by_fields = [
          "resource.label.cluster_name",
          "resource.label.namespace_name",
          "resource.label.pod_name",
          "resource.label.container_name",
        ]
      }

      trigger {
        count = 1
      }
    }
  }

  alert_strategy {
    auto_close = "1800s"
  }

  notification_channels = local.notification_channels

  user_labels = {
    component      = "gke"
    severity-class = "workload-health"
  }
}

resource "google_monitoring_alert_policy" "node_cpu_saturation" {
  project      = var.project_id
  display_name = "GKE: node CPU saturation (vs allocatable)"
  combiner     = "OR"
  severity     = "WARNING"

  documentation {
    content   = "A node is using >90% of its ALLOCATABLE CPU for 10 minutes. allocatable_utilization measures against the CPU actually schedulable for workloads (nominal vCPUs minus system reservations) — the true capacity signal. Sustained saturation on e2-small is the documented signal to evaluate e2-medium (ADR-0001)."
    mime_type = "text/markdown"
  }

  conditions {
    display_name = "allocatable CPU utilization > 90% for 10 minutes"
    condition_threshold {
      filter          = local.gke_node_cpu
      comparison      = "COMPARISON_GT"
      threshold_value = 0.90
      duration        = "600s"

      aggregations {
        alignment_period   = "60s"
        per_series_aligner = "ALIGN_MEAN"
      }

      trigger {
        count = 1
      }
    }
  }

  alert_strategy {
    auto_close = "1800s"
  }

  notification_channels = local.notification_channels

  user_labels = {
    component      = "gke"
    severity-class = "capacity"
  }
}

# --- Dashboards -------------------------------------------------------------------

resource "google_monitoring_dashboard" "fleet_health" {
  project = var.project_id
  dashboard_json = jsonencode({
    displayName = "Mesh Governance — Fleet Health"
    gridLayout = {
      columns = 2
      widgets = [
        {
          title = "Container CPU (rate, seconds/sec)"
          xyChart = {
            chartOptions = { mode = "COLOR" }
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter      = local.gke_container_cpu
                  aggregation = { alignmentPeriod = "60s", perSeriesAligner = "ALIGN_RATE" }
                }
              }
              plotType   = "LINE"
              targetAxis = "Y1"
            }]
          }
        },
        {
          title = "Container memory used (bytes)"
          xyChart = {
            chartOptions = { mode = "COLOR" }
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter      = local.gke_container_mem
                  aggregation = { alignmentPeriod = "60s", perSeriesAligner = "ALIGN_MEAN" }
                }
              }
              plotType   = "LINE"
              targetAxis = "Y1"
            }]
          }
        },
        {
          title = "Node CPU (% of allocatable)"
          xyChart = {
            chartOptions = { mode = "COLOR" }
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter      = local.gke_node_cpu
                  aggregation = { alignmentPeriod = "60s", perSeriesAligner = "ALIGN_MEAN" }
                }
              }
              plotType   = "LINE"
              targetAxis = "Y1"
            }]
          }
        },
        {
          title = "Container restarts (delta)"
          xyChart = {
            chartOptions = { mode = "COLOR" }
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter      = local.gke_container_restarts
                  aggregation = { alignmentPeriod = "600s", perSeriesAligner = "ALIGN_DELTA" }
                }
              }
              plotType   = "LINE"
              targetAxis = "Y1"
            }]
          }
        }
      ]
    }
  })
}

resource "google_monitoring_dashboard" "service_mesh" {
  project = var.project_id
  dashboard_json = jsonencode({
    displayName = "Mesh Governance — Service Mesh"
    gridLayout = {
      columns = 2
      widgets = [
        {
          title = "Mesh requests (server, rate)"
          xyChart = {
            chartOptions = { mode = "COLOR" }
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter      = local.mesh_requests
                  aggregation = { alignmentPeriod = "60s", perSeriesAligner = "ALIGN_RATE" }
                }
              }
              plotType   = "LINE"
              targetAxis = "Y1"
            }]
          }
        },
        {
          title = "5xx requests (server request_count, rate by service)"
          xyChart = {
            chartOptions = { mode = "COLOR" }
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter = local.mesh_5xx
                  aggregation = {
                    alignmentPeriod    = "300s"
                    perSeriesAligner   = "ALIGN_RATE"
                    crossSeriesReducer = "REDUCE_SUM"
                    groupByFields      = ["metric.label.destination_service_name"]
                  }
                }
              }
              plotType   = "LINE"
              targetAxis = "Y1"
            }]
          }
        },
        {
          title = "Response latency p99 (ms)"
          xyChart = {
            chartOptions = { mode = "COLOR" }
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter      = local.mesh_latency
                  aggregation = { alignmentPeriod = "60s", perSeriesAligner = "ALIGN_PERCENTILE_99" }
                }
              }
              plotType   = "LINE"
              targetAxis = "Y1"
            }]
          }
        }
      ]
    }
  })
}
