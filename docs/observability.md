# Observability

Cloud Monitoring + Cloud Logging are wired for the whole platform. This page
is the operational runbook **with real measured evidence** collected on
2026-12-23 (all times UTC). Methodology corrections from the final metrics
reconciliation are applied throughout.

## What is configured (Terraform `modules/observability/`)

| Resource | Detail |
|---|---|
| Log retention | `_Default` bucket, 30 days (GKE logs, VPC Flow Logs, audit logs) |
| Dashboards | `Mesh Governance — Fleet Health` (id `5cf6762e-…`), `Mesh Governance — Service Mesh` (id `87a5d011-…`) |
| Alert policies | `Mesh: 5xx request rate (summed across services)` — **enabled** · `GKE: container restarts (workload instability)` — **enabled** · `GKE: node CPU saturation (vs allocatable)` — **enabled** |
| Notification channel | optional email via `alert_email` (unset by default) |

Alerts are enabled as policies; **no firing event has been exercised live** —
existence ≠ tested firing.

## Measured Istio traffic metrics (Cloud Monitoring, live)

**Window**: 2026-12-23T03:30:00Z → 11:40:00Z UTC — **duration 8 h 10 min**.
Five-minute alignment gives **98 possible intervals**; the client view
reported **89** and the server view **86**. The missing intervals fall in the
deployment-recovery period (genuinely no traffic) and possibly in telemetry
gaps — **interval coverage is incomplete and the split cannot be fully
established** from the collected timestamp data. Raw DELTA points are summed
per series (no alignment for counts); flow: staging frontend →
production-only backend over STRICT mTLS.

### Telemetry topology caveat (important)

These metrics are published under **two monitored resource types**:
`istio_canonical_service` (mesh-canonical, DELTA points at ~65 s cadence —
authoritative) and `k8s_pod`/`k8s_container` (pod view, **cumulative**
values — summing them is meaningless). The reconciliation below uses the
canonical view only. A cumulative-value inconsistency in the pod/container
view (server 200 counter ≈ 366 k) is flagged for the Google support case.

### Request counts (canonical view, DELTA INT64)

| Class | View | Code | Total |
|---|---|---|---|
| **A** authorized (frontend→backend) | client | 200 | **1,758** |
| **A** authorized (frontend→backend) | server | 200 | **1,708** |
| **B** rogue client denials | client + server | 403 | **860 each** (reconciles exactly) |
| **C** transient failures | client | 503 | **6** |
| **C** transient failures | server | 503 | **0** |
| **Client total (all codes)** | client | — | **2,624** |
| **Server total (all codes)** | server | — | **2,568** |

**Reconciliation status**: client total **2,624** vs server total **2,568**
(overall difference 56). The 6 client-side 503s were Envoy-generated
("no healthy upstream" during the deployment-recovery window) and never
reached the backend (hence server 503 = 0). Excluding those local 503s, **a 50-request discrepancy remains between
client-side and server-side HTTP 200 telemetry** (client 1,758 vs server
1,708). Differing collection cadences and sampling are possible
explanations, but the discrepancy **could not be conclusively attributed**.
**Both raw perspectives are retained; no single success rate is manufactured
from the two views.** The
403s reconcile exactly (860 = 860): the rogue client's denials are counted
at both the client-side Envoy and the backend's AuthorizationPolicy. The
503s never reached the backend.

### Label evidence (server `response_latencies` series, authorized path)

`source_principal = spiffe://<trust-domain>/ns/mesh-demo/sa/frontend` ·
`destination_principal = …/sa/backend` ·
`service_authentication_policy = MUTUAL_TLS` · `response_code = 200` ·
`request_protocol = http` · port 8080 · `proxy_version = 1.20.8-asm.173`.
The rogue-path series carries `source_principal = …/sa/rogue-client`,
`response_code = 403`, also `MUTUAL_TLS` (the rogue connected via mTLS and
was denied by AuthorizationPolicy).

### Latency percentiles (milliseconds)

**Method**: `ALIGN_PERCENTILE_50/95/99` emits **one percentile per 300 s
alignment interval** — these are summaries **across five-minute aligned
percentiles**, not global request percentiles. No cross-series reduction was
applied. Filtered to the authorized path (`response_code=200` +
`service_authentication_policy=MUTUAL_TLS`, server view).

| Metric | Intervals (of 98 possible) | Latest | Min | Mean of interval-percentiles | Max interval |
|---|---|---|---|---|---|
| server/response_latencies (authorized 200/MUTUAL_TLS) | 86 | p50 2.67 · p95 8.00 · **p99 14.40** | p50 1.00 · p95 2.00 · p99 3.95 | p50 1.54 · p95 2.97 · p99 7.96 | p99 30.24 |
| client/roundtrip_latencies (code 200) | 89 | p50 6.24 · p95 16.80 · **p99 28.96** | p50 6.00 · p95 7.80 · p99 7.96 | p50 6.20 · p95 32.33 · p99 102.98 | p99 **1843.20** |

