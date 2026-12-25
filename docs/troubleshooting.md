# Troubleshooting & Known Issues

Operational troubleshooting for the platform. Known-limitation status is also
summarized in the [README](../README.md#10-known-limitations); this page holds
the diagnostic detail.

## 1. Development cluster — managed mesh control plane stalled (open)

**Status**: `ControlPlaneRevision asm-managed` reports
`Stalled=True` — *"An internal error has occurred. Please contact customer
support. This will be retried within 15 minutes."* — with implementation
`ISTIOD` and `FAILED_PRECONDITION` on control plane and data plane. No pods
have ever been provisioned in `istio-system`.

**Verified NOT the cause** (2026-12-23 investigation):
- IAM/service agents — all present and bound
  (`anthosservicemesh`, `meshcontrolplane`, `meshdataplane`, `gkehub`,
  `anthosconfigmanagement` service agents); audit logs show the
  servicemesh agent actively performing Kubernetes writes on development.
- Required APIs — all enabled.
- The 2026-12-19 SetIamPolicy ETag storms — resolved by 6 subsequent
  successful writes (44 errors were Google `service-agent-manager`
  self-collisions).

**Remediation attempted** (all failed with the same Google-side internal
error): stalled-revision deletion ×2; mesh disable → re-enable; full cluster
recreation (Terraform `-replace`); release channel RAPID → REGULAR. An
intermediate attempt provisioned the deprecated `ISTIOD` implementation while
staging/production provisioned `TRAFFIC_DIRECTOR` from identical Fleet
configuration.

**Only cluster-level difference**: development runs GKE 1.37.3-gke.1094000
(created on the RAPID channel; the channel switch did not downgrade an
existing control plane) versus 1.36.6-gke.1146000 on the working clusters.
Unconfirmed as root cause.

**Support case**: prepared — project, cluster, membership, exact errors and
timestamps, remediation history, staging/production comparison. Diagnostic
archive collected with
`gcloud beta container fleet mesh debug bug-report --membership=development
--location=us-central1` (requires `istioctl` on PATH; secret-scan the
archive's `cluster/secrets/` directory before attaching). A telemetry
inconsistency in the `k8s_pod`/`k8s_container` mesh metric views
(cumulative values, implausibly large counts — see
[evidence/observability/istio-request-counts.csv](evidence/observability/istio-request-counts.csv))
is included in the case.

**Impact**: development cannot join the mesh; the verified demo path is
staging frontend → production backend.

## 2. Config Sync reconciler pods Pending (open)

The Config Sync operator is installed (fleet feature, `MANAGEMENT_MANUAL`),
`RootSync` resources exist, and the deploy key is configured — but the
reconciler deployments cannot schedule: the e2-small nodes are at ~99%
memory allocation (mesh + GKE system components). `fleet
config-management status` therefore reports ERROR per cluster.

**Unblock (approval-gated Terraform change)**: raise node-pool
`max_node_count` 2 → 3 on staging/production (≈ +$24/month for two nodes),
or migrate to e2-medium nodes. Not applied — cluster resizing requires
separate approval.

## 3. Workstation egress NAT rotation (resolved by ADR-0007 amendment)

The operator workstation's egress IP is a roaming carrier NAT — three
different pools observed within days (152.58.x, 157.49.x, 106.77.x). A `/32`
control-plane allowlist broke on every rotation, and even the carrier's
/16 was escaped.

**Resolution**: control-plane authorized networks were removed
(ADR-0007 amendment) — the API server remains protected by Google-managed
TLS, IAM, and audit logging (the standard public-endpoint model). Hardening
path if needed: IAP-based access or a stable egress point.

## 4. Dataplane V2: `ipBlock` never matches Pod traffic

With Dataplane V2, NetworkPolicy `ipBlock` rules never select Pod traffic
(Google documentation; verified). The original pod-CIDR-based cross-cluster
allow rules were therefore ineffective and the namespace default-deny would
have blocked all cross-cluster mesh traffic.

**Resolution**: the backend NetworkPolicy admits TCP/8080 from all sources;
network containment is enforced by the VPC firewall (pod-CIDR sources only),
identity by STRICT mTLS + AuthorizationPolicy. See the
`mesh-demo-allow-mesh-traffic` manifest comments and
[networking.md](networking.md).

## 5. Monitoring dashboard etag drift (benign)

`terraform plan` shows two `google_monitoring_dashboard` resources with an
etag-only `dashboard_json` diff (the Monitoring API re-tags on access). The
widget content is identical. Applying is a harmless rewrite; no action
required.

## 6. Related operational notes

- Alert policies are enabled but **no firing has been exercised live**.
- Demo containers run BestEffort (no requests/limits) — see the manifest
  comments in `config-sync/namespaces/` for the e2-small memory constraint
  rationale.
- `kubernetes.io/container/restart_count` series may be absent with zero
  restarts — verify via `kubectl get pods -n mesh-demo -o
  custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[*].restartCount`.
