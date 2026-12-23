# Observability

Cloud Monitoring + Cloud Logging are wired for the whole platform. This page
is the operational verification runbook.

## What is configured (Terraform `modules/observability/`)

| Resource | Detail |
|---|---|
| Log retention | `_Default` bucket, 30 days (GKE logs, VPC Flow Logs, audit logs) |
| Dashboards | `Mesh Governance — Fleet Health` (container CPU/mem, node CPU % of allocatable, restarts), `Mesh Governance — Service Mesh` (request rate, 5xx, p99) |
| Alert policies | `Mesh: 5xx request rate` (ERROR, >0.1/s @5 min), `GKE: container restarts` (WARNING, >3/10 min), `GKE: node CPU saturation vs allocatable` (WARNING, >90% @10 min) |
| Notification channel | optional email via `alert_email` (unset by default) |

Metric shapes are catalogue-verified: `istio.io/service/server/request_count`
(DELTA INT64, numeric `response_code` label — numeric comparisons only),
`kubernetes.io/container/restart_count` (CUMULATIVE — ALIGN_DELTA),
`kubernetes.io/node/cpu/allocatable_utilization` (GAUGE, vs allocatable).

## Verification commands

```bash
# 1. Mesh control-plane telemetry pipeline connected (descriptors exist):
TOKEN=$(gcloud auth print-access-token)
curl -s -H "Authorization: Bearer $TOKEN" \
  "https://monitoring.googleapis.com/v3/projects/cycleft-517515/metricDescriptors?filter=metric.type%3Dstarts_with(%22istio.io%2F%22)" \
  | python3 -c "import json,sys; print(len(json.load(sys.stdin).get('metricDescriptors',[])), 'istio descriptors')"
# observed: 24 descriptors (config_convergence, proxy_clients, sidecar_injection, ...)

# 2. GKE workload/node metrics flowing:
#    observed: 45 kubernetes.io/container descriptors

# 3. Application + mesh traffic logs (live cross-cluster evidence):
gcloud logging read \
  'resource.type="k8s_container" AND resource.labels.namespace_name="mesh-demo"
   AND resource.labels.pod_name=~"frontend"' \
  --project cycleft-517515 --limit=5 --format='value(timestamp,textPayload)'
# observed: "[client] status=200 cluster=production version=1.0.0 ..." every 15s

# 4. Service Mesh dashboards (console):
#    https://console.cloud.google.com/monitoring/dashboards?project=cycleft-517515
#    -> "Mesh Governance — Fleet Health" and "Mesh Governance — Service Mesh"

# 5. Request-count series in Metrics Explorer:
#    metric istio.io/service/server/request_count, split by
#    destination_service_name / response_code.
#    Note: per-request series populate from live traffic with a short lag;
#    control-plane descriptors (connected proxies, config convergence)
#    appear immediately after mesh activation.
```

## Known limitation

`istio.io/service/server/request_count` time series showed 0 series in the
first query after a single manual request + one client loop start; the
24 control-plane descriptors confirm the telemetry pipeline. If
service-request series stay absent under sustained traffic, check that the
managed control plane's telemetry export is healthy for the specific
membership (`gcloud container fleet mesh describe`) — do not modify the
metric filters blindly.
