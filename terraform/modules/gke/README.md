# gke

One private GKE cluster (and one autoscaling node pool) per entry of the
`clusters` map — the same code path for permanent and additional clusters.

## Design decisions

| Aspect | Choice | Why |
|---|---|---|
| Nodes | `enable_private_nodes = true` | No node has a public IP; egress via Cloud NAT only |
| Control plane | Public endpoint **restricted** to `authorized_networks` (ADR-0007) | Developer workflow without a bastion; hardening step documented (`enable_private_endpoint = true`) |
| Networking | VPC-native alias IPs on the networking module's secondary ranges | Cross-cluster pod routing within one VPC (mesh requirement) |
| Dataplane V2 | `datapath_provider = ADVANCED_DATAPATH` | Built-in NetworkPolicy enforcement + richer telemetry; the legacy `network_policy` addon is deliberately NOT set (mutually exclusive) |
| Pod density | `default_max_pods_per_node` pinned (default 110 → /24 pod block/node) | Keeps the root pod-capacity arithmetic truthful; variable validation restricts to 110/64 |
| Upgrades | `release_channel` (RAPID dev, REGULAR staging/prod) + `management.auto_upgrade/auto_repair` | Google-managed upgrades; dev canaries mesh component updates |
| Identity | Dedicated least-privilege node SA per cluster (logging/monitoring roles only) + Workload Identity on cluster and pool | No default Compute SA; no exported keys |
| Cost | `cost_management_config` enabled, 25 GB pd-balanced disks, e2 machine types | Billing-export visibility; smallest viable footprint |
| Telemetry | Full logging/monitoring components | Cloud Service Mesh observability depends on it |

## Node counts and autoscaling — zonal vs regional semantics

`max_node_count` means **total nodes** for both profiles:

- **Zonal**: `initial_node_count = node_count`; autoscaling uses
  `min_node_count`/`max_node_count` (per zone == total for a single zone).
- **Regional** (`location` = a region): pools start **empty**
  (`initial_node_count = 0`) and autoscaling uses
  `total_min_node_count`/`total_max_node_count`. This is deliberate: GKE's
  plain `min/max_node_count` are **per zone** for regional pools, so a max of 2
  would mean 2 × zones nodes — silently exceeding the pod-range node capacity
  (a /23 supports 2 node blocks TOTAL at 110 pods/node). Static regional pools
  are rejected by validation for the same reason.

The root pod-capacity precondition therefore stays uniform: `max_node_count`
vs `2^(node-block-prefix − pod-range-prefix)`.

## Node upgrade settings

`upgrade_settings` is **explicitly configured on every pool** — never GKE
defaults by omission — and uses the **surge upgrade** mechanism:

| Profile | max_surge | max_unavailable | Behavior |
|---|---|---|---|
| Pod-range headroom (root-computed) | 1 | 0 | Create-before-drain: zero-downtime; needs 1 extra pod block (zonal) or up to `max_node_count` extra blocks (regional, surge is per zone) |
| Capacity-tight pod range | 0 | 1 | Drain-before-create: brief per-node disruption, **no extra pod blocks** |

`auto_upgrade = true` (release channels) only decides *when* upgrades happen;
`upgrade_settings` decides *how*. The root module computes
`upgrade_surge_allowed` from the pod-range node-block arithmetic and a
blocking precondition enforces it.

## Node service account IAM

Each cluster gets a dedicated least-privilege SA (`gke-nodes-<cluster>`) with:

| Role | Purpose |
|---|---|
| `roles/container.defaultNodeServiceAccount` | Google's GA minimal role for custom node SAs (node registration, logging write, monitoring write, legacy autoscaler metrics) |
| `roles/logging.logWriter` | Node/workload log ingestion |
| `roles/monitoring.metricWriter` | Metrics ingestion |
| `roles/monitoring.viewer` | Metric reads for monitoring correlation |
| `roles/stackdriver.resourceMetadata.writer` | Resource metadata correlation in Cloud Monitoring |

Artifact Registry read is granted later by the security module (Stage 6).
The Terraform principal must hold `iam.serviceAccounts.actAs` on these SAs to
create node pools (the Owner account does; the future CI WIF principal will
need it too — Stage 11 requirement).

## Operational notes on e2-small nodes (read after provisioning)

- **Shared-core E2**: the 2 vCPUs are burstable with a baseline fraction of
  full-core performance; sustained CPU is throttled and "stolen" time can
  appear under load. Fine for demo traffic; do not benchmark meshes on them.
- **2 GB RAM is tight**: system pods (kube-proxy/CNI, `istio-cni-node`
  ~100m/100Mi, `mdp-controller` 50m/128Mi) plus each injected sidecar
  (~100–250m CPU, 256Mi+) leave limited allocatable headroom. Expect OOM
  risk with >2–3 sidecar pods per node.
- **Verify after provisioning** (they are plan-time unknowns):
  `kubectl describe node <node>` → check `Allocatable: cpu/memory`,
  `kubectl get nodes -o wide`, and watch `THROTTLED`/OOM events during demos.
- If pressure appears: `e2-medium` (same 2 vCPU, 4 GB, ≈ +$12/mo, zero quota
  change) is the documented escape hatch — machine types are NOT changed
  without presenting cost/quota implications first.

## Security configuration (as built)

- Private nodes: **enabled** (no node has a public IP).
- Control plane: **public endpoint, restricted** to `authorized_networks` —
  this is a different setting from private nodes; the fully private endpoint
  (`enable_private_endpoint = true`) is a documented hardening step, NOT the
  current configuration.
- `0.0.0.0/0` / `::/0` in authorized networks: **rejected by validation**.
- Workload Identity: enabled on cluster and pools (`GKE_METADATA`).
- Legacy metadata endpoints: disabled (`disable-legacy-endpoints`).
- Node network tag: `gke-nodes` on every pool (firewall contract).
- `default_max_pods_per_node`: 110 (pinned, capacity-coupled).
- Dataplane V2: enabled.
- Deletion protection: production only.

## Stage 3 contract

All node pools carry network tag **`gke-nodes`** — the cross-cluster, mesh,
and health-check firewall rules target it.

## Inputs

`project_id`, `network_name`, `subnets` (networking module output),
`control_plane_cidrs`, `authorized_networks`, `max_pods_per_node`,
`node_disk_size_gb`, `clusters`.

## Outputs

`clusters` (name/location/self_link/endpoint/CA/node SA/node tags/max pods),
`node_service_accounts`.

## Governance guards

- Precondition: every cluster has a subnet and a control-plane /28.
- Variable validation: known release channels, min ≤ max, valid CIDRs,
  `max_pods_per_node ∈ {110, 64}` (coupled to root capacity arithmetic).
