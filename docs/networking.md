# Networking Design

> Status: **Approved design** (Stage 1). Implementation lands in Stage 3
> (`terraform/modules/networking/`). All CIDR values in this document were
> validated against the GCP environment audited in Stage 0.

## 1. Constraints discovered in Stage 0

| Fact | Consequence |
|---|---|
| Existing `default` network is auto-mode, using `10.128.0.0/9` space (subnets `10.128.0.0/20` … `10.232.0.0/20` across regions) | We never touch it; our custom VPC must avoid it *in case of any future peering* |
| No VPC peerings, VPNs, or reserved allocations exist | Entire private space is effectively free for our dedicated VPC |
| Cloud Service Mesh multi-cluster requires all clusters on the **same VPC network** | One custom VPC hosts every cluster (ADR-0002) |
| Private GKE nodes need internet egress (image pulls from public registries during bootstrap, API access) | Cloud Router + Cloud NAT required |

## 2. The dedicated VPC

- Name: `mesh-vpc`
- Subnet mode: **custom** (never auto — auto-mode would allocate the same
  `10.128.0.0/9` space as the default network and cannot host per-cluster
  secondary ranges cleanly)
- Routing mode: regional (no inter-region routing needed; single-region project)
- The `default` network is **never modified or deleted** by this project.

## 3. Per-cluster IP requirements

Each GKE cluster in this VPC needs four disjoint ranges:

1. **Primary (nodes)** — VM NICs on the subnet.
2. **Secondary: pods** — must be large enough for `nodes × max-pods-per-node`
   (default 110). Sized /21–/23.
3. **Secondary: services** — ClusterIPs. Sized /22–/24.
4. **Control plane /28** — for private clusters, a `172.16.0.0/28`-style range
   **outside the VPC's primary ranges** (GKE requirement: must not overlap the
   subnet or any secondary range).

Sizing rationale: pods ranges dominate. A `/21` (2,046 IPs) supports ~18 nodes
at full 110-pod density — far more than our 1–3 node clusters — while leaving
most of the VPC as future reserve. This is deliberately smaller than Google's
default `/14` suggestion because this is a governed learning platform where
address hygiene is a goal, not an afterthought; ranges can be enlarged by
recreating a cluster (documented in the cleanup guide).

## 4. Region layout

All clusters are in `us-central1` (single region keeps NAT, flow costs, and
cross-cluster mesh latency trivial). Zonal clusters are spread across zones
`a`, `b`, `c` for a small realism/availability benefit at zero cost.

## 5. IP allocation plan

**VPC budget: `10.10.0.0/16`** (65,534 IPs; disjoint from the default network's
`10.128.0.0/9`).

### 5.1 Permanent primary clusters

| Cluster | Subnet (nodes) | Pods secondary | Services secondary | Control plane /28 |
|---|---|---|---|---|
| development | `10.10.0.0/22` (0–3) | `10.10.8.0/21` (8–15) | `10.10.16.0/22` (16–19) | `172.16.0.0/28` |
| staging | `10.10.32.0/22` (32–35) | `10.10.40.0/21` (40–47) | `10.10.48.0/22` (48–51) | `172.16.1.0/28` |
| production | `10.10.64.0/22` (64–67) | `10.10.72.0/21` (72–79) | `10.10.80.0/22` (80–83) | `172.16.2.0/28` |

Gaps between blocks (e.g. `10.10.4.0–10.10.7.255`) are intentional slack so a
cluster's ranges can be widened in place later without renumbering others.

### 5.2 Additional-cluster pool (deterministic, formula-driven)

Reserved pool: **`10.10.96.0/19`** — room for **8 additional clusters**, each
getting a `/22` subdivided into nodes `/24`, services `/24`, pods `/23`
(510 pod IPs — sufficient for small clusters), plus control plane
`172.16.{3+i}.0/28`.

For additional cluster index `i` (0-based, derived from
`sort(keys(var.additional_clusters))`):

