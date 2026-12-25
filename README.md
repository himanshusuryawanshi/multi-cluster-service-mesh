# Multi-Cluster Service Mesh Governance on GCP

Terraform-managed governance platform for services across three GKE
clusters: one Fleet, managed Cloud Service Mesh (`TRAFFIC_DIRECTOR`), Config
Sync GitOps, digest-pinned + KMS-attested images, and layered network /
identity security.

**Verified live (2026-12-23)**: a frontend client in the **staging** cluster
calls a backend that exists **only in the production cluster** — over
enforced mutual TLS, with an unauthorized service account rejected by mesh
authorization. Automated test: **9/9 assertions pass** (see
[Test evidence](#9-test-evidence)).

> **Known issue**: the **development** cluster's managed mesh control plane
> is stalled on a Google-side internal error. Staging and production are
> mesh-healthy and host the verified demo. See
> [Known Limitations](#10-known-limitations).

## 2. Architecture

```mermaid
%% Multi-Cluster Service Mesh Governance — architecture with live component status
%% Status legend: ✅ active/verified · ⏳ pending/approval-gated · ⛔ stalled (known issue)
flowchart TB
    classDef active fill:#dcfce7,stroke:#16a34a,color:#14532d
    classDef pending fill:#fef9c3,stroke:#ca8a04,color:#713f12
    classDef stalled fill:#fee2e2,stroke:#dc2626,color:#7f1d1d
    classDef neutral fill:#f1f5f9,stroke:#475569,color:#0f172a

    subgraph GH["GitHub — himanshusuryawanshi/multi-cluster-service-mesh (private)"]
        REPO["Terraform · config-sync/ · mesh-echo app"]
        CI["GitHub Actions<br/>fmt · validate · tests (PRs)<br/>apply / sign-attest: WIF-gated ⏳"]
        class CI pending
    end

    subgraph GCP["GCP project (single project, single VPC)"]
        VPC["mesh-vpc — private nodes<br/>Dataplane V2 · Cloud NAT"]
        class VPC active

        subgraph CLUSTERS["GKE Fleet — 3 memberships"]
            DEV["development<br/>us-central1-a · 1.37.3"]
            class DEV stalled
            STG["staging<br/>us-central1-b · 1.36.6"]
            class STG active
            PRD["production<br/>us-central1-c · 1.36.6"]
            class PRD active
        end

        MESH["Managed Cloud Service Mesh<br/>STG + PRD: TRAFFIC_DIRECTOR ACTIVE ✅<br/>DEV: ISTIOD FAILED_PRECONDITION ⛔"]
        class MESH active

        AR["Artifact Registry<br/>mesh-platform (immutable tags)"]
        class AR active
        BZ["Binary Authorization<br/>policy: ALWAYS_ALLOW ⏳<br/>(attestation pipeline live ✅)"]
        class BZ pending
        CS["Config Sync + RootSync<br/>reconciliation pending capacity ⏳"]
        class CS pending
        MON["Cloud Monitoring + Logging<br/>30d retention · dashboards · alerts"]
        class MON active
    end

    subgraph DEMO["mesh-demo namespace — verified application path"]
        FE["frontend (client)<br/>staging · SA frontend"]
        class FE active
        RG["rogue-client<br/>production · SA rogue-client<br/>(identity-based denial)"]
        class RG active
        BE["backend mesh-echo<br/>production ONLY · SA backend"]
        class BE active
        APOL["AuthorizationPolicy<br/>allow frontend · deny rogue ✅<br/>PeerAuthentication STRICT mTLS ✅"]
        class APOL active
        PLAIN["unmeshed plaintext<br/>rejected ✅"]
        class PLAIN active
    end

    %% Trust chain
    REPO -->|"git push"| CS
    CS -->|"RootSync reconcile<br/>(pending capacity ⏳)"| STG
    CS --> PRD
    CI -.->|"OIDC / WIF ⏳ not active"| GCP
    REPO -->|"build + sign + attest (KMS)"| AR
    AR -->|"attested digest"| BZ

    %% Fleet + mesh
    DEV & STG & PRD --> FLEET0["Fleet memberships ✅"]
    class FLEET0 active
    FLEET0 --> MESH
    MESH -.->|"control plane ⛔ stalled"| DEV

    %% Verified application path
    FE -->|"mTLS (STRICT) ✅<br/>200 cluster=production"| BE
    RG -->|"403 denied ✅"| BE
    PLAIN -.->|"rejected ✅"| BE
    APOL --- BE
```

*Source: [`docs/architecture.mmd`](docs/architecture.mmd). Legend: green =
active/verified · yellow = pending/approval-gated · red = stalled (known
issue).*

## 3. Key features

- Three private GKE clusters (Dataplane V2, Workload Identity, dedicated
  least-privilege node service accounts) in one dedicated custom VPC with
  Cloud NAT — all Terraform-managed.
- One GKE Fleet with managed **Cloud Service Mesh** (Istio APIs,
  `TRAFFIC_DIRECTOR` implementation) — fleet-based cross-cluster endpoint
  discovery, no multi-cluster gateways or remote secrets.
- **Config Sync** GitOps from this repository with per-cluster selectors.
- **Supply chain**: Artifact Registry with immutable tags, KMS asymmetric
  signing key, real attestor, sign → attest → verify pipeline, phased Binary
  Authorization.
- **Layered security**: VPC firewall containment → NetworkPolicy
  (Dataplane-V2-aware) → STRICT PeerAuthentication → service-account
  AuthorizationPolicy.
- Observability: 30-day log retention, two governance dashboards, three
  alert policies (catalogue-verified metric shapes).
- Keyless CI/CD design (GitHub OIDC → Workload Identity Federation) with
  composite-identity trust conditions; static CI fully active, cloud jobs
  approval-gated.

## 4. Working end-to-end demonstration

Deterministic by construction: the backend workload exists **only in
production**, so any successful response to the staging frontend proves
cross-cluster mesh traffic.

| Layer | Decision | Evidence |
|---|---|---|
| VPC firewall | pod-CIDR containment; external sources dropped | private nodes; no public ingress rules |
| NetworkPolicy | default-deny namespace; backend admits TCP/8080 from any VPC-reachable source (DPv2: `ipBlock` never matches pod traffic) | `mesh-demo-allow-mesh-traffic` |
| STRICT PeerAuthentication | plaintext rejected at the sidecar | probe test: no HTTP response |
| AuthorizationPolicy | `SA frontend` may GET `/hello`; rogue SA → **403** | rogue test |
| Envoy | endpoint `10.10.73.10:8080` inside the production pod CIDR; `tlsMode-istio` upstream transport + SPIFFE SAN validation | config dump + `/clusters` |

Reproduce: `./scripts/e2e-mesh-test.sh` — see
[Test evidence](#9-test-evidence).

## 5. Security model

1. **Network containment** — private nodes, Cloud NAT egress, VPC firewall
   source restriction to the three pod CIDRs.
2. **Pod network** — namespace default-deny; backend admits TCP/8080 only
   (Dataplane V2 caveat documented in `docs/networking.md`).
3. **Transport** — `PeerAuthentication` STRICT in `mesh-demo`: plaintext is
   rejected at the sidecar before any application logic.
4. **Identity** — `AuthorizationPolicy` on the backend: only
   `cluster.local/ns/mesh-demo/sa/frontend` may GET `/hello` (works
   cross-cluster — one Mesh CA trust domain); `/healthz` is open for kubelet
   probes (documented Istio pattern).
5. **Supply chain** — images pulled by immutable digest; KMS private key
   never leaves Cloud KMS; attestation verified per digest; policy
   enforcement flip pending approval (Phase 0 honest mode).
6. **CI/CD** — no long-lived keys; WIF composite-identity trust conditions
   (repository numeric ID + `workflow_ref` + event + environment) designed
   and tested via fixtures; not yet activated.

## 6. Technology stack

Terraform (`google` ~> 8.0) · GKE (Dataplane V2, Workload Identity) · GKE
Hub/Fleet · managed Cloud Service Mesh (Istio APIs) · Config Sync · Artifact
Registry · Cloud KMS + Binary Authorization · Cloud Monitoring/Logging ·
GitHub Actions + Workload Identity Federation · Python (demo app) · Bash.

## 7. Repository structure

```
terraform/            root + 7 modules: networking, gke, fleet, security,
                      service-mesh, config-management, observability
config-sync/          GitOps source of truth (per-cluster selectors)
kubernetes/apps/      mesh-echo demo app (Dockerfile + app.py)
scripts/              setup · validate · deploy · destroy · sign-attest ·
                      e2e-mesh-test · bootstrap-backend · validators
docs/                 architecture diagram, networking, troubleshooting,
                      observability runbook, ADRs, guides, evidence/
.github/workflows/    validate (PR/main) · apply (gated) · release-sign (WIF)
```

Decision records: [docs/adr/](docs/adr/) (topology, VPC, mesh
implementation, fleet, GitOps, Binary Authz bootstrap, control-plane access,
providers).

## 8. Deployment and verification instructions

```bash
scripts/setup.sh        # pre-flight (read-only)
scripts/validate.sh     # fmt + validate + tests + GitOps/WIF/YAML checks
scripts/deploy.sh       # review-gated terraform apply (interactive)
scripts/e2e-mesh-test.sh
scripts/destroy.sh      # double-confirmed teardown
```

Configuration is delivered through `config-sync/` (Config Sync); image
updates flow through `scripts/sign-attest.sh` and digest-pinned manifest
updates. Operational verification runbook:
[docs/observability.md](docs/observability.md). Full setup (GitHub, deploy
key, WIF): [docs/ci-cd-setup.md](docs/ci-cd-setup.md).

## 9. Test evidence

Sanitized transcript of a real run (executed 2026-12-23, **exit code 0**):
[docs/evidence/e2e-mesh-test-2026-12-23.txt](docs/evidence/e2e-mesh-test-2026-12-23.txt).
Reproduce: `./scripts/e2e-mesh-test.sh`.

Key observed response (staging frontend ← production backend):

```json
{"service": "mesh-echo", "cluster": "production", "version": "1.0.0", "pod": "backend-[pod]"}
```

### Measured Cloud Monitoring evidence (live, 2026-12-23, 03:30–11:40 UTC)

| Measurement | Value | Source |
|---|---|---|
| Authorized 200s, client view (frontend→backend) | **1,758 requests** | `istio.io/service/client/request_count` (canonical view) |
| Authorized 200s, server view | **1,708 requests** — does not reconcile exactly with the client view (**50-request residual gap on the 200 path**; plus 6 client-side 503s that never reached the backend; both views retained) | `istio.io/service/server/request_count` |
| Rogue denials (403) | **860 in both client and server views** (reconciles exactly) | same metrics, `response_code=403` |
| Telemetry-confirmed mTLS | server series carry `service_authentication_policy=MUTUAL_TLS` + SPIFFE principals (`…/sa/frontend` → `…/sa/backend`) | istio series labels |
| Client roundtrip (cross-cluster, mTLS) | p50 **6.24 ms** · p95 **16.8 ms** · p99 **29 ms** (max interval **1,843 ms** spike) — *summaries across 300 s aligned percentiles (89 of 98 possible intervals)*, not global request percentiles | `istio.io/service/client/roundtrip_latencies` |
| Server response (backend) | p50 **2.67 ms** · p95 **8.0 ms** · p99 **14.4 ms** (authorized 200/MUTUAL_TLS path, 86 intervals) | `istio.io/service/server/response_latencies` |
| Demo sidecar CPU | avg 2.2–2.9% / peak 2.8–5.4% of sidecar limit (per-pod) | `kubernetes.io/container/cpu/limit_utilization` |
| Node CPU (allocatable) | avg 19–22% / peak 28–35% (per node) | `kubernetes.io/node/cpu/allocatable_utilization` |
| Container restarts | **all currently running demo containers reported `restartCount=0` at collection time** (point-in-time; history not inferred) | `kubectl` pod status |

Details, method and limitations:
[docs/observability.md](docs/observability.md) ·
[docs/evidence/observability/](docs/evidence/observability/).
The frontend client loop continues to generate verifiable traffic
(`kubectl logs -l app=frontend -c mesh-echo` shows
`status=200 cluster=production` every 15 s, also visible in Cloud Logging).

## 10. Known Limitations

### Development mesh control plane
Development reports `ISTIOD` with `FAILED_PRECONDITION` (ControlPlaneRevision
stalled: "An internal error has occurred…"); staging and production run
active `TRAFFIC_DIRECTOR`. Root cause unresolved — IAM, service agents,
APIs and Fleet configuration verified correct; cluster recreation and
multiple remediation cycles did not clear it; a Google support case package
(diagnostics archive + draft) is prepared. **Not all three clusters have a
working mesh.** The demonstrated working path is staging frontend →
production backend.

### Config Sync GitOps
The private repository and read-only deploy key are configured and
`RootSync` resources exist on staging/production, but reconciliation is
**blocked by node memory headroom** (reconciler pods cannot schedule).
GitOps is **not** fully operational until `rootsync` reports successful
sync.

### Binary Authorization
A real KMS-backed attestation exists for the deployed image digest
(`sha256:e55eefd2…`, occurrence verified). The project policy remains
`ALWAYS_ALLOW` — **unsigned images are not currently blocked**. The
enforcement flip is designed (inventory + whitelist + staged rollout) and
awaits approval.

### WIF and Terraform state
Workload Identity Federation is **not enabled**; Terraform state remains
**local**. The authenticated GitHub plan/apply workflows are gated off
(`vars.WIF_PROVIDER` unset) and must stay gated until a GCS backend is
bootstrapped, state migrated, and WIF activated — an approval-gated
sequence.

### Capacity and production readiness
Clusters use cost-conscious e2-small nodes; mesh + GKE system components
consume ~99% of allocatable memory, which blocks Config Sync reconciliation
and caps demo pods to BestEffort with slimmed sidecars. This is a
demonstrated learning/portfolio environment, **not** a production
SLA-backed service. Increasing node capacity (e.g. `max_node_count` 2→3 or
e2-medium nodes) requires a separately reviewed and approved Terraform
change.

## 11. Cost considerations

Current run-rate ≈ **$245/month** (3 cluster fees − one free-tier credit,
6 e2-small nodes, 150 GiB pd-balanced, Cloud NAT, 5 mesh clients) plus
usage-based NAT processing ($0.045/GiB) and internet egress (~$0.12/GiB).
Levers: scale node pools down when idle, destroy between sessions
(`scripts/destroy.sh`, double-confirmed). Full reconciliation:
[docs/troubleshooting.md](docs/troubleshooting.md).

## 12. Cleanup and safety notes

- `scripts/destroy.sh` requires typing the project ID and `destroy` twice;
  production has deletion protection that must be explicitly disabled in a
  reviewed change first.
- The pre-existing `default` VPC is never touched by Terraform or scripts.
- No credentials, keys, kubeconfigs, raw audit logs, or diagnostic archives
  are committed (enforced via `.gitignore` + scans).
- Binary Authorization enforcement and WIF activation are deliberate,
  documented flips — never enabled implicitly.
