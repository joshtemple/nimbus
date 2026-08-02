terraform {
  required_version = ">= 1.3.0"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 4.50.0"
    }
  }
  backend "gcs" {
    bucket = "nimbus-rig-tfstate"
    prefix = "terraform/state"
  }
}

provider "google" {
  project = var.project
  region  = var.region
  zone    = var.zone

  # google_billing_budget goes through billingbudgets.googleapis.com, which refuses local
  # Application Default Credentials unless a quota project is attached. Without these two the
  # budget resource 403s and every plan/apply fails -- including ./nimbus.sh start.
  user_project_override = true
  billing_project       = var.project
}
