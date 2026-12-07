resource "google_bigquery_reservation" "central" {
  project            = var.project_id
  name               = var.reservation_name
  location           = var.primary_location
  secondary_location = var.secondary_location
  edition            = "ENTERPRISE_PLUS"
  slot_capacity      = 0
  ignore_idle_slots  = false

  autoscale {
    max_slots = 50
  }

  depends_on = [google_project_service.required]
}

resource "google_bigquery_dataset" "dr" {
  project                    = var.project_id
  dataset_id                 = var.dataset_id
  location                   = var.primary_location
  delete_contents_on_destroy = true

  depends_on = [google_project_service.required]
}

resource "terraform_data" "dataset_dr" {
  triggers_replace = {
    project_id         = var.project_id
    dataset_id         = google_bigquery_dataset.dr.dataset_id
    primary_location   = var.primary_location
    secondary_location = var.secondary_location
    reservation        = google_bigquery_reservation.central.name
    script_sha256      = filesha256("${path.module}/scripts/configure_dataset_dr.sh")
  }

  provisioner "local-exec" {
    command = "bash \"${path.module}/scripts/configure_dataset_dr.sh\""
    environment = {
      PROJECT_ID         = self.triggers_replace.project_id
      DATASET_ID         = self.triggers_replace.dataset_id
      PRIMARY_LOCATION   = self.triggers_replace.primary_location
      SECONDARY_LOCATION = self.triggers_replace.secondary_location
      RESERVATION        = self.triggers_replace.reservation
    }
  }

  lifecycle {
    replace_triggered_by = [google_bigquery_dataset.dr, google_bigquery_reservation.central]
  }
}
