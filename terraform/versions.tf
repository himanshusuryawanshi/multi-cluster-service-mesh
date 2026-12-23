terraform {
  # Enforced by scripts and CI; installed CLI is 1.15.x (audited Stage 0).
  required_version = ">= 1.9.0"

  # Phase 1 uses local state. See docs/terraform-guide.md for the documented
  # GCS backend bootstrap (scripts/bootstrap-backend.sh, Stage 11) before
  # adding a backend block here.
  #
  # backend "gcs" {
  #   bucket = "PLACEHOLDER-created-by-bootstrap-backend-script"
  #   prefix = "mesh-governance/terraform"
  # }

  required_providers {
    # Latest major at time of pinning: 8.12.0 (registry query, Stage 2).
    # ~> 8.0 tracks 8.x patch/minor releases without jumping majors.
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
  }
}
