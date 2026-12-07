resource "google_service_account" "spark" {
  project      = var.project_id
  account_id   = "spark-bq-tests"
  display_name = "Spark BigQuery tests"

  depends_on = [google_project_service.required]
}

resource "google_storage_bucket" "workload" {
  project                     = var.project_id
  name                        = "${var.project_id}-tests"
  location                    = var.primary_location
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true

  depends_on = [google_project_service.required]
}

resource "google_project_iam_member" "spark" {
  for_each = toset([
    "roles/bigquery.jobUser",
    "roles/dataproc.serverlessNode",
    "roles/dataprocrm.nodeServiceAgent",
  ])

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.spark.email}"
}

resource "google_bigquery_dataset_iam_member" "spark" {
  project    = var.project_id
  dataset_id = google_bigquery_dataset.dr.dataset_id
  role       = "roles/bigquery.dataEditor"
  member     = "serviceAccount:${google_service_account.spark.email}"
}

resource "google_storage_bucket_iam_member" "spark" {
  bucket = google_storage_bucket.workload.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.spark.email}"
}

resource "google_storage_bucket_iam_member" "spark_bucket_viewer" {
  bucket = google_storage_bucket.workload.name
  role   = "roles/storage.bucketViewer"
  member = "serviceAccount:${google_service_account.spark.email}"
}

resource "google_project_iam_custom_role" "reservation_user" {
  project     = var.project_id
  role_id     = "bqReservationUser"
  title       = "BigQuery Reservation User"
  description = "Lets the Spark service account select a reservation for its jobs."
  permissions = ["bigquery.reservations.use"]

  depends_on = [google_project_service.required]
}

resource "google_project_iam_member" "reservation_user" {
  project = var.project_id
  role    = google_project_iam_custom_role.reservation_user.id
  member  = "serviceAccount:${google_service_account.spark.email}"
}

resource "google_service_account_iam_member" "batch_submitter" {
  service_account_id = google_service_account.spark.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${var.deployer_service_account_email}"
}
