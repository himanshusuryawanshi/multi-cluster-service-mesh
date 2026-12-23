# Config Sync repository (GitOps source of truth)

This directory is the **root of truth** for in-cluster configuration. Every
cluster syncs `config-sync/` from `main` (Config Sync, unstructured format,
ADR-0005). Changes here propagate automatically; manual drift on synced
objects is the thing `prevent_drift` (currently off) would revert/block.

## Layout

```
config-sync/
├── README.md                          # this file
└── namespaces/
    ├── mesh-baseline/                 # applied to ALL clusters (NO selector)
    │   └── namespace-mesh-demo.yaml   # mesh-demo namespace, sidecar injection on
    ├── env-development/               # selects development
    │   └── example-dev-config.yaml
    ├── env-nonprod/                   # selects development AND staging (comma-separated)
    │   └── example-nonprod-config.yaml
    ├── env-staging/                   # selects staging
    │   └── example-staging-config.yaml
    └── env-production/                # selects production
        └── example-production-config.yaml
```

## How configuration propagates

```
git commit + push (main)
        │
        ▼
Config Sync reconciler in EACH cluster polls the repo (default interval)
        │
        ▼
per-cluster reconciler applies every object in policy_dir (config-sync/)
   ├── objects WITHOUT a selector -> applied on ALL enrolled clusters
   └── objects annotated
         configsync.gke.io/cluster-name-selector: <name>[,<name>...]
       -> applied ONLY on the named cluster(s) (comma-separated for several)
        │
        ▼
status: kubectl get rootsync -n config-management-system
fleet view: gcloud container fleet config-management status
```

- **Cluster names = Fleet membership names** in this platform:
  `development`, `staging`, `production` (plus any additional clusters by
  name). Selectors must use exactly those names.
- **Common config** (namespaces, mesh baseline) lives in `mesh-baseline/` and
  must never carry a selector.
- **Environment config** MUST carry
  `configsync.gke.io/cluster-name-selector` (this is the user-facing
  annotation for unstructured repos; the internal
  `configmanagement.gke.io/cluster-name` is NOT the selector). No
  ClusterSelector CRDs are used — name-based selectors are sufficient.
- Validate locally before pushing: `python3 scripts/validate-config-sync.py`.
  (`nomos vet --source-format=unstructured` is the authoritative validator
  when the nomos CLI is installed; it is not on this machine.)
- Adding a cluster: nothing to change here for common config; add a new
  `env-<name>/` directory (or extend a selector) for its specifics.
- **Drift semantics** (see modules/config-management/README.md for full
  detail): `prevent_drift = false` disables only the admission webhook;
  declared fields still self-heal; it does not arbitrate controller fights.
- **`cloud.google.com/neg` ownership contract**: GKE's NEG controller owns
  these annotations — leave them undeclared in Git (or declare values that
  agree with the GKE controller config); Stage 12 verifies Config Sync and
  GKE do not fight over Service annotations.

## What lives here vs Terraform

| Layer | Owner | Examples |
|---|---|---|
| Infrastructure | Terraform (`terraform/`) | clusters, VPC, fleet, mesh feature, IAM |
| In-cluster config | **this directory** | namespaces, labels, RBAC, quotas, NetworkPolicies, Istio CRs, demo workloads |

## Demo application (Stage 10)

| Object | Where | Purpose |
|---|---|---|
| `mesh-demo` namespace | all clusters | `istio-injection=enabled` (mesh-baseline) |
| Service `backend` | all clusters | identical Service so the mesh aggregates endpoints |
| Deployment `backend-v1` | development | helloworld v1 (digest-pinned) |
| Deployment `backend-v2` | staging + production | helloworld v2 (same digest both clusters) |
| Deployment `frontend` (curl client, SA `frontend`) | development | the caller in the walkthrough |
| Deployment `rogue-client` (SA `rogue-client`) | development | negative test fixture for authorization |
| `PeerAuthentication` STRICT | all clusters | mTLS mandatory in mesh-demo |
| `AuthorizationPolicy` backend-allow-frontend | all clusters | only SA `frontend` may GET /hello |
| NetworkPolicies (default-deny + backend-only TCP/5000 all-source) | all clusters | L3/L4 defense in depth — Dataplane V2-aware (no ipBlock; see policy comments) |

