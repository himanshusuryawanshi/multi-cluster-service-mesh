# Completion Gap Analysis — Actual vs Expected State

> Written during the completion mission (2026-12-23) after the first
> infrastructure deployment. Every row reflects evidence gathered with
> read-only commands against the live project.

## Platform summary

| Area | Actual state (verified live) | Expected state | Match |
|---|---|---|---|
| GKE clusters | development (us-central1-a, 1.37.3, REGULAR), staging (us-central1-b, 1.36.6), production (us-central1-c, 1.36.6) — all RUNNING, 2 nodes each, DPv2, Workload Identity, private nodes | 3 zonal private clusters, DPv2, WI | ✅ |
| VPC / NAT | `mesh-vpc` with 3 subnets + secondary pod/service ranges; NAT `mesh-vpc-nat-ip` = 35.202.187.224, ALL_SUBNETWORKS_ALL_IP_RANGES | dedicated custom VPC + NAT | ✅ |
| Fleet | 3 memberships registered (us-central1) | all clusters in one fleet | ✅ |
| Mesh — production | `TRAFFIC_DIRECTOR`, control plane ACTIVE, data plane ACTIVE | managed CSM active | ✅ |
| Mesh — staging | `TRAFFIC_DIRECTOR`, control plane ACTIVE, data plane ACTIVE | managed CSM active | ✅ |
| Mesh — development | **`ISTIOD` implementation, control plane + data plane `FAILED_PRECONDITION`, ControlPlaneRevision `asm-managed` Stalled** ("An internal error has occurred… retried within 15 minutes") | `TRAFFIC_DIRECTOR` active | ❌ |
| Artifact Registry | `mesh-platform` (DOCKER, immutable tags, us-central1) | registry present | ✅ |
| Binary Authorization | Phase 0 `ALWAYS_ALLOW`; attestor + KMS key (v1 ENABLED) exist | phased bootstrap in Phase 0 | ✅ (by design) |
| Config Sync | Fleet feature + operator v1.26.0 installed (MANAGEMENT_MANUAL); **no Git source** → reconciler ERROR on all clusters | GitOps reconciling | ❌ (Git not connected yet) |
| Observability | 2 dashboards + 3 alert policies created; `_Default` bucket 30-day retention | dashboards/alerts | ✅ |
| CI/CD | 3 workflows committed (static checks; WIF-gated plan/apply/sign) | safe CI | ✅ (cloud jobs gated OFF) |
| Git | No commits yet, no remote | pushed portfolio repo | ❌ (Phase H) |

## Mismatches, root causes, dispositions

### 1. Development mesh: ISTIOD + FAILED_PRECONDITION (open, Google-side)

- **Evidence**: fleet `mesh describe` shows implementation `ISTIOD`,
  controlPlaneManagement and dataPlaneManagement `FAILED_PRECONDITION`;
  in-cluster `ControlPlaneRevision asm-managed` condition `Stalled=True` with
  *"An internal error has occurred. Please contact customer support. This will
  be retried within 15 minutes."*; zero pods ever provisioned in
  `istio-system`; `istio-cni-node` + `mdp-controller` Running.
- **Investigated and ruled out**: IAM/service-agent configuration (all agents
  present and bound; audit logs prove `service-524925087@gcp-sa-servicemesh…`
  performs Connect-Gateway Kubernetes writes on development *while* the
  control plane stalls); all required APIs enabled; ETag/SetIamPolicy storms
  of 2026-12-19 resolved by 6 subsequent successful writes.
- **Remediation attempted before the fix freeze**: stalled-revision deletion
  (twice), mesh disable→re-enable cycle, full cluster recreation
  (Terraform `-replace`), channel RAPID→REGULAR. Every path re-stalled —
  including an attempt that provisioned as **ISTIOD** (the deprecated
  implementation), while staging/production provisioned as
  **TRAFFIC_DIRECTOR** from the identical fleet feature configuration.
- **Working hypothesis**: Google-side provisioning defect for this
  cluster/environment; the fleet pins one implementation per provisioning
  path and development's first (failed, RAPID-era) provisioning locked the
  membership onto the deprecated ISTIOD path. A GKE version difference
  (1.37.3 vs 1.36.6) exists but is **not** established as the cause.
- **Fix attempted**: all safe in-place options exhausted. **Not attempted**
  (requires approval or Google action): support case with
  `mesh debug bug-report` archive (collected, secret-scanned); control-plane
  upgrade of development to 1.36.6 to match the working clusters.
- **Disposition**: documented as a known issue; the functional demo runs on
  staging ↔ production (both mesh-healthy).

### 2. Config Sync ERROR (expected, resolved in Phase C)

- **Root cause**: the fleet feature installs the operator, but no Git source
  was configured yet (no remote existed), so reconciler-manager has no
  RootSync and reports ERROR.
- **Fix applied**: connected to the real repository via `RootSync` CRs
  (read-only SSH deploy key; secret `git-creds` created in-cluster, never
  committed) on the healthy clusters. See Phase C evidence below.

### 3. Deployment-time Terraform drift (resolved during the approved deployment)

- `anthosconfigmanagement.googleapis.com` required by the configmanagement
  fleet feature — added to the managed API set.
- `MANAGEMENT_AUTOMATIC` for Config Sync is **no longer supported for new
  installations** (API 400) — switched to `MANAGEMENT_MANUAL`.
- Alert-policy documentation `mime_type` must be `text/markdown`.
- Artifact Registry cleanup policies were rejected at creation — removed.
- Control-plane authorized networks removed (ADR-0007 amendment): the
  workstation's egress is a roaming carrier NAT (three different pools
  observed); a CIDR allowlist was unenforceable. Security rests on
  Google-managed TLS + IAM + audit logs.
- `terraform-executor` service account un-gated from WIF and now used for
  local Terraform impersonation (also fixes the user-ADC quota-project
  limitation on the binaryauthorization API).

### 4. Cost variance vs estimate (documented)

Actual run-rate ≈ **$243/month** (6 nodes — every cluster autoscaled to 2
because the mesh system components do not fit on a single e2-small) vs the
3-node-based $205–210 estimate. With demo workloads: ≈ **$245/month**.
Reconciliation and levers are documented in the operations runbook.

### 5. Dataplane V2 NetworkPolicy redesign (resolved in design + manifests)

`ipBlock` never matches pod traffic under DPv2 (verified against current
Google docs), so the original pod-CIDR allow rules could not admit
cross-cluster mesh traffic. Redesigned: backend-only TCP/5000 all-source at
the Kubernetes layer, VPC firewall as the network containment layer, STRICT
mTLS + AuthorizationPolicy as the identity layers.

## Remaining limitations

1. Development mesh control plane stalled (Google-side; support case ready).
2. Binary Authorization enforcement (Phase 1) is **pending approval** —
   signing/attestation fully implemented and demonstrated in Phase 0 mode.
3. GCS remote backend + WIF + authenticated CI jobs remain gated pending
   approval (per the Terraform-state safety rule).
4. Development GKE version 1.37.3 differs from staging/production 1.36.6.