```
base    = cidrsubnet("10.10.96.0/19", 3, i)   # e.g. i=0 → 10.10.96.0/22
nodes   = cidrsubnet(base, 2, 0)              # 10.10.96.0/24
services= cidrsubnet(base, 2, 1)              # 10.10.97.0/24
pods    = cidrsubnet(base, 1, 1)              # 10.10.98.0/23
cp      = 172.16.{3+i}.0/28                   # 172.16.3.0/28 for i=0
```

| i | Cluster block | Nodes | Services | Pods | CP |
|---|---|---|---|---|---|
| 0 | 10.10.96.0/22 | .96.0/24 | .97.0/24 | .98.0/23 | 172.16.3.0/28 |
| 1 | 10.10.100.0/22 | .100.0/24 | .101.0/24 | .102.0/23 | 172.16.4.0/28 |
| … | (step 4 in 3rd octet) | | | | … |
| 7 | 10.10.124.0/22 | .124.0/24 | .125.0/24 | .126.0/23 | 172.16.10.0/28 |

Because allocation is a pure function of the sorted key index, **adding** a
cluster appends the next index without disturbing existing ones; **removing**
one leaves a gap (harmless — documented in the removal procedure). Adding more
than 8 additional clusters is rejected by input validation.

`10.10.128.0/17` remains untouched as strategic reserve.

### 5.3 Overlap verification

- Primary blocks vs additional pool: disjoint (96 < 96).
- Within each cluster: nodes/pods/services/CP disjoint by construction.
- Against the `default` network: `10.10.0.0/16` ∩ `10.128.0.0/9` = ∅.
- The networking module additionally asserts non-overlap at plan time using
  Terraform preconditions (implemented Stage 3).

## 6. Cloud NAT

- One Cloud Router + one Cloud NAT gateway on `mesh-vpc` in `us-central1`,
  covering **all** subnets and **all** primary/secondary ranges.
- Configuration: manual NAT IP allocation (1 static IP), all ports dynamic,
  min ports/VM 2048 (avoids port exhaustion with many pods).

### Cost (official formula)

| Component | Rate |
|---|---|
| NAT gateway VM-hour charge | $0.0014 per VM-hour, per VM using the NAT (up to 32 VMs) |
| NAT IP | $0.005 per IP-hour |
| Data processing | $0.045 per GiB processed (usage-dependent, excluded below) |

Estimated monthly cost for clusters running continuously (720 h), **excluding
traffic processing**:

| Nodes | VM-hour charge | NAT IP | Total |
|---|---|---|---|
| 3 | $3.02 | $3.60 | **$6.62** |
| 6 | $6.05 | $3.60 | **$9.65** |
| 10 | $10.08 | $3.60 | **$13.68** |

Actual cost varies with usage: every GiB of internet-bound traffic processed
by the NAT adds $0.045. Private Google Access (below) keeps Google API traffic
(image pulls, telemetry) off the NAT entirely, so the traffic component stays
small for this platform.

### Operational notes on selected settings

- **`ALL_SUBNETWORKS_ALL_IP_RANGES`**: the NAT applies to every subnet **in
  the NAT's region**, including all primary and secondary ranges — nodes and
  pods both egress through it. Caveat: it is region-scoped; an additional
  cluster hosted outside `us-central1` would need its own router + NAT
  (currently a documented limitation of the module).
- **Private Google Access** (enabled on every subnet): private nodes reach
  Google APIs (Artifact Registry, GCR, monitoring endpoints) via private
  routing without consuming NAT data processing — cheaper and keeps Google API
  traffic out of the NAT audit trail.
- **Cloud Router**: exists solely to host the NAT; no BGP peers configured, so
  no additional cost.
- **Static NAT IP (`MANUAL_ONLY`)**: predictable egress address for
  allowlisting by external services; survives NAT gateway reconfiguration.
  Billed as the $0.005/IP-hour above.
- **`min_ports_per_vm = 2048`**: GCP's default 64 ports/VM exhausts quickly
  with pod-dense nodes making many outbound connections; raising the reserve
  is cost-neutral.
