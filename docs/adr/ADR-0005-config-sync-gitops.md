# ADR-0005: Config Sync (Fleet Feature) with GitOps from This Repository

- Status: Accepted (2026-12-15)

## Context

The platform needs Git-based, cluster-agnostic configuration management with
environment-specific overrides, namespace management, and policy enforcement.
Google's currently supported mechanism is **Config Sync**, managed through the
fleet (`gkehub`) feature `configmanagement` — the "Fleet configuration
management" capability. (The legacy `ConfigManagementOperator` in-cluster
approach is deprecated.)

## Options

1. **Config Sync fleet feature, unstructured repo, single root sync (chosen)** —
   officially supported, Terraform-manageable via
   `google_gke_hub_feature`/`google_gke_hub_feature_membership`, syncs straight
   from a Git repo (this one), supports per-cluster `ClusterSelector` for
   environment differences.
2. Per-cluster `RootSync`/`RepoSync` CRs applied manually — more flexible
   (multi-repo) but adds moving parts we don't need at this scale.
3. Flux/ArgoCD — viable OSS alternatives, but off the Google-supported fleet
   governance path the brief asks for.

## Decision

- Enable the `configmanagement` fleet feature; every cluster (including
  additional ones) gets Config Sync with a root sync pointing to this
  repository's `config-sync/` directory (unstructured format), branch `main`.
- Repository layout (implemented Stage 8):

  ```
  config-sync/
  ├── cluster-configs/       # Cluster-scoped: RBAC, quotas, mesh baseline
  └── namespaces/
      ├── mesh-baseline/     # namespaces + istio labels common to ALL clusters
      ├── env-development/   # dev-only overrides (ClusterSelector)
      ├── env-staging/       # staging-only overrides
      └── env-production/    # prod-only overrides (incl. stricter authz)
  ```

- Namespace injection labels (`istio-injection=enabled`) and
  `AuthorizationPolicy`/`NetworkPolicy` baselines are **applied by Config
  Sync**, not by hand — making governance auditable in Git.
- Config Sync authenticates to GitHub via a deploy key (least privilege,
  read-only) — no PAT in cluster config. Documented at Stage 8.

## Consequences

- Config changes propagate: Git push → Config Sync poll (default) → apply on
  every registered cluster → env-specific sets selected by ClusterSelector.
  Drift is auto-reverted.
- Config Sync and the mesh auto-neg annotation interaction (ADR-0003): Config
  Sync must not strip `cloud.google.com/neg` annotations — our manifests either
  omit annotations entirely (letting the mesh add them) or include them
  explicitly.
- Fleet feature naming caveat: newer docs call this "Fleet configuration
  management"; the Terraform feature id remains `configmanagement` (verified at
  Stage 8 against current provider schema).
