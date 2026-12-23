# Multi-Cluster Service Mesh Governance on GCP

A working, tested governance platform for running services across multiple
GKE clusters: one Fleet, one managed Cloud Service Mesh (`TRAFFIC_DIRECTOR`
implementation), GitOps delivery, digest-pinned + attested images, and
layered network/identity security — deployed and verified live on GCP
project `cycleft-517515`.

**Live, verified demo (2026-12-23)**: a frontend client in the **staging**
cluster calls a backend that exists **only in the production cluster** — over
enforced mutual TLS, with an unauthorized service account rejected by mesh
authorization. Reproduce with `scripts/e2e-mesh-test.sh` (9 assertions, exit
non-zero on any failure). Evidence: `docs/COMPLETION_GAP_ANALYSIS.md`.

> **Known issue (truthful status)**: the **development** cluster's managed
> mesh control plane is stalled on a Google-side internal error (`ISTIOD`,
> FAILED_PRECONDITION) after 4 remediation cycles. Staging and production are
> mesh-healthy and host the verified demo. See
> [docs/COMPLETION_GAP_ANALYSIS.md](docs/COMPLETION_GAP_ANALYSIS.md).

## Architecture

```mermaid
flowchart TB
    subgraph GH["GitHub (private): himanshusuryawanshi/multi-cluster-service-mesh"]
        REPO["Terraform + config-sync/ + apps"]
        CI["GitHub Actions: fmt/validate/tests (PRs)<br/>apply + sign-attest: WIF-gated"]
    end

    subgraph GCP["GCP project cycleft-517515"]
        subgraph VPC["VPC mesh-vpc (private nodes, Cloud NAT)"]
            DEV["GKE development<br/>us-central1-a · 1.37.3"]
            STG["GKE staging<br/>us-central1-b · 1.36.6"]
            PRD["GKE production<br/>us-central1-c · 1.36.6"]
        end
        FLEET["GKE Fleet (3 memberships)"]
        MESH["Managed Cloud Service Mesh<br/>TRAFFIC_DIRECTOR"]
        AR["Artifact Registry mesh-platform<br/>(immutable tags)"]
        BZ["Binary Authorization<br/>Phase 0 ALWAYS_ALLOW"]
        CS["Config Sync (RootSync)"]
        MON["Monitoring + Logging<br/>(30d retention, dashboards, alerts)"]
    end

    REPO -->|"git push"| CS
    CS -->|"reconcile"| STG & PRD
    CI -->|"OIDC -> WIF (gated)"| GCP
    REPO -->|"build + sign + attest"| AR
    AR --> BZ --> PRD
    STG & PRD --> FLEET --> MESH
    STG -- "mTLS 403 for rogue SA" --> PRD
    DEV -. "mesh control plane stalled (known issue)" .- FLEET
    MESH --> MON
```

## Components

| Layer | Technology | Where |
|---|---|---|
| Infrastructure as Code | Terraform (`google` ~> 8.0, no beta), local state (GCS backend bootstrap documented) | `terraform/` |
| Clusters | 3 zonal GKE clusters, private nodes, Dataplane V2, Workload Identity, least-privilege node SAs | `terraform/modules/gke` |
| Network | Custom VPC `mesh-vpc` (10.10.0.0/16), per-cluster pod/service ranges, Cloud NAT, default-deny + pod-CIDR firewall (Dataplane V2-aware) | `terraform/modules/networking`, [docs/networking.md](docs/networking.md) |
| Fleet | GKE Hub memberships; one fleet hosts all clusters (new clusters join automatically) | `terraform/modules/fleet` |
| Service mesh | Managed Cloud Service Mesh, Istio APIs, `TRAFFIC_DIRECTOR` implementation, `MANAGEMENT_AUTOMATIC` | `terraform/modules/service-mesh`, [ADR-0003](docs/adr/ADR-0003-managed-csm-traffic-director.md) |
| Config management | Config Sync (fleet feature) + `RootSync`, unstructured Git source from `config-sync/` with per-cluster selectors | `terraform/modules/config-management`, [config-sync/README.md](config-sync/README.md) |
| Supply chain | Artifact Registry (immutable tags), KMS asymmetric key, real attestor, sign→attest→verify pipeline, phased Binary Authorization | `terraform/modules/security`, [scripts/sign-attest.sh](scripts/sign-attest.sh) |
| Observability | Cloud Monitoring dashboards + alerts, 30-day log retention | `terraform/modules/observability`, [docs/observability.md](docs/observability.md) |
| CI/CD | GitHub Actions with Workload Identity Federation (keyless, composite-identity trust), PR-gated | `.github/workflows/`, [docs/ci-cd-setup.md](docs/ci-cd-setup.md) |