### DNS and endpoint-discovery behavior (what to expect)

- **Namespace sameness**: the `backend` Service exists with the same
  name/namespace/port in ALL three clusters. `kube-dns` therefore resolves
  `backend.mesh-demo.svc.cluster.local` to the **local** ClusterIP everywhere.
- The injected sidecar intercepts traffic to that ClusterIP and routes it via
  the mesh registry, where fleet-based `TRAFFIC_DIRECTOR` endpoint discovery
  aggregates backend endpoints from **all** clusters — so kube-dns answering
  locally does NOT restrict traffic to local pods.
- **No DNS proxy is required for this design**: DNS proxying is only needed
  when a client calls a Service that does not exist in its own cluster (the
  official multi-cluster guide's caveat). Same-Service-everywhere is
  sufficient. (DNS proxy via `MeshConfig` remains a documented option if
  cross-cluster-only services are ever introduced — design approval required;
  no MCS, no remote secrets.)
- Envoy load-balances across the aggregated endpoints; responses are NOT
  required to follow any particular v1/v2 distribution — a single v2 response
  to the development frontend proves remote endpoint access.

### Walkthrough (after apply + Config Sync) — Phase B acceptance tests

```bash
# 0. Prereqs: cluster credentials + istioctl (for endpoint inspection)
for C in development staging production; do
  gcloud container clusters get-credentials $C --region us-central1   # or --zone per cluster
done
gcloud components install istioctl   # or the release tarball

# 1. All clusters healthy & synced
gcloud container fleet config-management status
gcloud container fleet mesh describe   # implementation: TRAFFIC_DIRECTOR, ACTIVE

# 2. Frontend pod (development)
FP=$(kubectl get pod -n mesh-demo -l app=frontend -o jsonpath='{.items[0].metadata.name}')

# 3. Cross-cluster service-to-service over mTLS: repeated calls.
#    v1 answers locally (development); ANY 'version: v2' response can only
#    come from staging/production -> cross-cluster communication proven.
#    (No particular v1/v2 distribution is required.)
for i in $(seq 1 10); do
  kubectl exec -n mesh-demo "$FP" -c curl -- \
    curl -s backend.mesh-demo.svc.cluster.local:5000/hello
done

# 4. Endpoint verification via istioctl: the frontend sidecar must list
#    backend endpoints in ALL THREE pod CIDRs:
#      development 10.10.8.0/21, staging 10.10.40.0/21, production 10.10.72.0/21
istioctl proxy-config endpoints "$FP" -n mesh-demo | grep backend.mesh-demo
# expect: at least one endpoint in each of the three CIDR ranges above

# 5. Authorization enforcement (same cluster): rogue client DENIED (403)
RP=$(kubectl get pod -n mesh-demo -l app=rogue-client -o jsonpath='{.items[0].metadata.name}')
kubectl exec -n mesh-demo "$RP" -c curl -- \
  curl -s -o /dev/null -w '%{http_code}\n' backend.mesh-demo.svc.cluster.local:5000/hello
# expect: 403  (mesh AuthorizationPolicy; NetworkPolicy admits at L3)

# 6. Unmeshed plaintext REJECTED by STRICT mTLS (not 403 — TLS handshake fails)
kubectl run plaintext-probe -n default --image=curlimages/curl --restart=Never -- sleep 60
kubectl wait --for=condition=Ready pod/plaintext-probe -n default --timeout=90s
BP=$(kubectl get pod -n mesh-demo -l app=backend -o jsonpath='{.items[0].status.podIP}')
kubectl exec plaintext-probe -n default -- \
  curl -s -o /dev/null -w '%{http_code}\n' --max-time 5 "$BP:5000/hello"
kubectl delete pod plaintext-probe -n default
# expect: 000/connection reset (TLS handshake rejected), NOT 200 and NOT 403

# 7. Unrelated-namespace pod on :5000 — admitted at L3 by design, DENIED at
#    the mesh layer (403): the enforcement layer is AuthorizationPolicy.
kubectl run ns-probe -n default --image=curlimages/curl --restart=Never -- sleep 60
kubectl wait --for=condition=Ready pod/ns-probe -n default --timeout=90s
kubectl exec ns-probe -n default -- \
  curl -s -o /dev/null -w '%{http_code}\n' --max-time 5 "$BP:5000/hello"
kubectl delete pod ns-probe -n default
# expect: 403  (injected? if un-injected it is rejected by mTLS instead —
# see test 6; to hit Layer 4 specifically, create this probe in mesh-demo
# under a different ServiceAccount)

# 8. VPC firewall out-of-range source — CORRECTED TEST (GKE auto-rules!):
#    GKE auto-creates gke-<cluster>-<hash>-vms rules allowing each cluster's
#    OWN subnet primary range to reach its node/pod targets. A probe VM in
#    the TARGET cluster's subnet would therefore be admitted — so the source
#    VM is placed in a DIFFERENT cluster's subnet:
#      source: STAGING subnet primary range  10.10.32.0/22
#              (outside all three Pod CIDRs AND outside the Development
#               primary subnet 10.10.0.0/22)
#      destination: DEVELOPMENT backend Pod IP, TCP 5000
BP_IP=$(kubectl --context gke_cycleft-517515_us-central1-a_development \
  get pod -n mesh-demo -l app=backend -o jsonpath='{.items[0].status.podIP}')
gcloud compute instances create fw-probe \
  --project cycleft-517515 --zone us-central1-b \
  --network mesh-vpc --subnet staging-subnet \
  --no-address --machine-type e2-micro \
  --tags ssh-via-iap --image-family debian-12 --image-project debian-cloud
gcloud compute instances add-access-config fw-probe --zone us-central1-b 2>/dev/null || true
gcloud compute ssh fw-probe --zone us-central1-b --tunnel-through-iap -- \
  curl -s -o /dev/null -w '%{http_code}\n' --max-time 5 "$BP_IP:5000/hello"
# expect: timeout (000) — VPC implied deny, NOT a 403 and NOT a TLS error
#   (firewall denial happens before any pod/mesh layer is reached)

# 8a. Evidence: inspect EVERY effective ingress mechanism and show none
#     matches source 10.10.32.0/22 -> development node/pod. This must account
#     for MORE than ordinary VPC firewall rules:
gcloud compute firewall-rules list --filter='network=mesh-vpc AND direction=INGRESS' \
  --format='table(name, sourceRanges.list(), targetTags.list(), allowed[].map().firewall_rule().list())'
gcloud compute firewall-policies list                    # hierarchical policies (expect none)
gcloud compute network-firewall-policies list            # global/regional policies (expect none)

# GKE-generated rules expected after creation (hashes assigned at creation;
# none are OBSERVED until the clusters exist — verify against this listing):
#   gke-development-<hash>-vms : allows the DEVELOPMENT subnet primary range
#                                (10.10.0.0/22) to development node/pod
#                                targets. The probe VM (staging subnet
#                                10.10.32.0/22) does not match the source.
#   gke-staging-<hash>-vms     : sources the STAGING subnet (10.10.32.0/22)
#                                but TARGETS staging node tags only — the
#                                destination pod is on a gke-development-
#                                tagged node, so this rule does not apply.
#   gke-development-<hash>-all : source = DEVELOPMENT Pod CIDR 10.10.8.0/21,
#                                target = development node tag. The staging
#                                probe VM source (10.10.32.0/22) is not in
#                                10.10.8.0/21 -> does not match.
#   gke-staging-<hash>-all     : source = STAGING Pod CIDR 10.10.40.0/21,
#                                target = staging node tag. The probe source
#                                is OUTSIDE the Staging Pod CIDR, and the
#                                destination is a DEVELOPMENT node -> no
#                                match.
#   gke-production-<hash>-all  : source = PRODUCTION Pod CIDR 10.10.72.0/21,
#                                target = production node tag. Neither the
#                                source nor the destination matches.
#   gke-<c>-<hash>-inkubelet / -exkubelet :
#                                kubelet health/read-only port TCP 10255
#                                (internal/external variants) — port 5000 is
#                                outside their scope.
#   gke-<c>-<hash>-master      : CONDITIONAL on the control-plane connectivity
#                                architecture; control-plane ranges only.
#   l7-default (and any Ingress/Gateway health-check rules) : CONDITIONAL —
#                                this architecture has neither.
# Terraform-managed: allow-cross-cluster-pods / allow-mesh (source = Pod CIDRs
# only), allow-health-checks (Google ranges), allow-iap-ssh (port 22).
# => NO applicable allow rule or policy matches 10.10.32.0/22 ->
#    development:5000. The implied-deny conclusion is reached only AFTER this
#    inspection confirms no other mechanism permits the traffic.
# Terraform-managed: allow-cross-cluster-pods / allow-mesh (source = Pod CIDRs
# only), allow-health-checks (Google ranges), allow-iap-ssh (port 22).
# => NO applicable allow rule or policy matches 10.10.32.0/22 ->
#    development:5000. The implied-deny conclusion is reached only AFTER this
#    inspection confirms no other mechanism permits the traffic.

# 8b. Definitive evidence — Connectivity Test (no persistent resources).
#     PREFERRED: the GKE Pod destination option (supported in gcloud 567.0.0);
#     fallback: destination IP address. Run BOTH if the pod URI form fails.
gcloud network-management connectivity-tests create fw-deny-evidence \
  --project cycleft-517515 \
  --source-instance=projects/cycleft-517515/zones/us-central1-b/instances/fw-probe \
  --destination-gke-pod="projects/cycleft-517515/zones/us-central1-a/clusters/development/namespaces/mesh-demo/pods/$BACKEND_POD_NAME" \
  --destination-port=5000 --protocol=TCP
# fallback / cross-check:
gcloud network-management connectivity-tests create fw-deny-evidence-ip \
  --project cycleft-517515 \
  --source-instance=projects/cycleft-517515/zones/us-central1-b/instances/fw-probe \
  --destination-ip-address="$BP_IP" --destination-port=5000 --protocol=TCP
gcloud network-management connectivity-tests describe fw-deny-evidence \
  --project cycleft-517515 \
  --format='value(result.reachabilityDetails.result, result.reachabilityDetails.explanation)'
# expect: UNREACHABLE + trace naming the denying (implied) rule / no-match

# 8c. IMMEDIATE cleanup of temporary test resources:
gcloud network-management connectivity-tests delete fw-deny-evidence \
  --project cycleft-517515 --quiet
gcloud network-management connectivity-tests delete fw-deny-evidence-ip \
  --project cycleft-517515 --quiet
gcloud compute instances delete fw-probe --zone us-central1-b --quiet

# Layer distinction cheat-sheet for the three denial flavors:
#   VPC firewall drop      -> curl timeout (000) from ANY source; Connectivity
#                             Test UNREACHABLE; no TLS handshake ever starts
#   STRICT mTLS rejection  -> TCP connects, TLS handshake fails (reset) for
#                             unmeshed clients that DO reach the pod
#   AuthorizationPolicy 403-> full mTLS handshake succeeds, identity rejected

# 9. Config Sync reconciliation: edit an env ConfigMap in Git, push, then:
gcloud container fleet config-management status   # SYNCED; Git value applied;
kubectl get configmap -n mesh-demo -o yaml        # drift is auto-reverted

# 10. Mesh telemetry visible in Cloud Monitoring (istio.io/... metrics) and
#     the two Mesh Governance dashboards.
```

### NEG note (future Ingress/Gateway only)

The backend is a ClusterIP Service consumed by the mesh — no Ingress/Gateway
load balancer exists in this architecture, and Fleet-based
`TRAFFIC_DIRECTOR` endpoint discovery is the accepted Phase B path, so NEG
verification is **not** an acceptance criterion. Note: clusters with network
policy enabled do not auto-annotate Services for container-native load
balancing — **if a future GKE Ingress or Gateway is added, its backend
Service must be explicitly configured with the `cloud.google.com/neg`
annotation** (reviewed change). Do not add NEG annotations or LB resources
speculatively.

### Image note (Binary Authorization Phase 1 path)

Demo images are pinned **by digest** and pulled from Docker Hub through Cloud
NAT (private nodes + NAT from Stage 3). Phase 0 of Binary Authorization allows
this. Before flipping `binary_authz_enforce = true`, Stage 11's pipeline
rebuilds these images into our attested Artifact Registry and the manifests
are re-pointed to `$REGISTRY/app@sha256:...` digests.
