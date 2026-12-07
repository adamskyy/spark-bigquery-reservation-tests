output "project_id" {
  value = var.project_id
}

output "reservation" {
  value = google_bigquery_reservation.central.id
}

output "dataset" {
  value = "${var.project_id}.${google_bigquery_dataset.dr.dataset_id}"
}

output "workload_service_account" {
  value = google_service_account.spark.email
}

output "workload_bucket" {
  value = google_storage_bucket.workload.url
}

output "subnetwork" {
  value = google_compute_subnetwork.spark.id
}

output "network_tag" {
  value = "spark-bq-tests"
}

output "dr_configuration" {
  value = {
    project_id         = var.project_id
    dataset_id         = google_bigquery_dataset.dr.dataset_id
    primary_location   = var.primary_location
    secondary_location = var.secondary_location
    reservation        = google_bigquery_reservation.central.name
  }
}
