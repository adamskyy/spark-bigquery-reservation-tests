resource "google_compute_network" "spark" {
  project                 = var.project_id
  name                    = "spark-bq-tests"
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"

  depends_on = [google_project_service.required]
}

resource "google_compute_subnetwork" "spark" {
  project                  = var.project_id
  name                     = "spark-bq-tests-${var.primary_location}"
  region                   = var.primary_location
  network                  = google_compute_network.spark.id
  ip_cidr_range            = "10.80.0.0/24"
  private_ip_google_access = true
}

resource "google_compute_firewall" "spark_internal" {
  project       = var.project_id
  name          = "spark-bq-tests-internal"
  network       = google_compute_network.spark.name
  direction     = "INGRESS"
  source_ranges = [google_compute_subnetwork.spark.ip_cidr_range]
  target_tags   = ["spark-bq-tests"]

  allow {
    protocol = "tcp"
    ports    = ["0-65535"]
  }

  allow {
    protocol = "udp"
    ports    = ["0-65535"]
  }

  allow {
    protocol = "icmp"
  }
}
