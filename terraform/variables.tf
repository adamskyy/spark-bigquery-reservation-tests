variable "project_id" {
  description = "The project for all test resources and BigQuery jobs."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "Use a valid Google Cloud project ID."
  }
}

variable "deployer_service_account_email" {
  description = "The existing GitHub Actions service account."
  type        = string

  validation {
    condition     = endswith(var.deployer_service_account_email, "@${var.project_id}.iam.gserviceaccount.com")
    error_message = "Use a service account from the test project."
  }
}

variable "primary_location" {
  description = "The primary region for BigQuery and Spark."
  type        = string
  default     = "europe-west4"

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]+$", var.primary_location))
    error_message = "Use a single Google Cloud region."
  }
}

variable "secondary_location" {
  description = "The secondary region for managed disaster recovery."
  type        = string
  default     = "europe-west1"

  validation {
    condition = (
      can(regex("^[a-z]+-[a-z]+[0-9]+$", var.secondary_location)) &&
      var.secondary_location != var.primary_location
    )
    error_message = "Use a single region different from the primary region."
  }
}

variable "reservation_name" {
  description = "The failover reservation name."
  type        = string
  default     = "central-dr"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,62}$", var.reservation_name))
    error_message = "Use lowercase letters, digits, and hyphens."
  }
}

variable "dataset_id" {
  description = "The only dataset used by the connector tests."
  type        = string
  default     = "connector_tests_dr"

  validation {
    condition     = can(regex("^[a-zA-Z0-9_]+$", var.dataset_id)) && length(var.dataset_id) <= 1024
    error_message = "Use a valid BigQuery dataset ID."
  }
}
