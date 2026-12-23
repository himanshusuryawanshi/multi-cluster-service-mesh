# observability

Cloud Monitoring + Cloud Logging configuration for the multi-cluster platform.

## Resources

| Resource | Purpose |
|---|---|
| `google_logging_project_bucket_config` (`_Default`, `global`) | **30-day retention** (target per brief; 30 days is also Google's default for `_Default` — this makes it explicit in Terraform so a default-drift cannot silently change it). `_Required` (admin activity) is Google-managed and untouched. GKE logs, VPC Flow Logs (Stage 3), and audit logs all land here |
| `google_monitoring_dashboard` ×2 | **Fleet Health** (container CPU/memory, node CPU % of allocatable, restarts) and **Service Mesh** (request rate, 5xx rate by service, p99 latency) |
| `google_monitoring_alert_policy` ×3 | Mesh 5xx (ERROR), container restarts (WARNING), node CPU vs allocatable (WARNING) |
| `google_monitoring_notification_channel` (optional) | Email channel when `alert_email` is set; alerts are console-visible either way |

## Alert metric details (catalogue-verified shapes)

| Alert | Metric type | Metric kind / label | Filter | Aggregation | Threshold / window |
|---|---|---|---|---|---|
| Mesh 5xx | `istio.io/service/server/request_count` | DELTA INT64, `response_code` INT64 label | `response_code>=500 AND response_code<=599` (**numeric** — no regex on INT64) | 300s ALIGN_RATE, REDUCE_SUM across series | > 0.1 req/s, 300s retest window |
| Container restarts | `kubernetes.io/container/restart_count` | CUMULATIVE INT64 | none | 600s ALIGN_DELTA, REDUCE_SUM, grouped by cluster/namespace/pod/container | > 3 restarts per 10 min |
| Node CPU | `kubernetes.io/node/cpu/allocatable_utilization` | GAUGE DOUBLE (0–1), vs **allocatable** CPU | none | 60s ALIGN_MEAN per node | > 0.90 for 10 min |

Why `allocatable_utilization` for node CPU: it measures usage against the CPU
actually schedulable by workloads (nominal vCPUs minus system/Kube
reservations) rather than assuming all nominal VM vCPUs are available — the
true saturation signal on e2-small. The earlier 1.8-core threshold on
`core_usage_time` was replaced accordingly.

The 5xx alert deliberately uses `request_count` (the documented per-request
counter carrying `response_code`) rather than a separate `response_count`
metric, and numeric label comparisons rather than a regex, because the label
is INT64.

## Telemetry sources and why they need no extra plumbing

- **Cluster/node/workload metrics**: GKE's `monitoring_config`/`logging_config`
  (Stage 4, full component set) already exports `kubernetes.io/...` metrics.
- **Mesh telemetry**: the managed control plane exports `istio.io/...` metrics
  with resource type `istio_canonical_service` automatically.
- **Logs**: GKE system+workload logs (Stage 4) and VPC Flow Logs (Stage 3).

## Metric-name caveat (honest)

The `kubernetes.io/...` and `istio.io/...` metric types used here follow
Google's documented naming, but **verify them in Metrics Explorer after the
first apply** — Cloud Monitoring occasionally renames Istio metric families
between mesh releases. The alerts/dashboards can be corrected in one place
(`locals` in this module) if a name drifted.

## Useful multi-cluster signals (README reference)

| Signal | Metric | Why it matters |
|---|---|---|
| Per-cluster CPU/memory | `kubernetes.io/container/*` by cluster | Capacity trend on the 10-vCPU quota |
| Node saturation | `kubernetes.io/node/cpu/allocatable_utilization` | True schedulable headroom (ADR-0001) |
| Mesh request rate / 5xx | `istio.io/service/server/request_count` (numeric `response_code`) | Cross-cluster service health (Stage 12 tests) |
| p99 latency | `istio.io/service/server/response_latencies` | Sidecar/data-plane overhead |
| Restarts | `kubernetes.io/container/restart_count` | OOM pressure on 2 GB nodes |

## Inputs

`project_id`, `log_retention_days` (1–30, default 30), `alert_email` (optional).

## Tests

`terraform test` (mocked): retention = 30, three alert policies with expected
names/severities, two dashboards, notification channel absent without email
and present with one.
