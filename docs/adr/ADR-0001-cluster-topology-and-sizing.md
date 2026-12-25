# ADR-0001: Cluster Topology and Sizing

- Status: Accepted (2026-12-15)
- Deciders: platform owner (you) with platform engineer (me)
- Relates to: README.md (architecture), docs/networking.md

## Context

Three permanent clusters (development, staging, production) plus optional
additional clusters. Constraints from the Stage 0 audit:

- `CPUS_ALL_REGIONS` quota = **10 vCPUs** (project-wide). Every GKE node
  consumes its machine type's vCPU count against this quota.
- GKE charges a **$0.10/cluster/hour management fee** regardless of mode; a
  $74.40/month free-tier credit covers **one zonal** cluster's fee (regional
  cluster fees are explicitly excluded from the credit).
- e2 shared-core machine types (`e2-small`: 2 vCPU / 2 GB, ≈ $12.15/mo) are the
  cheapest viable nodes for mesh sidecar workloads.
- The initial `locals.tf` proposed `e2-standard-2` (2 vCPU / 4 GB, ≈ $24/mo)
  with 1 node per cluster — double the node cost of e2-small for no benefit in
  a demo workload.

## Options considered

| Option | vCPU used | Node cost/mo | Fee effect | Notes |
|---|---|---|---|---|
| **A. All zonal, 1 node each (chosen)** | 6 / 10 | ~$36 | credit covers 1 cluster | 4 vCPU headroom for autoscale + additional clusters |
| B. Regional production (1 node/zone) | 10 / 10 | ~$61 | credit unchanged | HA, but zero quota headroom; no room for additional clusters |
| C. Autopilot everywhere | n/a (pod-based) | ~$10–25 pods | same fee | No node-pool control; conflicts with brief's node-pool/autoscaling requirements |

## Decision

- **development**: zonal `us-central1-a`, `e2-small`, node autoscaling 1–2,
  GKE **RAPID** channel (serves as the fleet's early-adopter for Cloud Service
  Mesh component updates, per Google's recommendation).
- **staging**: zonal `us-central1-b`, `e2-small`, autoscaling 1–2, **REGULAR**.
- **production**: zonal `us-central1-c`, `e2-small`, autoscaling 1–2,
  **REGULAR**.
- Additional clusters default to `e2-small`, 1 node, REGULAR, and are
  configurable per-cluster (machine type, node count, autoscaling, zonal or
  regional location, labels).

All clusters: Dataplane V2 (better NetworkPolicy + telemetry), auto-repair and
auto-upgrade via release channels, Workload Identity, private nodes, Cloud
Logging/Monitoring SYSTEM mode.

## Consequences

- Total ≈ $185/mo full-time; ≈ $0.26/hour mental model. Node pools can be
  scaled to 0 when idle (fee still accrues — only deletion stops it).
- **Pod capacity** (corrected after review): GKE allocates a /24 pod block per
  node at the default 110 pods/node, so the /21 primary pod ranges support
  **8 nodes** (not 18) and the /23 additional-cluster pod ranges support
  **2 nodes** (not 4). Enforced by blocking Terraform validation.
- **Aggregate quota**: individual `max_node_count` values sum far beyond
  `CPUS_ALL_REGIONS = 10` (e.g. all three permanent clusters at max = 6 nodes
  = 12 vCPUs). Full simultaneous scale-out is impossible; the 6th node fails at
  the GCP API. Documented in docs/networking.md §7a.
- **Graduation path to regional production**: flip production
  `location` to `us-central1` (module supports it). Requires raising
  `CPUS_ALL_REGIONS` (Owner can request via IAM & Admin → Quotas) — an explicit
  manual action, documented in the deployment guide.
- e2-small limitations (operational): shared-core E2 provides burstable
  baseline CPU (throttling/steal under sustained load); 2 GB RAM is tight
  once mesh system pods (`istio-cni-node` ~100m/100Mi per node,
  `mdp-controller` 50m/128Mi) and per-pod sidecars (~256Mi each) are
  scheduled — allocatable CPU/memory must be inspected on real nodes after
  provisioning. Escape hatch: `e2-medium` (same 2 vCPU, 4 GB, +$12/mo, no
  quota change); machine types are not changed without presenting cost/quota
  implications first.
- **Regional node pools use TOTAL node counts** (`total_min/total_max_node_count`),
  so the pod-capacity rule (/23 = 2 nodes at 110 pods/node) holds regardless
  of zone count; static regional pools are rejected.
- Zonal production trades 99.95%→99.5% control-plane SLA — acceptable for a
  learning platform, revisited on the graduation path.
