# Architecture — Multi-Cluster Service Mesh Governance

> Status: **Approved design** (Stage 1). This document is the single source of truth for
> the platform architecture. Significant decisions are recorded as ADRs in
> [`docs/adr/`](./adr/).

## 1. What this platform does

A governance platform for running services across multiple GKE clusters with:

- **Consistent identity and trust** — every cluster joins one GKE Fleet and one
  Cloud Service Mesh, so a service in `development` can talk to its peer in
  `production` over mutual TLS with uniform policy.
- **Declarative governance** — Terraform owns *infrastructure* (VPC, clusters,
  fleets, security); Config Sync owns *in-cluster configuration* (namespaces,
  policies, workloads) from Git.
- **Supply-chain security** — Artifact Registry + Binary Authorization ensure only
  signed images run.
- **Central observability** — Cloud Monitoring/Logging aggregate mesh, cluster,
  and workload telemetry from all clusters.

## 2. High-level architecture

```mermaid
flowchart TB
    subgraph GH["GitHub repository"]
        REPO["this repo<br/>(terraform + config-sync + app)"]
        CI["GitHub Actions<br/>fmt / validate / plan / apply"]
    end

    subgraph GCP["GCP project: cycleft-517515"]
        direction TB

        subgraph VPC["Custom VPC: mesh-vpc (10.10.0.0/16)"]
            DEV["GKE dev (zonal)<br/>10.10.0.0/22"]
            STG["GKE staging (zonal)<br/>10.10.32.0/22"]
            PRD["GKE prod (zonal)<br/>10.10.64.0/22"]
            ADD["additional clusters<br/>(for_each, 10.10.96.0/19 pool)"]
            NAT["Cloud NAT + Router<br/>(private node egress)"]
        end

        FLEET["GKE Fleet (host = project)<br/>members: all clusters"]

        subgraph MESH["Cloud Service Mesh (managed, TRAFFIC_DIRECTOR)"]
            CP["Google-managed control plane"]
            MTLS["mTLS + authz policies<br/>cross-cluster endpoint discovery"]
        end

        AR["Artifact Registry<br/>(app images)"]
        BZ["Binary Authorization<br/>(attestation-based admission)"]
        CS["Config Sync<br/>(fleet feature, GitOps)"]
        MON["Cloud Monitoring + Logging<br/>(dashboards, alerts, 30d logs)"]
    end

    REPO -->|"terraform apply (approved)"| GCP
    REPO -->|"config-sync/ dir"| CS
    CS --> DEV & STG & PRD & ADD
    CI -->|"OIDC → WIF, no keys"| GCP
    CI -->|"build, sign, attest, push"| AR
    AR --> BZ
    BZ -->|"admit only attested images"| DEV & PRD
    DEV & STG & PRD & ADD -->|"membership"| FLEET
    FLEET --> CP
    CP --> MTLS
    DEV <-.->|"mTLS via mesh"| PRD
    MON -.->|"metrics/logs"| DEV & STG & PRD
```

## 3. Cluster topology

Three permanent primary clusters plus dynamically provisioned additional
clusters (via the `additional_clusters` Terraform variable). See
[ADR-0001](./adr/ADR-0001-cluster-topology-and-sizing.md) for the full cost and
quota analysis.

| Cluster | Location | Machine type | Nodes | Release channel | Role |
|---|---|---|---|---|---|
| `development` | `us-central1-a` (zonal) | `e2-small` | 1 (autoscale 1–2) | RAPID | canary for mesh component updates |
| `staging` | `us-central1-b` (zonal) | `e2-small` | 1 (autoscale 1–2) | REGULAR | pre-prod validation |
| `production` | `us-central1-c` (zonal) | `e2-small` | 1 (autoscale 1–2) | REGULAR | governed workload target |

**Why zonal production (not regional)?** With `CPUS_ALL_REGIONS = 10` (audited
in Stage 0), a regional production cluster (3 nodes × 2 vCPU) consumes the entire
project CPU quota, leaving zero headroom for autoscaling or additional clusters,
and doubles node cost. Regional production is a *supported configuration* of our
GKE module — flipping one variable — documented as the graduation path in
ADR-0001 (requires a quota increase you must request manually).

