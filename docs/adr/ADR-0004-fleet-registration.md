# ADR-0004: Fleet Registration via Terraform

- Status: Accepted (2026-12-15)

## Context

All clusters must be members of one GKE Fleet (the mesh requires it, and fleet
membership is the substrate for Config Sync and mesh feature management). The
fleet host project is the same single project.

## Options

1. **Terraform `google_gke_hub_membership` per cluster (chosen)** —
   infrastructure-as-code parity: memberships are versioned, reviewable, and
   destroyed together with clusters. New clusters from the same `for_each`
   collection register automatically.
2. `gcloud container clusters update --fleet-project` (registration at
   create-time) — simple, but invisible to Terraform state; drift between
   "what Terraform knows" and "what the fleet holds"; doesn't survive
   cluster recreation without manual re-run.
3. Terraform GKE Hub module (registry module) — extra abstraction for a thin
   resource; rejected in favor of direct resources to keep the code
   educational and transparent.

## Decision

- Fleet host = `cycleft-517515` (the single project). No separate host project.
- Each cluster (permanent and additional) gets a `google_gke_hub_membership`
  resource created from the same merged cluster map the GKE module consumes —
  guaranteeing cluster and membership names/locations always match.
- Fleet-level features (`servicemesh`, `configmanagement`) are enabled once in
  the fleet module (feature resources), with per-membership settings managed by
  the service-mesh and config-management stages respectively.

## Consequences

- Membership lifecycle is atomic with cluster lifecycle (destroy removes
  memberships too).
- Any cluster added to the merged map joins the fleet automatically.
- Membership names use the cluster names (`development`, `staging`,
  `production`, …) for consistent identification across fleet, mesh, and
  Monitoring.
- Requires `gkehub.googleapis.com` (already enabled, audited in Stage 0).