- **Flow logs** (5 s aggregation, 0.5 sampling, full metadata): ingestion cost
  scales with traffic volume; the observability module sets 30-day retention
  on the `_Default` bucket. Per-subnet flow logging can be disabled to save
  cost if needed.

## 7. Firewall design (default-deny posture)

VPC-implicit rules apply: **ingress denied by default, egress allowed**.
Everything below is an explicit, justified exception.

Scope basis (verified against
`cloud.google.com/service-mesh/docs/operate-and-maintain/multi-cluster`):
*"GKE automatically adds firewall rules to each node to allow traffic within
the same subnet."* Intra-cluster traffic is therefore GKE-managed (control
plane→nodes, same-subnet pod traffic). Only **cross-subnet** traffic needs
explicit rules, because each cluster lives on its own subnet. Google's
official multi-cluster guidance (`istio-multicluster-pods`, priority 900)
allows `tcp,udp,icmp,esp,ah,sctp` from **all cluster pod CIDRs** to **all
cluster node tags** — our rules implement exactly that, scoped to our VPC.

| Rule | Direction | Source → Target | Protocol/Ports | Purpose |
|---|---|---|---|---|
| `allow-cross-cluster-pods` | ingress | all clusters' **pod CIDRs** (auto-derived) → nodes tagged `gke-nodes` | TCP, UDP, ICMP, ESP, AH, SCTP (priority 900) | Network-layer containment for cross-cluster pod traffic: keeps the L3 blast radius to our pod CIDRs. **Dataplane V2 caveat (Stage 12)**: DPv2 NetworkPolicy never matches pod traffic via `ipBlock`, so the Kubernetes-layer policy does NOT rely on these CIDRs — in-cluster admission is governed by the mesh (STRICT mTLS + AuthorizationPolicy); this VPC rule remains the outer containment |
| `allow-mesh` | ingress | all clusters' pod CIDRs → `gke-nodes` | TCP 15001, 15006, 15008, 15012, 15014, 15020, 15021, 15090 | Explicit audit subset of the above — the mesh-critical ports, documented individually |
| `allow-health-checks` | ingress | `35.191.0.0/16`, `130.211.0.0/22` → `gke-nodes` | TCP | Google health-checkers for LB/NEG backends |
| `allow-iap-ssh` | ingress | `35.235.240.0/20` → tagged `ssh-via-iap` | TCP 22 | IAP-tunnelled SSH; dormant — no VM carries the tag by default |

Deliberate removals vs the original design: the catch-all
`allow-internal-ingress` (all protocols from the whole `10.10.0.0/16` to *all*
targets) was broader than Google's official guidance and has been removed.
Sources are now pod CIDRs only, targets are node-tagged VMs only.

Hardening option: `esp`/`ah`/`sctp` exist in Google's official rule to avoid
breaking IPsec/SCTP workloads; a hardened variant may drop them once workload
protocols are known. TCP/UDP/ICMP must stay.

Stage 4 contract: the GKE module must tag all node pools with **`gke-nodes`**.

## 7a. Pod capacity verification

GKE does **not** hand out individual pod IPs from a shared pool: it allocates a
pod CIDR block **per node** from the cluster's pod range:

| `max_pods_per_node` | Per-node block allocated |
|---|---|
| 110 (GKE default) | **/24** |
| 64 | **/25** |

Therefore: **node capacity = 2^(per-node block prefix − pod-range prefix)** —
*not* total pod IPs ÷ pods-per-node. A /23 holds 510 IPs but only **two /24
node blocks**.

| Pod range | Nodes @ 110 pods/node (/24 each) | Nodes @ 64 pods/node (/25 each) |
|---|---|---|
| /21 (primary clusters) | **8** | 16 |
| /23 (additional clusters) | **2** | 4 |

| Cluster type | Pod range | Max nodes @ 110 pods/node | Planned max | Guard |
|---|---|---|---|---|
| development / staging / production | /21 | 8 | 2 (autoscale) | root precondition |
| additional cluster i | /23 | **2** | ≤ 2 | variable validation + root precondition |

Node counts mean **total nodes** for both profiles: regional node pools use
`total_min/total_max_node_count` (GKE's plain min/max are per zone, which
would multiply past the pod-range node capacity), pools start empty, and
static regional pools are rejected.

