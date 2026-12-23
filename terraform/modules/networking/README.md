# networking

Dedicated custom VPC for the multi-cluster governance platform.

## Resources created

| Resource | Purpose |
|---|---|
| `google_compute_network` | Custom-mode VPC (no auto subnets), regional routing |
| `google_compute_subnetwork` (per cluster) | Primary (node) range + `-pods` / `-services` secondary ranges, private Google access, VPC flow logs (5s/50%) |
| `google_compute_router` + `google_compute_address` + `google_compute_router_nat` | Single NAT gateway for all subnets in the region (nodes **and** pods egress), 2048 min ports/VM, static egress IP, logging on |
| `google_compute_firewall` ×4 | Cross-cluster pod traffic (official mesh rule), explicit mesh ports, Google health checkers, IAP SSH (dormant) |
| `terraform_data.cidr_validation` | **Blocking** overlap validation (plan fails on any overlapping range) |

## Inputs

- `project_id`, `region`, `vpc_name`, `vpc_cidr`
- `subnets`: map keyed by cluster name → `{ cidr, pods, services, region? }`
  Sizing minimums enforced (`nodes ≤ /24`, `pods ≤ /23`, `services ≤ /24`).
- `reserved_ranges`: extra CIDRs included in the overlap check (the root
  module passes each cluster's control-plane /28 here).

## Blocking CIDR validation

`terraform_data.cidr_validation` carries a `lifecycle.precondition` that
pairwise interval-checks **nodes + pods + services + reserved** ranges and
names the conflicts in the error. Preconditions abort `terraform plan`, unlike
`check` blocks (warning-only). The resource input embeds the range map so any
range change re-triggers evaluation.

## Firewall matrix (default-deny posture)

VPC-implied rules: **all ingress denied, all egress allowed**. Explicit rules:

| Rule | Source | Target | Traffic | Why |
|---|---|---|---|---|
| `allow-cross-cluster-pods` (prio 900) | all clusters' **pod CIDRs** | tag `gke-nodes` | tcp, udp, icmp, esp, ah, sctp | Official Cloud Service Mesh multi-cluster guidance (`istio-multicluster-pods`): cross-subnet pod traffic incl. HBONE/mTLS 15008, xDS, app ports, probes, PMTUD |
| `allow-mesh` | all clusters' pod CIDRs | tag `gke-nodes` | tcp 15001,15006,15008,15012,15014,15020,15021,15090 | Explicit audit subset of the above (mesh-critical ports) |
| `allow-health-checks` | 35.191.0.0/16, 130.211.0.0/22 | tag `gke-nodes` | tcp | Google LB/NEG health checkers |
| `allow-iap-ssh` | 35.235.240.0/20 | tag `ssh-via-iap` | tcp 22 | IAP-tunnelled SSH; dormant (no VM carries the tag) |

Scope notes:
- **Intra-cluster traffic needs no rule here** — GKE auto-creates per-cluster
  rules (control plane→nodes, same-subnet traffic).
- The previous catch-all `allow-internal` (all protocols, whole VPC, all
  targets) was removed as broader than Google's official guidance.
- Hardening option: dropping `esp`/`ah`/`sctp` from the cross-cluster rule
  deviates from official guidance; do it only if no workload needs those
  protocols.

## Pod-capacity note

This module validates CIDR *sizes and overlap* only. Node capacity per pod
range is a function of the GKE per-node block allocation (110 pods/node → /24
per node; 64 → /25) and is enforced at the **root** module
(`terraform_data.pod_capacity_validation`), which knows both the pod prefixes
and the intended cluster maxima.

## Stage 4 contract

Node pools must be created with network tag **`gke-nodes`** — the
cross-cluster, mesh, and health-check rules all target it.

## Outputs

`network_name`, `network_self_link`, `network_id`, `subnets` (per-cluster
name/self-link/region/secondary-range names), `nat_router_name`, `nat_name`,
`nat_ip`.
