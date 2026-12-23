# ADR-0007: Control Plane Access — Private Nodes + Authorized Networks

- Status: Accepted (2026-12-15)
- Relates to: docs/networking.md §9

## Context

The brief requires private nodes and says control planes must not be exposed
publicly *without a justified security design*. GKE offers:

1. **Private endpoint only** (`enable_private_endpoint = true`): control plane
   reachable solely from inside the VPC (or via peering). Developer access
   then requires a bastion VM, IAP tunnel, or VPN — every `kubectl` call goes
   through an extra hop.
2. **Public endpoint with authorized networks** (`enable_private_endpoint =
   false`, private nodes on): control plane has a public IP but accepts
   connections only from an allowlist of CIDRs; nodes remain private;
   node↔master traffic stays on private IPs.

## Decision

**Option 2 for the learning phase**, with the security design that justifies
it:

- `master_authorized_networks` = the developer's current IP (Terraform
  variable, required, validated; instructions to fetch it are in the
  deployment guide) — the endpoint is *restricted*, not open.
- Nodes are fully private (no public IPs, NAT egress only) — the attack
  surface exposed to the internet is one TLS-authenticated, IAM-authorized,
  CIDR-restricted API endpoint, which is how the majority of real GKE
  deployments are operated.
- The module exposes `enable_private_endpoint` so Option 1 is a one-variable
  flip; the production graduation path (ADR-0001) recommends enabling it
  together with an IAP bastion.

## Rejected / deferred

- Private-endpoint-only now: highest security, but adds a paid bastion (~$7/mo
  + maintenance) and complicates every verification command in the testing
  guide — poor cost/benefit for a single-student platform. Documented as the
  hardening step rather than skipped silently.
- Public endpoint without authorized networks: never.

## Consequences

- Terraform plan will always show the authorized-network CIDR; changing your
  source IP requires re-applying with the new value (documented in
  troubleshooting).
- CI/CD does **not** need control-plane network access: Terraform/GKE/fleet
  APIs are Google APIs (over the internet, IAM-authenticated); Kubernetes
  manifests deploy via Config Sync from Git (ADR-0005).