**Upgrade surge also consumes pod blocks**: surge replacement nodes get their
own /24 pod block each — zonal surge adds 1 temporary node, regional surge is
per zone (worst case +`max_node_count`). The platform therefore applies an
**adaptive surge policy**: clusters whose pod range hosts
`max_node_count + surge-extra` upgrade with `max_surge = 1 /
max_unavailable = 0`; capacity-tight clusters (a /23 additional cluster at max
2, zonal or regional) upgrade **surge-free** (`max_surge = 0 /
max_unavailable = 1`), which needs no extra blocks. Both modes are guarded by
the blocking root precondition.

Design choice: keep the default `110 pods/node` and restrict additional
clusters to **2 nodes**. A four-node additional cluster would require
explicitly setting `max_pods_per_node = 64` in the Stage 4 GKE configuration
(/25 per node → 4 blocks in a /23) — that setting is **not assumed**; if Stage
4 adopts it, the validation in `terraform/variables.tf` and the capacity locals
in `terraform/locals.tf` must be updated together. Both guards are blocking
(plan fails) and name the offending cluster.

### Aggregate CPU quota (CPUS_ALL_REGIONS = 10)

Individual cluster maximums **cannot** all be reached simultaneously — the
project-wide quota allows only **5 e2-family nodes** (10 vCPUs ÷ 2 vCPU/node):

| Configuration | Nodes | vCPUs | vs quota 10 |
|---|---|---|---|
| Steady state (1 node × 3 clusters) | 3 | 6 | OK |
| One cluster autoscaled to max | 4 | 8 | OK |
| All three permanent at max (2 each) | 6 | 12 | **exceeds** |
| Permanent max + 1 additional cluster at max | 8 | 16 | **exceeds** |
| Theoretical all-max (3×2 + 8×2) | 22 | 44 | **far exceeds** |

Consequences: autoscaling the fourth node project-wide succeeds; a sixth node
(e.g. all three permanent clusters at max simultaneously) fails at the GCP API
with a quota error. Terraform cannot pre-enforce GCP quotas — only the API
enforces them at apply/scale time. Options if more headroom is ever needed:
request a `CPUS_ALL_REGIONS` increase (manual, Owner action), or lower
`max_node_count`. For the learning profile (3 nodes steady-state) the quota is
comfortable.

## 8. VPC Flow Logs

- Enabled on each cluster subnet, sampled at 0.5, with 5s aggregation
  interval — enough to demonstrate traffic governance without doubling log
  costs. Metadata "include-all".
- Flow logs land in Cloud Logging; the observability module (Stage 9) sets a
  30-day retention on the `_Default` bucket, which contains them.

## 9. Private nodes & egress path

```
Pod → node (private IP) → Cloud NAT (single external IP) → internet
Control plane: private node↔master via VPC peering created by GKE (automatic)
Developer access: authorized networks (ADR-0007)
```

No VM in this VPC has a public IP. The NAT egress IP is the only external
address surfaced by the platform (plus any LB IPs we create later).

## 10. Cross-cluster connectivity model

Because all clusters share `mesh-vpc`:

- Pod IPs are routable across subnets (secondary ranges are
  VPC-level resources) — subject to firewall rules above.
- The managed mesh control plane programs cross-cluster endpoint discovery via
  fleet membership; no VPN/multi-cluster Gateway is needed.
- K8s Service CIDRs (e.g. `10.10.16.0/22`) differ per cluster **and** are only
  cluster-local; cross-cluster service access uses mesh endpoints (aggregated
  pod IPs via fleet-based endpoint discovery), not ClusterIPs — this is why
  overlapping service ranges would be acceptable but we still keep them unique
  for hygiene.

## 11. GKE-generated firewall rules (expected after cluster creation)

GKE creates, per cluster (hashes assigned at creation; inspect with
`gcloud compute firewall-rules list --filter='name~^gke'`):

