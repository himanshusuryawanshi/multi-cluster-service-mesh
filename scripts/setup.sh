#!/usr/bin/env bash
# =============================================================================
# setup.sh — pre-flight checks ONLY (read-only; never mutates anything).
# Verifies tooling, authentication, the active GCP project, and the APIs this
# platform expects. Safe to run any time.
# =============================================================================
set -uo pipefail

EXPECTED_PROJECT="${1:-}"
if [[ -z "$EXPECTED_PROJECT" ]]; then
  EXPECTED_PROJECT=$(grep -E '^project_id' terraform/terraform.tfvars 2>/dev/null | cut -d= -f2 | tr -d ' "')
fi
: "${EXPECTED_PROJECT:=cycleft-517515}"

fail=0
ok()   { echo "  [ OK ] $1"; }
bad()  { echo "  [FAIL] $1"; fail=1; }
warn() { echo "  [WARN] $1"; }

echo "== Tooling =="
for tool in terraform gcloud kubectl gh python3 openssl ruby git; do
  command -v "$tool" >/dev/null 2>&1 && ok "$tool ($($tool --version 2>&1 | head -1 | cut -c1-60))" || bad "$tool not installed"
done
command -v docker >/dev/null 2>&1 && ok "docker" || warn "docker not found (needed only for image builds)"

echo "== gcloud authentication =="
ACCOUNT=$(gcloud config get-value account 2>/dev/null)
[[ -n "$ACCOUNT" && "$ACCOUNT" != "(unset)" ]] && ok "authenticated account configured" || bad "no authenticated gcloud account (run: gcloud auth login)"

echo "== Active project =="
ACTIVE_PROJECT=$(gcloud config get-value project 2>/dev/null)
if [[ "$ACTIVE_PROJECT" == "$EXPECTED_PROJECT" ]]; then
  ok "active project = $ACTIVE_PROJECT"
else
  bad "active project is '$ACTIVE_PROJECT', expected '$EXPECTED_PROJECT' (run: gcloud config set project $EXPECTED_PROJECT)"
fi

echo "== Billing =="
gcloud billing projects describe "$EXPECTED_PROJECT" --format='value(billingEnabled)' 2>/dev/null | grep -qi true \
  && ok "billing enabled" || warn "could not confirm billing (check manually)"

echo "== API readiness (read-only) =="
ENABLED=$(gcloud services list --enabled --format='value(config.name)' 2>/dev/null || true)
for api in compute.googleapis.com container.googleapis.com gkehub.googleapis.com \
           artifactregistry.googleapis.com monitoring.googleapis.com logging.googleapis.com \
           cloudresourcemanager.googleapis.com; do
  grep -qx "$api" <<<"$ENABLED" && ok "$api" || warn "$api not yet enabled (Terraform enables it on first apply)"
done
for api in mesh.googleapis.com binaryauthorization.googleapis.com cloudkms.googleapis.com containeranalysis.googleapis.com; do
  grep -qx "$api" <<<"$ENABLED" && ok "$api" || warn "$api not yet enabled (added by later-stage Terraform; enablement happens at apply)"
done

echo "== Terraform working directory =="
if [[ -d terraform/.terraform ]]; then
  ok "terraform initialized"
else
  warn "terraform not initialized (run: cd terraform && terraform init)"
fi

echo
if [[ $fail -eq 1 ]]; then
  echo "RESULT: setup check FAILED — fix the [FAIL] items above."
  exit 1
fi
echo "RESULT: setup check PASSED (warnings are informational)."