All latency values are **summaries of five-minute aligned percentiles** —
not global request-level percentiles. The client p99 maximum interval
(**1,843.20 ms**) is a transient latency spike and is deliberately retained.

The client-view p99 tail (max interval 1843 ms) reflects e2-small
shared-core CPU throttling and the cross-cluster hop.

## Measured GKE resource utilization

See [evidence/observability/gke-resource-utilization.csv](evidence/observability/gke-resource-utilization.csv)
(MiB = bytes / 1,048,576). **Live pods only** (dead-pod series excluded;
verified against Kubernetes status):

| Scope | Avg | Peak |
|---|---|---|
| istio-proxy CPU, limit_utilization (frontend/backend/rogue) | 2.2–2.9% | 2.8–5.4% |
| mesh-echo app memory (frontend / backend / rogue) | 11.3 / 6.8 / 5.9 MiB | 16.8 / 14.1 / 9.4 MiB |
| istio-proxy memory (frontend / backend / rogue) | 42.7 / 43.7 / 31.6 MiB | 55.5 / 48.0 / 37.6 MiB |
| Node CPU (allocatable_utilization, 4 nodes) | 19–22% | 28–35% |
| Node memory (allocatable_utilization, working-set) | ~62% | 68% |

Aggregation semantics: each row is a single time series — "avg/peak" are
across **time** for that container/pod/node. No cross-container or
cross-node averaging was applied.

## Container restarts (Kubernetes status, not metrics)

**All currently running demo containers reported `restartCount=0` at the
time of collection** (verified via `kubectl get pods -n mesh-demo` —
frontend, backend, rogue; app + sidecar containers each). This is a
point-in-time observation; historical restart behaviour is not inferred
from current status. Do not infer restart behaviour from Monitoring series
absence either.

## Small controlled request probe (not a load test)

Run via `kubectl exec` inside the **existing frontend pod** (authorized
`frontend` identity; sequential, concurrency 1, 30 requests, no new pods,
no infra change):

```json
{"requests": 30, "duration_s": 2.0, "throughput_rps": 15.01, "concurrency": 1,
 "p50_ms": 11.86, "p95_ms": 263.22, "p99_ms": 782.7,
 "min_ms": 8.53, "max_ms": 782.7, "mean_ms": 66.6, "codes": {"200": 30}}
```

**Label**: diagnostic connectivity probe — 30 sequential requests,
concurrency 1. Not a load test; not a capacity claim; the 15.01 rps is not
representative platform throughput. All 30 returned 200 through the mesh.

## Verification commands

```bash
# 1. Mesh control-plane telemetry pipeline connected (descriptors exist):
TOKEN=$(gcloud auth print-access-token)
curl -s -H "Authorization: Bearer $TOKEN" \
  "https://monitoring.googleapis.com/v3/projects/<PROJECT_ID>/metricDescriptors?filter=metric.type%3Dstarts_with(%22istio.io%2F%22)" \
  | python3 -c "import json,sys; print(len(json.load(sys.stdin).get('metricDescriptors',[])), 'istio descriptors')"
# observed: 16 istio.io/service/* + 8 istio.io/control/* = 24 descriptors

# 2. Live cross-cluster traffic series (client request_count):
#    filter: metric.type="istio.io/service/client/request_count"
#    observed: staging 200s (frontend loop), production 403s (rogue)

# 3. Application + mesh traffic logs:
gcloud logging read \
  'resource.type="k8s_container" AND resource.labels.namespace_name="mesh-demo"
   AND resource.labels.pod_name=~"frontend"' \
  --project <PROJECT_ID> --limit=5 --format='value(timestamp,textPayload)'
# observed: "[client] status=200 cluster=production version=1.0.0 ..." every 15s

# 4. Dashboards (console):
#    https://console.cloud.google.com/monitoring/dashboards?project=<PROJECT_ID>
```

## Known measurement limitations

- Percentiles are per-300 s alignment buckets, not request-level samples;
  summaries across buckets are labeled as such throughout.
- Client and server telemetry cadences differ (~65 s vs ~335 s effective) —
  client/server request totals do not reconcile exactly (50-request residual
  gap documented above).
- The `k8s_pod`/`k8s_container` views publish cumulative values with
  implausibly large magnitudes — excluded from reporting, flagged for the
  Google support case.
- The `alert_email` channel is unset, so alerts surface in the console only.
- No alert firing has been exercised live — policies exist and are enabled,
  but firing behaviour is untested.
