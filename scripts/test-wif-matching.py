#!/usr/bin/env python3
"""Representative-fixture test for the GitHub WIF composite trust bindings.

Model (per Google's documented principal identifiers):
  - The "by attribute" principal identifier is ONE attribute name/value pair:
      principalSet://iam.googleapis.com/projects/NUMBER/locations/global/
        workloadIdentityPools/POOL/attribute.NAME/VALUE
  - Each permitted workflow therefore has ONE COMPLETE composite identity,
    mapped in the provider as attribute.ci_identity (CEL concatenation of
    repository_id | workflow_ref | event_name | environment, delimiter "|",
    absent environment -> empty segment).
  - A credential matches a binding ONLY when its computed ci_identity is
    EXACTLY equal. A different workflow/ref/event/environment/repo, or any
    missing required claim (CEL concat fails -> attribute unset), matches
    nothing. There is no partial-attribute match.

The provider-level condition (checked before bindings) additionally requires
exact repository name, numeric repository_id, and numeric repository_owner_id.

Binding fixtures MIRROR terraform/modules/security/main.tf locals (Terraform
tests assert the real resource member strings). These are FIXTURES: this test
validates the proposed mapping logic, NOT a live Google IAM authorization
decision. The one-time real-token inspection in docs/ci-cd-setup.md remains
mandatory after WIF is enabled.

Exit 0 = every fixture resolves exactly as the trust design requires.
"""

# --- Provider-condition gate (must pass before any binding is considered) -----
PROVIDER_CONDITION = {
    "repository": "example-org/multi-cluster-service-mesh",
    "repository_id": "22222222",
    "repository_owner_id": "11111111",
}

# --- Binding fixtures (single composite attribute; mirror of main.tf) ---------
BASE = "principalSet://iam.googleapis.com/projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/github-actions"
ORG, REPO, REPO_ID = "example-org", "multi-cluster-service-mesh", "22222222"


def encode(value: str) -> str:
    return (
        value.replace("%", "%25")
        .replace("/", "%2F")
        .replace("|", "%7C")
        .replace("@", "%40")
    )


def ci_identity(claims: dict):
    """Replicates the provider's CEL mapping with PRESENCE semantics:

      attribute.ci_identity =
        assertion.repository_id + "|" + assertion.workflow_ref + "|" +
        assertion.event_name + "|" +
        (has(assertion.environment) ? assertion.environment : '')

    - absent environment CLAIM (key not in the token) -> has() is false ->
      empty segment;
    - present-but-null environment -> has() is true but string concatenation
      with null fails in CEL -> attribute unset -> fail closed;
    - any missing REQUIRED claim (repository_id / workflow_ref /
      event_name) -> CEL fails -> attribute unset -> fail closed.
    """
    if (
        claims.get("repository_id") is None
        or claims.get("workflow_ref") is None
        or claims.get("event_name") is None
    ):
        return None
    if "environment" in claims and claims["environment"] is None:
        return None  # present-but-null: CEL concat with null errors
    environment = claims.get("environment", "")  # has() false -> ''
    return "|".join([claims["repository_id"], claims["workflow_ref"], claims["event_name"], environment])


def principal(composite: str) -> str:
    return f"{BASE}/attribute.ci_identity/{encode(composite)}"


BINDINGS = {
    "executor-plan": principal(ci_identity({"repository_id": REPO_ID, "workflow_ref": f"{ORG}/{REPO}/.github/workflows/terraform-validate.yml@refs/heads/main", "event_name": "push"})),
    "executor-apply": principal(ci_identity({"repository_id": REPO_ID, "workflow_ref": f"{ORG}/{REPO}/.github/workflows/terraform-apply.yml@refs/heads/main", "event_name": "workflow_dispatch", "environment": "gcp-platform"})),
    "ci-signer": principal(ci_identity({"repository_id": REPO_ID, "workflow_ref": f"{ORG}/{REPO}/.github/workflows/release-sign.yml@refs/heads/main", "event_name": "workflow_dispatch"})),
}


def resolve(credential: dict) -> list:
    """Provider condition gate + exact composite match."""
    for claim, expected in PROVIDER_CONDITION.items():
        if credential.get(claim) != expected:
            return []  # rejected by the provider condition
    composite = ci_identity(credential)
    if composite is None:
        return []
    return [name for name, member in BINDINGS.items() if member == principal(composite)]


def token(workflow_file=None, ref="refs/heads/main", event=None, environment=None,
          repo_id=REPO_ID, repo=f"{ORG}/{REPO}", owner_id="11111111"):
    """Builds a representative claim set. environment=None means the claim is
    ABSENT (has() false); to model a present-but-null claim, set the key
    explicitly on the returned dict."""
    d = {"repository": repo, "repository_id": repo_id, "repository_owner_id": owner_id, "ref": ref}
    if workflow_file is not None:
        d["workflow_ref"] = f"{ORG}/{REPO}/.github/workflows/{workflow_file}@{ref}"
    if event is not None:
        d["event_name"] = event
    if environment is not None:
        d["environment"] = environment
    return d


