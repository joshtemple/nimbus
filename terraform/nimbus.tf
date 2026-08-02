# 1. Dedicated Service Account for the Gaming VM
resource "google_service_account" "gaming_sa" {
  account_id   = "nimbus-gaming-sa"
  display_name = "Nimbus Cloud Gaming Service Account"
}

# Grant the service account admin access to the Nimbus state and storage bucket
resource "google_storage_bucket_iam_member" "sa_storage_admin" {
  bucket = var.bucket_name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.gaming_sa.email}"
}

# 2. Public firewall: only the ports Moonlight genuinely needs from the open internet.
# Administrative ports deliberately live in the IAP-only rule below. RDP and WinRM were
# previously exposed to 0.0.0.0/0 on a box whose password was committed to this repository.
resource "google_compute_firewall" "sunshine_firewall" {
  name    = "allow-nimbus-gaming-stream"
  network = "default"

  allow {
    protocol = "tcp"
    # 47984, 47989, 48010: Sunshine/Moonlight Control & Streaming
    ports = ["47984", "47989", "48010"]
  }

  allow {
    protocol = "udp"
    # 47998, 47999, 48000, 48002, 48010: Sunshine/Moonlight Audio/Video streaming & control
    ports = ["47998", "47999", "48000", "48002", "48010"]
  }

  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["nimbus-stream"]
}

# Administrative access, reachable only through GCP Identity-Aware Proxy.
# Port 5985 (cleartext WinRM) is intentionally absent: nimbus-debug.py uses 5986 over TLS.
resource "google_compute_firewall" "iap_admin_firewall" {
  name    = "allow-nimbus-iap-admin"
  network = "default"

  allow {
    protocol = "tcp"
    # 47990: Sunshine HTTPS Web UI
    # 3389:  RDP for debugging
    # 5986:  WinRM over TLS, used by scripts/nimbus-debug.py
    ports = ["47990", "3389", "5986"]
  }

  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["nimbus-stream"]
}

# 3. The Ephemeral Gaming VM Instance
resource "google_compute_instance" "gaming_vm" {
  name         = "nimbus-spot-rig"
  machine_type = var.machine_type
  zone         = var.zone
  tags         = ["nimbus-stream"]

  # Enable Spot VM scheduling to minimize costs by 60-90%
  scheduling {
    provisioning_model          = "SPOT"
    preemptible                 = true
    automatic_restart           = false
    instance_termination_action = "STOP"
  }

  # NVIDIA L4 GPU accelerator
  guest_accelerator {
    type  = "nvidia-l4"
    count = 1
  }

  # Boot disk using custom image family built by Packer
  boot_disk {
    initialize_params {
      image = "projects/${var.project}/global/images/family/${var.image_family}"
      size  = 50
      type  = "pd-balanced"
    }
  }

  # 1x 375GB Local NVMe SSD for stateless game storage (high IOPS)
  scratch_disk {
    interface = "NVME"
  }

  # Assign instance to the default VPC and request an ephemeral public IP for direct streaming
  network_interface {
    network = "default"
    access_config {
      # Ephemeral public IP
    }
  }

  # Attach service account with full scope access (permissions controlled granularly via IAM)
  service_account {
    email  = google_service_account.gaming_sa.email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  # VM metadata for startup, shutdown, and helper script execution.
  # sysprep-specialize-script-ps1 runs on first boot before winlogon, which is what lets Autologon
  # be configured without the reboot that nimbus-startup.ps1 would otherwise need.
  metadata = {
    bucket-name                   = var.bucket_name
    nimbus-admin-password         = var.admin_password
    # Lets the startup script publish nimbus/ready, which the CLI polls instead of guessing from an
    # open TCP port. See plans/nimbus-improvement-plan.md §3.5a.
    enable-guest-attributes       = "TRUE"
    sysprep-specialize-script-ps1 = file("${path.module}/../scripts/lifecycle/nimbus-specialize.ps1")
    windows-startup-script-ps1    = file("${path.module}/../scripts/lifecycle/nimbus-startup.ps1")
    windows-shutdown-script-ps1   = file("${path.module}/../scripts/lifecycle/nimbus-shutdown.ps1")
    save-vhdx-script              = file("${path.module}/../scripts/lifecycle/save-vhdx.ps1")
  }
}
