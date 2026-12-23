variable "project_id" {
  description = "GCP project ID."
  type        = string
}

variable "log_retention_days" {
  description = "Retention (days) for the _Default log bucket. The _Required bucket is fixed by Google and unaffected."
  type        = number
  default     = 30

  validation {
    condition     = var.log_retention_days >= 1 && var.log_retention_days <= 30
    error_message = "log_retention_days must be between 1 and 30 (platform target: 30 days — longer retention is a cost decision, not a default)."
  }
}

variable "alert_email" {
  description = "Email address for alert notifications. Empty = alerts visible in the console only (no notification channel created)."
  type        = string
  default     = ""
}
