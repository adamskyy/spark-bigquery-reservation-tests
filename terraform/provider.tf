terraform {
  required_version = "~> 1.17.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "7.46.2"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.primary_location
}
