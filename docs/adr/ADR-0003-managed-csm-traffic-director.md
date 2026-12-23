# ADR-0003: Managed Cloud Service Mesh with the TRAFFIC_DIRECTOR Implementation

- Status: Accepted (2026-12-15)
- Verified against: cloud.google.com/service-mesh/docs/overview and
  /service-mesh/docs/onboarding/provision-control-plane (fetched 2026-12-15)

## Context

The brief requires a *currently supported* managed Cloud Service Mesh and
explicitly flags that the managed `ISTIOD` control plane is deprecated for GKE
on Google Cloud. Official docs (verified in Stage 0/1) state:

- For **new users on GKE (Google Cloud)**, the recommended deployment is
  managed Cloud Service Mesh using **Istio APIs** with the
  **`TRAFFIC_DIRECTOR` control-plane implementation**.
- Managed `ISTIOD` is **deprecated**; Google instructs modernization of any
  `ISTIOD` fleets.
- The in-cluster (unmanaged) control plane is not recommended for new GKE
  users.

## Decision

Provision managed Cloud Service Mesh via the **fleet API**:

1. Enable `mesh.googleapis.com` (transitively enables `meshconfig`,
   `meshca`, `trafficdirector`, `networkservices`, `networksecurity`,
   `connectgateway`, …).
2. Enable the `servicemesh` fleet feature (once, fleet-level).
3. Register clusters to the fleet (ADR-0004).
4. Set per-membership `management: MANAGEMENT_AUTOMATIC` — Google provisions
   and continuously manages the control plane and can manage the data plane
   (proxy) upgrades.

Terraform resources: `google_gke_hub_feature` (feature `servicemesh`) +
`google_gke_hub_feature_membership` (mesh block). Exact provider schema is
verified at Stage 7 before implementation; if a schema gap exists (e.g. for a
specific setting), the officially supported `gcloud container fleet mesh`
commands are used and documented, never hand-rolled API calls.

## Requirements we accept (from official docs)

- All mesh clusters in one fleet (ADR-0004) and on one network (ADR-0002).
- The `TRAFFIC_DIRECTOR` implementation **requires NEGs**: the mesh
  auto-annotates Services with `cloud.google.com/neg`; CI/CD must treat those
  annotations as expected drift, not errors.
- Namespace injection via `istio-injection=enabled` label (default injection;
  no revision labels for TD).
- **GKE Sandbox is incompatible** with the TD implementation → not enabled.
- `IstioOperator` API not supported; optional features configured via
  documented alternatives.
- `hostNetwork: true` pods unsupported in the mesh.
- Enough node capacity for `mdp-controller` (50m/128Mi) and
  `istio-cni-node` (100m/100Mi per node) — accounted for in ADR-0001 sizing.
- Config validation is two-tier (synchronous webhook + asynchronous semantic
  check that *silently drops* invalid CRs) → our testing guide includes
  explicit post-apply verification of mesh resource status, not just
  `kubectl apply` success.

## Consequences

- No control plane to run or upgrade ourselves; mesh component updates track
  GKE release channels (hence dev on RAPID, ADR-0001).
- mTLS, AuthorizationPolicy, VirtualService/DestinationRule (Istio APIs) work
  fleet-wide; cross-cluster endpoint discovery is enabled by the fleet API,
  provided the documented firewall ports are open (Stage 3).
- Escape hatch documented: if ever needed, `gcloud container fleet mesh
  describe` shows `implementation: TRAFFIC_DIRECTOR` for verification.