## Cross-cluster application flow (verified)

```
frontend (staging, SA frontend)                backend (production ONLY, SA backend)
  mesh-echo --client                              mesh-echo server :8080
        │                                              ▲
        │  1. DNS: backend.mesh-demo.svc.cluster.local │
        │     (kube-dns resolves local ClusterIP)      │
        │  2. sidecar intercepts -> Envoy              │
        │  3. Envoy routes via fleet-based TD          │
        │     endpoint discovery                       │
        └── mTLS (ISTIO_MUTUAL, SPIFFE SANs) ──────────┘
             AuthorizationPolicy: SA frontend may GET /hello
             rogue SA (rogue-client) -> 403
```

Backend responses identify the serving cluster: `{"cluster": "production",
"version": "1.0.0", "pod": "backend-…"}` — a response from staging's frontend
proves cross-cluster traffic (no backend exists in staging).

## Security layers

1. **VPC firewall** — network containment (private nodes; pod-CIDR ingress only).
2. **Kubernetes NetworkPolicy** — default-deny namespace; backend admits TCP/8080
   only (Dataplane V2-aware: `ipBlock` never matches pod traffic, so identity is
   delegated downward).
3. **STRICT PeerAuthentication** — plaintext rejected at the sidecar.
4. **AuthorizationPolicy** — service-account-based least privilege (frontend only).
5. **Binary Authorization** — KMS-signed attestations per digest (Phase 0
   allows all; enforcement flip is a documented, approval-gated change).

## Deployment & verification

```bash
scripts/setup.sh                  # pre-flight (read-only)
scripts/validate.sh               # fmt + validate + tests + config-sync + WIF fixtures + YAML
scripts/deploy.sh                 # review-gated terraform apply (interactive)
scripts/e2e-mesh-test.sh          # 9-assertion live demo test (exit non-zero on failure)
scripts/sign-attest.sh            # build-sign-attest-verify for a digest
scripts/destroy.sh                # double-confirmed teardown
```

The live deployment was executed with the reviewed plan and verified;
`docs/COMPLETION_GAP_ANALYSIS.md` records deployment-time discoveries
(missing API, Config Sync management mode, alert mime-type, Artifact Registry
cleanup-policy rejection) and their fixes.

## Cost

≈ **$245/month** at the current shape (3 cluster fees − one free-tier credit,
6 e2-small nodes — mesh system components require 2 nodes/cluster — 150 GiB
pd-balanced, Cloud NAT, 5 mesh clients). Variable: NAT processing
($0.045/GiB) and internet egress (~$0.12/GiB). Cleanup:
`scripts/destroy.sh` (double-confirmed; production has deletion protection).

## Known limitations

1. **Development mesh control plane stalled** (Google-side internal error;
   staging/production verified healthy). Support-case draft in
   [docs/COMPLETION_GAP_ANALYSIS.md](docs/COMPLETION_GAP_ANALYSIS.md).
2. **Binary Authorization enforcement pending approval** — signing,
   attestation and verification are implemented and demonstrated; the
   project-wide policy flip is a documented change requiring workload
   inventory.
3. **GCS remote backend + WIF + authenticated CI jobs gated** pending
   approval; static CI is fully active.
4. Config Sync reconciler pods are memory-blocked on the e2-small nodes
   (~99% allocated by mesh/GKE system components) — raising node-pool
   maxima is an approval-gated change (+$24/mo).
5. Demo workloads run BestEffort (no requests/limits) for the same memory
   reason; the backend image is amd64.

## Repository layout

```
terraform/            # root + 7 modules (networking, gke, fleet, security,
                      #  service-mesh, config-management, observability)
config-sync/          # GitOps source of truth (per-cluster selectors)
kubernetes/apps/      # mesh-echo demo app (Dockerfile + app.py)
scripts/              # setup / validate / deploy / destroy / sign-attest /
                      #  e2e-mesh-test / bootstrap-backend / validators
docs/                 # architecture, networking, gap analysis, ADRs, guides
.github/workflows/    # validate (PR/main), apply (gated), release-sign (WIF)
```
