#!/usr/bin/env bash
# =============================================================================
# deploy.sh — review-gated Terraform deploy.
#
# Safety rules:
#   - runs validate.sh first (fails fast)
#   - ALWAYS shows the plan before applying
#   - REFUSES plans containing destroys unless --allow-destroy is passed
#   - requires typing the project ID, then typing "apply"
#   - never touches gcloud/CLI resources directly — Terraform only
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/../terraform"

ALLOW_DESTROY=false
[[ "${1:-}" == "--allow-destroy" ]] && ALLOW_DESTROY=true

PROJECT=$(grep -E '^project_id' terraform.tfvars | cut -d= -f2 | tr -d ' "')
: "${PROJECT:=UNKNOWN}"

echo "==> Running validation first"
"../scripts/validate.sh"

echo
echo "==> Creating plan"
terraform plan -input=false -out=tfplan
PLAN_JSON=$(terraform show -json tfplan)
CREATES=$(python3 -c "import json,sys; p=json.load(sys.stdin); print(sum(1 for r in p['resource_changes'] if 'create' in r['change']['actions']))" <<<"$PLAN_JSON")
CHANGES=$(python3 -c "import json,sys; p=json.load(sys.stdin); print(sum(1 for r in p['resource_changes'] if r['change']['actions'] != ['create'] and r['change']['actions'] != ['no-op']))" <<<"$PLAN_JSON")
DESTROYS=$(python3 -c "import json,sys; p=json.load(sys.stdin); print(sum(1 for r in p['resource_changes'] if 'delete' in r['change']['actions']))" <<<"$PLAN_JSON")

echo
echo "==> Plan summary: $CREATES to create, $CHANGES to update, $DESTROYS to destroy"

if [[ "$DESTROYS" -gt 0 && "$ALLOW_DESTROY" != "true" ]]; then
  echo
  echo "ABORTED: this plan contains $DESTROYS destruction(s)."
  echo "Destruction is handled by scripts/destroy.sh, or re-run with --allow-destroy"
  echo "after reviewing the full plan above (terraform show tfplan)."
  exit 1
fi

echo
read -r -p "Type the project ID to confirm deployment target [$PROJECT]: " TYPED
[[ "$TYPED" == "$PROJECT" ]] || { echo "ABORTED: project mismatch."; exit 1; }
read -r -p "Type 'apply' to apply this reviewed plan: " VERB
[[ "$VERB" == "apply" ]] || { echo "ABORTED."; exit 1; }

terraform apply -input=false tfplan
rm -f tfplan
echo "==> Deploy complete."
