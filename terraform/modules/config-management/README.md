# config-management

**Config Sync** via the fleet feature — GitOps for every cluster (permanent
and additional) from this repository's `config-sync/` directory (ADR-0005).

## Resources

| Resource | Purpose |
|---|---|
| `google_gke_hub_feature` (`configmanagement`, `global`) | Enables Config Sync on the fleet (once) |
| `google_gke_hub_feature_membership` per cluster | `management = MANAGEMENT_MANUAL` (Google no longer supports Config Sync auto-upgrade for new installations — discovered at first apply) + the root sync |

## Git configuration (from `var.config_sync`)

- `source_format = unstructured` — plain Kubernetes YAML (the current
  recommended mode; no hierarchy requirement).
- `sync_repo` / `sync_branch = main` / `policy_dir = config-sync`.
- `secret_type = ssh` — a **read-only GitHub deploy key**, stored as the
  `git-creds` Secret in each cluster's `config-management-system` namespace.
  The private key never enters Git or Terraform (bootstrap below).
- `prevent_drift = false` — deliberate, with precise semantics:
  - it disables ONLY the Config Sync **admission webhook** (manual
    `kubectl edit/apply` of synced objects is no longer blocked);
  - **built-in self-healing stays enabled**: fields explicitly declared in
    Git continue to be reconciled back to the declared state;
  - it does **NOT** prevent controller fights: if Config Sync and another
    controller both modify the same field, the conflict exists regardless of
    this flag;
  - **`cloud.google.com/neg` ownership contract**: the GKE NEG controller
    owns these annotations — keep them **undeclared** in Git; if ever
    declared deliberately, the values must agree with the GKE controller's
    intended configuration, and **Stage 12 must verify** Config Sync and GKE
    do not fight over Service annotations. `prevent_drift = false` does not
    resolve such conflicts by itself.
- With `sync_repo = ""` the feature is enabled but syncs nothing — apply stays
  unblocked until a GitHub remote exists.

## Deployment-key bootstrap (once the repo remote exists)

```bash
# 1. Generate a dedicated read-only key pair (never commit the private half)
ssh-keygen -t ed25519 -C "config-sync deploy key" -f config-sync-deploy-key -N ""

# 2. GitHub -> repo -> Settings -> Deploy keys -> Add:
#    public half (config-sync-deploy-key.pub), READ-ONLY

# 3. Set sync_repo in terraform.tfvars, then:
#    terraform apply   (enables sync on every cluster)

# 4. Create the git-creds Secret in EACH cluster (bootstrap once; Config Sync
#    keeps everything else in sync):
for C in development staging production; do
  gcloud container clusters get-credentials $C --location us-central1-$( [ $C = development ] && echo a || ([ $C = staging ] && echo b || echo c) )
  kubectl create ns config-management-system --dry-run=client -o yaml | kubectl apply -f -
  kubectl create secret generic git-creds -n config-management-system \
    --from-file=ssh=config-sync-deploy-key
done

# 5. Verify:
gcloud container fleet config-management status    # SYNCED per cluster
```

## Verification (after apply)

```bash
gcloud container fleet config-management status
kubectl get rootsync -n config-management-system        # per cluster
kubectl get reposync  -n config-management-system
```

## Inputs

`project_id`, `memberships`, `config_sync` (`sync_repo`, `sync_branch`,
`policy_dir`, `secret_type`).

## Tests

`terraform test` (mocked): feature identity, per-membership management mode,
git block present/absent depending on `sync_repo`, correct policy dir.
