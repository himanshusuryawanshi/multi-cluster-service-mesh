# service-mesh

Managed **Cloud Service Mesh** (Istio APIs, `TRAFFIC_DIRECTOR` control-plane
implementation) enabled fleet-wide through the fleet API — the architecture
Google recommends for new GKE users; managed `ISTIOD` is deprecated (ADR-0003,
verified against current docs).

## What this module creates

| Resource | Purpose |
|---|---|
| `google_gke_hub_feature` (`servicemesh`, location `global`) | Enables the mesh feature on the fleet (once) |
| `google_gke_hub_feature_membership` per cluster, `mesh.management = MANAGEMENT_AUTOMATIC` | Google provisions and manages the control plane + can manage data-plane proxy upgrades, per membership |

No `control_plane` pinning and no `fleet_default_member_config` (the latter
requires GKE Enterprise/`anthos.googleapis.com`; per-cluster config avoids it).

## Dependencies and contracts

- **Fleet**: memberships from the fleet module; every additional cluster
  enrolls automatically.
- **NEGs**: the `TRAFFIC_DIRECTOR` implementation auto-annotates Services with
  `cloud.google.com/neg` — CI/CD must treat these annotations as expected, and
  Config Sync must not strip them (ADR-0003).
- **Injection**: namespace label `istio-injection=enabled` (no revision labels
  for TD) — delivered by Config Sync, not this module.
- **mTLS / AuthorizationPolicy / routing**: Istio CRs via Config Sync (Stage 10).
- **GKE Sandbox** is incompatible with TD — not enabled on any cluster.
- **Telemetry**: cluster monitoring components already enabled (Stage 4);
  mesh metrics flow to Cloud Monitoring automatically.

### Network connectivity (what Stage 3 actually provides)

The cross-cluster network foundation is the `allow-cross-cluster-pods`
firewall rule (inspected from `modules/networking/main.tf`):

| Property | Value |
|---|---|
| Direction | INGRESS (VPC default direction for the rule) |
| Priority | 900 |
| Source | all clusters' **Pod CIDRs** (auto-derived; grows with additional clusters) |
| Target | VMs tagged `gke-nodes` |
| Protocols | **tcp, udp, icmp, esp, ah, sctp — no port restriction** |

There is also an explicit audit-subset rule (`allow-mesh`: tcp 15001, 15006,
15008, 15012, 15014, 15020, 15021, 15090 — the mesh-critical ports, kept
visible for auditing) and a Google health-checker rule. The general
pod-CIDR rule above is what actually enables mesh and application traffic;
no additional firewall rule is created by this module.

### Endpoint discovery is necessary but NOT sufficient

Fleet-based mesh enrollment enables **endpoint discovery** between clusters —
the control plane learns the remote clusters' service endpoints. That alone
does **not** guarantee successful cross-cluster application traffic. All of
the following must also hold:

1. **Network connectivity** — pod CIDRs must be routable between clusters
   (same VPC here) and the firewall must permit the traffic (the
   `allow-cross-cluster-pods` rule above; a blocked path manifests as
   cross-cluster timeouts, not discovery failures).
2. **Workload injection** — both client and server workloads must run in
   namespaces labeled `istio-injection=enabled` (sidecars `2/2 Running`);
   un-injected workloads do not participate in the mesh and cannot use
   mesh-secured cross-cluster paths.
3. **Service configuration on both sides** — cross-cluster routing routes to
   *remote endpoints of a Kubernetes Service that exists in each cluster*.
   The application's Service/Deployment must be deployed in every cluster
   that should serve traffic (replicated config), or be deliberately limited
   with `MeshConfig` clusterLocal settings.
4. **DNS** — cross-cluster service access uses fully qualified domain names
   (`<service>.<namespace>.svc.cluster.local`). GKE's cluster-local DNS does
   not resolve other clusters' services; resolution happens through the mesh
   (the proxies resolve FQDNs from the mesh registry). If DNS interception is
   not working (e.g. un-injected clients), enable Istio **DNS proxying** via
   `MeshConfig` — documented as the fix for inter-cluster resolution in the
   official multi-cluster guide.

## mesh.googleapis.com API dependency chain

Enabling `mesh.googleapis.com` (root-managed in `locals.tf.required_apis`)
transitively enables the following. **Disabling the required ones stops the
managed control plane** — Google's warning: disabling `connectgateway`,
`trafficdirector`, `networkservices`, and/or `networksecurity` breaks managed
Cloud Service Mesh.

| API | Status | Purpose | Disableable? |
|---|---|---|---|
| `container.googleapis.com` | **already enabled** (Stage 2) | GKE clusters | No |
| `gkehub.googleapis.com` | **already enabled** (Stage 2) | Fleet/memberships | No |
| `monitoring.googleapis.com` | **already enabled** (Stage 2) | Mesh telemetry | No |
| `logging.googleapis.com` / `stackdriver.googleapis.com` | logging already enabled; `stackdriver.googleapis.com` arrives transitively | Services UI / telemetry | — |
| `meshconfig.googleapis.com` | transitively (new) | Mesh configuration API; console pages; Mesh CA | No |
| `meshca.googleapis.com` | transitively (new) | Cloud Service Mesh certificate authority | No |
| `opsconfigmonitoring.googleapis.com` | transitively (new) | Services UI | — |
| `connectgateway.googleapis.com` | transitively (new) | Control-plane access to mesh workloads | **Yes\*** (breaks the mesh) |
| `trafficdirector.googleapis.com` | transitively (new) | Managed control plane (TD implementation) | **Yes\*** (breaks the mesh) |
| `networkservices.googleapis.com` | transitively (new) | Managed control plane | **Yes\*** (breaks the mesh) |
| `networksecurity.googleapis.com` | transitively (new) | Managed control plane | **Yes\*** (breaks the mesh) |

All of the above are enabled automatically as dependencies of
`mesh.googleapis.com` — no separate Terraform API resources are needed.

## Verification (after apply)

```bash
# Feature state + per-membership control plane status:
gcloud container fleet mesh describe --project cycleft-517515
# Expect per membership:
#   controlPlaneManagement: state ACTIVE, details REVISION_READY
#   implementation: TRAFFIC_DIRECTOR          <-- verify! (ISTIOD would be a red flag)
#   dataPlaneManagement: state ACTIVE

# Memberships:
gcloud container fleet memberships list --project cycleft-517515
```

Post-apply runtime checks (Stages 10/12): namespaces injected, sidecars
`2/2 Running`, cross-cluster service discovery over mTLS, mesh telemetry in
Cloud Monitoring, `istio-cni-node` DaemonSet present in `kube-system`.

## Inputs

`project_id`, `memberships` (fleet module output: `{membership_id, location}`).

## Outputs

`feature_name`, `managed_memberships` (membership, management, location).

## Tests

`terraform test` (mocked): feature identity/location, one mesh membership per
cluster, `MANAGEMENT_AUTOMATIC` on every membership, regional membership
locations.
