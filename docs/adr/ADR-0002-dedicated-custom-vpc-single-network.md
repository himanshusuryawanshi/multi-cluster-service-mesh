# ADR-0002: Dedicated Custom VPC, Single Network

- Status: Accepted (2026-12-15)
- Relates to: docs/networking.md

## Context

Cloud Service Mesh multi-cluster requires all member clusters to run on the
**same VPC network** (single-project: fleet project = cluster project = network
project is fine). The GCP project also contains an existing `default` auto-mode
VPC that must not be touched.

## Options

1. **One dedicated custom VPC for all clusters (chosen)** — satisfies the mesh
   same-network requirement directly; clean CIDR plan; no peering complexity.
2. Separate VPC per cluster + VPC peering — peering adds operational cost and
   transitive-routing limitations (peered networks are not transitively
   connected; adding a 4th cluster requires N−1 new peerings), and is more
   expensive to reason about.
3. Shared VPC with host/service projects — designed for multi-project
   isolation; adds a host-project dependency and IAM complexity irrelevant for
   a single-project learning platform.

## Decision

Create `mesh-vpc` (custom subnet mode) as designed in
[networking.md](../networking.md). All permanent and additional clusters attach
to it with per-cluster primary + secondary ranges from the documented
allocation plan. Never modify or delete the existing `default` network.

## Consequences

- Cross-cluster pod-to-pod connectivity is native (same VPC) and governed by
  firewall rules + mesh policies.
- Adding a cluster = adding ranges from the reserved pool; no network surgery.
- Blast radius: a mistake in VPC firewall rules affects all clusters —
  mitigated by Terraform review gates, explicit rule descriptions, and
  plan-before-apply workflow.
- The VPC is intentionally *not* peered to anything; the CIDR plan therefore
  never has to be renegotiated.