**Additional clusters** come from `additional_clusters` (map). Validation
rejects keys named `development`, `staging`, or `production`, so the permanent
three can never be accidentally replaced. Each additional cluster is allocated
network space from a reserved pool automatically — see
[ADR-0002](./adr/ADR-0002-dedicated-custom-vpc-single-network.md) and
[networking.md](./networking.md#5-ip-allocation-plan).

## 4. Component decisions (summary)

| Concern | Decision | ADR |
|---|---|---|
| Network | One dedicated custom VPC; all clusters on the same network (required for cross-cluster mesh) | [ADR-0002](./adr/ADR-0002-dedicated-custom-vpc-single-network.md) |
| Mesh | Managed Cloud Service Mesh, Istio APIs, `TRAFFIC_DIRECTOR` implementation (managed `ISTIOD` is deprecated) | [ADR-0003](./adr/ADR-0003-managed-csm-traffic-director.md) |
| Fleet | All clusters registered to one fleet hosted in this project, via Terraform membership resources | [ADR-0004](./adr/ADR-0004-fleet-registration.md) |
| Config | Config Sync (fleet feature), GitOps from `config-sync/` in this repo, unstructured format | [ADR-0005](./adr/ADR-0005-config-sync-gitops.md) |
| Supply chain | Binary Authorization with real KMS-backed attestors; phased dry-run → enforce bootstrap | [ADR-0006](./adr/ADR-0006-binary-authorization-bootstrap.md) |
| Control plane | Private nodes; private endpoint **with public control plane restricted to authorized networks** during the learning phase | [ADR-0007](./adr/ADR-0007-control-plane-access.md) |
| Terraform | Provider `google` ~> 7.x, no `google-beta` unless required; local state initially with documented GCS backend bootstrap | [ADR-0008](./adr/ADR-0008-terraform-state-and-providers.md) |

## 5. Terraform module boundaries

```
terraform/
├── main.tf                  # API enablement, module wiring (composition root)
├── variables.tf             # project, region, additional_clusters, authorized networks
├── locals.tf                # permanent clusters, merged cluster map, naming, IP plan refs
├── outputs.tf               # cluster names/locations, fleet id, registry URL
└── modules/
    ├── networking/          # VPC, subnets + secondary ranges, router, NAT, firewall
    ├── gke/                 # one google_container_cluster per for_each entry
    ├── fleet/               # gke_hub memberships + fleet feature enablement
    ├── service-mesh/        # servicemesh feature + feature memberships, mesh firewall
    ├── security/            # Artifact Registry, Binary Authz, KMS attestor, IAM
    └── observability/       # log bucket retention, dashboards, alert policies
```

**Dependency flow** (explicit outputs, minimal `depends_on`):

```
networking ──subnet/secondary-range names──▶ gke ──cluster self-links──▶ fleet
                                                                              │
              service-mesh ◀──membership ids──────────────────────────────────┘
security ──▶ (registry URL consumed by CI + demo manifests)
observability (standalone; reads cluster labels via project-level resources)
```

Module contracts:

- **networking** outputs: `network_name`, `network_id`, `subnets` (map of
  cluster-name → subnet/secondary-range names), `nat_router` info.
- **gke** takes the `clusters` map (permanent + additional merged in root
  locals) and per-cluster network allocation; outputs cluster
  `name`/`location`/`self_link`/`endpoint`/`ca`.
- **fleet** consumes GKE cluster self-links; outputs membership names.
- **service-mesh** consumes membership ids; manages the mesh fleet feature and
  per-membership automatic management, plus the cross-cluster firewall ports.
- **security** is largely independent; consumes project id and produces
  registry URL + attestor names + the Binary Authz policy.

## 6. Fleet & mesh enrollment flow

1. Terraform creates clusters (gke module) — each cluster is born with
   Workload Identity and private nodes.
2. Terraform registers each cluster to the fleet (fleet module,
   `google_gke_hub_membership`).
3. Terraform enables the `servicemesh` fleet feature and sets
   `MANAGEMENT_AUTOMATIC` per membership (service-mesh module) — Google then
   provisions and keeps the managed `TRAFFIC_DIRECTOR` control plane current.
4. A new (additional) cluster automatically gets steps 2–3 because it is part of
   the same `for_each` collection — **new clusters join the fleet and the mesh
   without module edits**.
5. Namespace injection is opt-in per namespace (`istio-injection=enabled`),
   applied through Config Sync, not by hand.

Cross-cluster requirements honored by design: same VPC, same fleet, firewall
ports open (15008/15012/15014/15020), NEGs auto-annotated by the mesh
(informational — no Ingress/Gateway exists, so NEGs are not an acceptance
criterion; runtime tests are pending infrastructure deployment).

## 7. Observability model

- Cluster/system metrics & logs flow via GKE's built-in Cloud Monitoring/Logging
  integration (enabled on every cluster).
- Mesh telemetry (request counts, latency, mTLS status) flows to Cloud
  Monitoring via the managed control plane — visible in the Service Mesh console
  pages and queryable as `istio.io/` metrics.
- The observability module creates: a log bucket with **30-day retention**, two
  example dashboards (fleet health, mesh services), and alert policies
  (node-not-ready, control-plane failures, high 5xx rate).
- See [observability design](./observability.md) (authored at Stage 9).

## 8. Cost model at a glance

Approximate us-central1 on-demand (full-time running):

| Item | Qty | ≈ Monthly |
|---|---|---|
| GKE cluster management fee ($0.10/hr each) | 3 | $219.00 |
| GKE free tier credit (1 zonal cluster) | −1 | −$74.40 |
| e2-small nodes (~$12.15/mo) | 3 | $36.45 |
| Cloud NAT (VM-charge + IP, excl. traffic) | 3 nodes | $6.62 (see networking.md §6) |
| Artifact Registry / Monitoring / Logging | — | ~0 (free tier) |
| **Total** | | **≈ $188/month** |

Mental model for a learning project: **≈ $0.26/hour while everything is up**.
Levers: scale node pools to 0 when idle, delete additional clusters when done,
or `terraform destroy` between study sessions (full cost analysis and cleanup
procedure in [cost-estimation.md](./cost-estimation.md) and
[cleanup-guide.md](./cleanup-guide.md)).

## 9. Security model at a glance

- **Network**: private nodes (no public IPs), VPC-internal only traffic, Cloud
  NAT for egress, control plane restricted to authorized networks (ADR-0007).
- **Identity**: no exported service-account keys; CI uses Workload Identity
  Federation (OIDC from GitHub); in-cluster workloads use GKE Workload
  Identity.
- **Supply chain**: images only from our Artifact Registry; Binary
  Authorization admits only images with a valid attestation (with a documented
  phased bootstrap, ADR-0006).
- **In-cluster**: namespaces labeled per environment, default-deny network
  policies, mesh `AuthorizationPolicy` + strict mTLS, least-privilege RBAC.
- **Audit**: GKE server audit logs to Cloud Logging (default); Data Access audit
  config documented in security.md (Stage 6).

## 10. What Stage 1 does *not* do

No infrastructure is provisioned. The next stage (Stage 2) rebuilds the
Terraform root according to this design, then each module is implemented in its
own stage with validation.
