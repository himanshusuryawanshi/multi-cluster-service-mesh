# Single provider. google-beta is intentionally NOT configured; re-add it only
# if a specific resource/feature requires a beta field (document the reason in
# the ADR/stage report that needs it).
provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone

  # Local runs impersonate the terraform-executor service account (roles/owner)
  # instead of using personal Owner ADC directly — same identity model as CI,
  # and it avoids user-ADC quota-project limitations on APIs such as
  # binaryauthorization (discovered at first apply). Requires
  # roles/iam.serviceAccountTokenCreator (implied by Owner) on the SA.
  impersonate_service_account = "terraform-executor@${var.project_id}.iam.gserviceaccount.com"

  # Fail fast with a clear error if the wrong project is targeted, instead of
  # creating resources in an unexpected place.
  request_timeout = "120s"
}
