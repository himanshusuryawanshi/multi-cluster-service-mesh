# fleet

Registers every cluster as a member of the GKE Fleet hosted in this project.

## Scope boundary (deliberate)

This module owns **memberships only**. Fleet-level *features* belong to their
consumers — `servicemesh` to the service-mesh module, `configmanagement` to
the config-management module — so feature settings live beside the code that
needs them. Mesh endpoint discovery is enabled by mesh enrollment (fleet API),
not here.

## Key decisions

| Decision | Why |
|---|---|
| `google_gke_hub_membership` resources (not `gcloud --fleet-project` at create-time) | Memberships become Terraform-managed state: reviewable, versioned, destroyed with the cluster (ADR-0004) |
| Membership location = **cluster's region** | Matches the fleet API's registration model (zonal clusters register in their region, not `global`) |
| `authority.issuer` = GKE OIDC URL | Cluster identity within the fleet, per the documented format |
| `membership_id` = cluster name | Consistent identification across fleet, mesh, and Monitoring |

## Inputs

`project_id`, `clusters` (map: `{ name, location }` — the gke module's output).

## Outputs

`memberships` (membership_id, location, resource_link per cluster),
`fleet_host_project`.

## Verification procedures (after apply)

```bash
# All clusters are fleet members:
gcloud container fleet memberships list --project cycleft-517515

# Fleet-level state:
gcloud container fleet describe --project cycleft-517515

# A specific membership:
gcloud container hub memberships describe development \
  --location us-central1 --project cycleft-517515
```

Expected: one membership per cluster, each in state `READY`, with the
resource link pointing at the right cluster.

## Tests

Run from `terraform/modules/fleet`: `terraform test` — verifies the resource
link format (zonal + regional), membership location derivation, and that
memberships exist for every cluster (mocked provider; no GCP contact).
