#!/usr/bin/env bash
# =============================================================================
# destroy.sh — DESTRUCTIVE. Double-confirmed, review-first teardown.
#
# Safety rules:
#   - shows a destroy PLAN first (what will be destroyed)
#   - requires typing the project ID AND the word "destroy"
#   - production cluster has deletion_protection=true: Terraform will REFUSE
#     to destroy it until the flag is set false in a reviewed change — that
#     failure is a feature, not a bug
#   - this script NEVER touches the project's pre-existing `default` VPC:
#     it only applies what Terraform itself manages
#   - never deletes the Terraform state (commented cleanup at the end)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/../terraform"

PROJECT=$(grep -E '^project_id' terraform.tfvars | cut -d= -f2 | tr -d ' "')
: "${PROJECT:=UNKNOWN}"

echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
echo " WARNING: this destroys EVERYTHING Terraform manages in $PROJECT:"
echo " clusters, VPC/networking, registry, KMS, attestor, fleet, IAM bindings."
echo " It does NOT touch resources outside Terraform state (e.g. the default VPC)."
echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
echo
read -r -p "Type the project ID to confirm the target: " TYPED_PROJECT
[[ "$TYPED_PROJECT" == "$PROJECT" ]] || { echo "ABORTED: project mismatch."; exit 1; }
read -r -p "Type 'destroy' to continue: " TYPED_VERB
[[ "$TYPED_VERB" == "destroy" ]] || { echo "ABORTED."; exit 1; }

echo
echo "==> Building the destroy plan (no changes yet)"
terraform plan -destroy -input=false -out=tfplan-destroy
terraform show tfplan-destroy

echo
echo "==> If production is deletion-protected, apply will FAIL by design:"
echo "    set deletion_protection=false in terraform/locals.tf as a reviewed"
echo "    change first."
read -r -p "Type 'destroy' again to apply: " TYPED_VERB2
[[ "$TYPED_VERB2" == "destroy" ]] || { echo "ABORTED."; rm -f tfplan-destroy; exit 1; }

terraform apply -input=false tfplan-destroy
rm -f tfplan-destroy

echo "==> Destroy complete."
echo "    Optional state cleanup (irreversible, run manually):"
echo "      rm -rf terraform/.terraform terraform/terraform.tfstate* terraform/.terraform.lock.hcl"