_null_env_apply = token("terraform-apply.yml", event="workflow_dispatch")
_null_env_apply["environment"] = None  # present-but-null claim (pathological)

FIXTURES = [
    # (description, credential, expected matching bindings)
    (
        "plan: no environment claim -> empty final segment -> plan binding only",
        token("terraform-validate.yml", event="push"),
        ["executor-plan"],
    ),
    (
        "signer: no environment claim -> empty final segment -> signer binding only",
        token("release-sign.yml", event="workflow_dispatch"),
        ["ci-signer"],
    ),
    (
        "apply: environment=gcp-platform -> apply binding only",
        token("terraform-apply.yml", event="workflow_dispatch", environment="gcp-platform"),
        ["executor-apply"],
    ),
    (
        "REJECTED: apply token with MISSING environment (empty segment != gcp-platform)",
        token("terraform-apply.yml", event="workflow_dispatch"),
        [],
    ),
    (
        "REJECTED: apply token with a DIFFERENT environment",
        token("terraform-apply.yml", event="workflow_dispatch", environment="staging-env"),
        [],
    ),
    (
        "REJECTED: apply token with an explicitly NULL environment claim "
        "(has() true, concat fails -> attribute unset -> no unintended identity)",
        _null_env_apply,
        [],
    ),
    (
        "REJECTED: different workflow, same repository ID",
        token("some-other-workflow.yml", event="push"),
        [],
    ),
    (
        "REJECTED: different event (workflow_dispatch on the validate workflow)",
        token("terraform-validate.yml", event="workflow_dispatch", environment="gcp-platform"),
        [],
    ),
    (
        "REJECTED: different ref (non-main branch)",
        token("terraform-apply.yml", ref="refs/heads/feature-x", event="workflow_dispatch", environment="gcp-platform"),
        [],
    ),
    (
        "REJECTED: PR merge ref (refs/pull/*)",
        token("terraform-validate.yml", ref="refs/pull/42/merge", event="push"),
        [],
    ),
    (
        "REJECTED: missing workflow_ref (required claim absent -> CEL fails -> fail closed)",
        {"repository": f"{ORG}/{REPO}", "repository_id": REPO_ID,
         "repository_owner_id": "11111111", "ref": "refs/heads/main", "event_name": "push"},
        [],
    ),
    (
        "REJECTED: missing event_name (required claim absent -> CEL fails -> fail closed)",
        {"repository": f"{ORG}/{REPO}", "repository_id": REPO_ID,
         "repository_owner_id": "11111111", "ref": "refs/heads/main",
         "workflow_ref": f"{ORG}/{REPO}/.github/workflows/terraform-validate.yml@refs/heads/main"},
        [],
    ),
    (
        "REJECTED: repository ID mismatch (provider condition)",
        token("terraform-apply.yml", event="workflow_dispatch", environment="gcp-platform", repo_id="99999999"),
        [],
    ),
    (
        "REJECTED: owner ID mismatch (provider condition)",
        token("terraform-apply.yml", event="workflow_dispatch", environment="gcp-platform", owner_id="99999999"),
        [],
    ),
    (
        "REJECTED: repository name mismatch (provider condition, cybersquatting guard)",
        token("terraform-apply.yml", event="workflow_dispatch", environment="gcp-platform",
              repo="evil-org/multi-cluster-service-mesh"),
        [],
    ),
    (
        "REJECTED: signer token cannot match either executor identity",
        token("release-sign.yml", event="workflow_dispatch"),
        ["ci-signer"],
    ),
    (
        "REJECTED: partial attributes only (no workflow_ref, no event) match nothing",
        {"repository_id": REPO_ID, "repository": f"{ORG}/{REPO}", "repository_owner_id": "11111111"},
        [],
    ),
]


def main() -> int:
    failures = 0
    for description, credential, expected in FIXTURES:
        matched = resolve(credential)
        status = "PASS" if matched == expected else "FAIL"
        if matched != expected:
            failures += 1
        print(f"[{status}] {description} -> {matched or 'no binding'}")

    # Explicit cross-checks: signer never matches an executor identity.
    signer_token = token("release-sign.yml", event="workflow_dispatch")
    assert "executor-plan" not in resolve(signer_token) and "executor-apply" not in resolve(signer_token)
    plan_token = token("terraform-validate.yml", event="push")
    assert "ci-signer" not in resolve(plan_token) and "executor-apply" not in resolve(plan_token)
    apply_token = token("terraform-apply.yml", event="workflow_dispatch", environment="gcp-platform")
    assert "ci-signer" not in resolve(apply_token) and "executor-plan" not in resolve(apply_token)
    print("[PASS] signer/plan/apply identities are mutually exclusive")

    print()
    if failures:
        print(f"FAIL: {failures} fixture(s) violated the trust design.")
        return 1
    print("PASS: all representative OIDC claim fixtures resolve per the composite-identity design")
    print("      (fixtures validate the proposed mapping logic, NOT a live Google IAM")
    print("       authorization decision — docs/ci-cd-setup.md's real-token inspection")
    print("       remains mandatory after WIF is enabled).")
    return 0


if __name__ == "__main__":
    import sys

    sys.exit(main())