| Rule | Source | Target | Effect |
|---|---|---|---|
| `gke-<cluster>-<hash>-vms` | the cluster's **own subnet primary range** | its node/pod-tagged VMs | allows same-subnet VMs → nodes/pods |
| `gke-development-<hash>-all` | **`10.10.8.0/21`** (Development Pod CIDR) | Development node tag | intra-cluster Pod communication |
| `gke-staging-<hash>-all` | **`10.10.40.0/21`** (Staging Pod CIDR) | Staging node tag | intra-cluster Pod communication |
| `gke-production-<hash>-all` | **`10.10.72.0/21`** (Production Pod CIDR) | Production node tag | intra-cluster Pod communication |
| `gke-<cluster>-<hash>-inkubelet` / `-exkubelet` | per GKE's generation (internal/external variants) | that cluster's nodes | kubelet health/read-only port **TCP 10255** |
| `gke-<cluster>-<hash>-master` | control-plane range | that cluster's nodes | **conditional** on the control-plane connectivity architecture (authorized-networks public endpoint vs private endpoint/peering) |
| `l7-default` (and any Ingress/Gateway health-check rules) | Google health-check ranges | nodes | **conditional** — the current architecture has neither Ingress nor Gateway |

All GKE-generated rules above are **expected, not yet observed** — they are
listed from Google's documented behavior and verified against the live
listing (`gcloud compute firewall-rules list --filter='name~^gke'`) only after
cluster creation.

**Design implication for firewall testing**: because `-vms` admits the
cluster's own subnet, an out-of-range VPC firewall test must source from a
**different cluster's subnet** (e.g., staging primary `10.10.32.0/22` →
development backend pod), which is outside all three pod CIDRs *and* the
target cluster's primary range, and matches no allow rule (implied deny).
Full procedure with evidence via a Connectivity Test:
`config-sync/README.md`, Phase B walkthrough test 8.

### Effective firewall policy evaluation (more than ordinary VPC rules)

A firewall-deny conclusion must account for **every** applicable mechanism,
not only the Terraform-managed VPC firewall rules:

| Mechanism | Present here? | Evaluation for the probe test |
|---|---|---|
| VPC firewall rules (Terraform-managed) | Yes | No allow rule matches the staging-subnet source → development pod (see the firewall table) |
| VPC firewall rules (GKE-generated `-vms`) | Yes (post-creation) | Staging's `-vms` sources the staging subnet but targets **staging** node tags only; the destination pod sits on a development-tagged node |
| `gke-development-<hash>-all` | Expected post-creation | Source `10.10.8.0/21` (Development Pod CIDR) → Development node tag. The staging probe VM's source (staging *subnet* range `10.10.32.0/22`) is not the Development Pod CIDR → no match |
| `gke-staging-<hash>-all` | Expected post-creation | Source `10.10.40.0/21` (Staging Pod CIDR) → Staging node tag. The probe VM source is outside the Staging Pod CIDR, and the destination is a *Development* node → no match |
| `gke-production-<hash>-all` | Expected post-creation | Source `10.10.72.0/21` (Production Pod CIDR) → Production node tag. Neither the source nor the destination matches → no match |
| `gke-<cluster>-<hash>-inkubelet` / `-exkubelet` | Expected post-creation | kubelet port **TCP 10255** scope (internal/external variants) — port 5000 is outside their scope |
| `gke-<cluster>-<hash>-master` | Expected post-creation | Conditional on control-plane connectivity architecture; control-plane ranges only |
| `l7-default` / Ingress-Gateway health-check rules | Conditional (none exist — no Ingress/Gateway) | Google health-check ranges only |
| Hierarchical firewall policies | **None configured** (verify at test time: `gcloud compute firewall-policies list`) | N/A |
| Global / regional network firewall policies | **None configured** (verify: `gcloud compute network-firewall-policies list`) | N/A |
| Implied deny ingress | Always | Applies only after confirming no other mechanism allows |

The implied-deny conclusion is therefore reached only after the Phase B
inspection confirms none of the above mechanisms permits the probe traffic —
which is why the test captures a Connectivity Test as definitive evidence
rather than reasoning from Terraform rules alone.
