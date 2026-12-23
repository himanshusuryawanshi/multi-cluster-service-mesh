#!/usr/bin/env bash
# =============================================================================
# bootstrap-backend.sh — one-time GCS Terraform state backend bootstrap
# (Phase 2 of docs/terraform-guide.md; decoupled from the state it will store).
#
# Creates a versioned, access-controlled bucket. Then YOU switch backends in a
# reviewed change and migrate state (commands printed at the end).
# Refuses to run without --yes. This is the ONLY script that mutates GCP
# outside a Terraform apply — by design (circular-dependency avoidance).
# =============================================================================
set -euo pipefail

PROJECT="" LOCATION="us-central1" YES=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) PROJECT="$2"; shift 2 ;;
    --location) LOCATION="$2"; shift 2 ;;
    --yes) YES=true; shift ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done
[[ -n "$PROJECT" ]] || { echo "Usage: $0 --project PROJECT [--location us-central1] --yes"; exit 1; }
[[ "$YES" == "true" ]] || { echo "This creates a GCS bucket. Re-run with --yes to proceed."; exit 1; }

BUCKET="gs://${PROJECT}-tfstate"

echo "==> Creating state bucket $BUCKET ($LOCATION)"
gcloud storage buckets create "$BUCKET" \
  --project="$PROJECT" --location="$LOCATION" \
  --uniform-bucket-level-access \
  --public-access-prevention

echo "==> Enabling object versioning"
gcloud storage buckets update "$BUCKET" --versioning

echo "==> Done. Next steps (manual, reviewed):"
cat <<EOF

  1. In terraform/versions.tf, uncomment the backend "gcs" block and set:
       bucket = "${PROJECT}-tfstate"
       prefix = "mesh-governance/terraform"

  2. Migrate state (keeps local state intact until migration succeeds):
       cd terraform && terraform init -migrate-state -input=false

  3. terraform plan   # should show NO changes

Notes:
  - Terraform talks to GCS with your gcloud ADC credentials — no keys.
  - Access control: uniform bucket-level access; only project members with
    roles/storage.* can read/write. IAM is NOT modified by this script.
EOF
