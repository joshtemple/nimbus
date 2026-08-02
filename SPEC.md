Project Nimbus: Ephemeral Cloud Gaming Workstation

1. Executive Summary

Project Nimbus is an infrastructure-as-code (IaC) architecture for a high-performance, stateless Windows gaming virtual machine on Google Cloud Platform (GCP). Designed for occasional use (e.g., 1-3 times a month), it optimizes for the absolute lowest resting cost (~$5/month) while eliminating the long boot-time delays traditionally associated with hydrating ephemeral storage from object storage.

This is achieved by decoupling immutable data (game binaries bundled in a .vhdx) from mutable state (save files via Ludusavi), and leveraging GCP's internal network backbone to parallel-download the binaries to a local NVMe SSD. (Measured 2026-08-02: ~178 MB/s achieved against a ~345 MB/s disk write ceiling. The 700 MB/s figure previously claimed here was never measured.) The system streams natively to a Mac using AV1 encoding via Moonlight and Sunshine.

2. Day 0 Initialization (Manual Bootstrapping)

Before executing Terraform or Packer, the GCP environment requires the following manual setup:

Create GCP Project: Create a new project (e.g., nimbus-rig) and enable a billing account (GPUs cannot be provisioned on free-tier projects).

Request GPU Quota: Navigate to IAM & Admin -> Quotas. Filter by "L4 GPUs" in us-east4 and request an increase from 0 to 1.

Enable APIs: Run the following via gcloud CLI or the console:

gcloud services enable compute.googleapis.com
gcloud services enable storage.googleapis.com
gcloud services enable iam.googleapis.com

Bootstrap GCS Buckets: The Terraform remote state and the ephemeral gaming data will reside in two separate GCS buckets to maximize speed and efficiency:
1. `nimbus-rig-tfstate` (with versioning enabled, for Terraform remote state security).
2. `nimbus-rig-data` (with versioning disabled, for game binaries and saves, allowing safe parallel composite uploads).

gcloud storage buckets create gs://nimbus-rig-tfstate --project=nimbus-rig --location=us-east4
gcloud storage buckets update gs://nimbus-rig-tfstate --versioning

gcloud storage buckets create gs://nimbus-rig-data --project=nimbus-rig --location=us-east4

3. Architecture & Components

Operating System: Windows Server 2022 (Required to maintain Spot instance economics without requiring Sole Tenant nodes).

Compute: g2-standard-4 (4 vCPU, 16GB RAM) running as a Spot Instance to minimize hourly costs.

Accelerator: 1x NVIDIA L4 GPU (24GB VRAM) running NVIDIA vGPU (GRID) drivers. The L4 provides dual 8th-gen NVENC encoders with AV1 support.

Ephemeral Storage: 1x 375GB Local NVMe SSD. Physically attached to the host and destroyed on shutdown, formatted with a 64KB cluster size. NOTE: g2-standard-4 supports exactly one local SSD -- earlier revisions describing a 2-disk RAID 0 array were incorrect and the striping code could never execute.

Object Storage: A single-region Google Cloud Storage (GCS) Standard bucket in us-east4 to ensure unmetered, multi-gigabit hydration to the VM, and secure Terraform remote state storage.

Streaming Protocol: Sunshine (Host) streaming to Moonlight (Client). This supports hardware AV1 decoding on Apple Silicon (M-series), enabling 120Hz ProMotion and HDR support at incredibly low bandwidths.

4. The "Golden Image" Pipeline (HashiCorp Packer)

To prevent downloading runtimes on every boot, the base image is baked using HashiCorp Packer via the packer-plugin-googlecompute builder. The Packer template automates the creation of a temporary VM, configures it, and saves the final output as a Custom Machine Image natively within GCP's Compute Engine global image repository under the family name `nimbus-base`.

The automated baking sequence executes the following provisioners:

Source: Boots a vanilla Google Windows Server 2022 image on a temporary VM.

Drivers (PowerShell): Downloads and installs the NVIDIA vGPU (GRID) drivers specific to the L4 accelerator using Google's official install_gpu_driver.ps1.

Software (Chocolatey): Installs the Steam Client, Sunshine (for AV1 streaming), and Ludusavi (for save management).

Virtual Display: Installs a Virtual Display Driver (by itsmikethetech) to emulate a high-refresh-rate headless monitor matching the client Mac's native resolution.

Sysprep & Capture: Runs GCESysprep to generalize the OS, shuts down the temporary VM, captures the disk into the global image registry, and destroys the temporary resources.

5. Infrastructure as Code (Terraform)

This Terraform configuration provisions a dedicated service account, opens necessary firewall ports, and deploys the Spot VM template referencing the Packer-built image. The bucket is managed outside of Terraform to act as the state backend.

```hcl
terraform {
  backend "gcs" {
    bucket = "nimbus-rig-tfstate"
    prefix = "terraform/state"
  }
}

provider "google" {
  project = "nimbus-rig"
  region  = "us-east4"
  zone    = "us-east4-a"
}

# 1. Dedicated Service Account
resource "google_service_account" "gaming_sa" {
  account_id   = "nimbus-gaming-sa"
  display_name = "Nimbus Cloud Gaming SA"
}

resource "google_storage_bucket_iam_member" "sa_storage_admin" {
  bucket = "nimbus-rig-data"
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.gaming_sa.email}"
}

# 2. Firewall Rules for Sunshine/Moonlight
resource "google_compute_firewall" "sunshine_firewall" {
  name    = "allow-sunshine-moonlight"
  network = "default"
  
  allow {
    protocol = "tcp"
    ports    = ["47984", "47989", "48010", "3389", "5985", "5986"] # Included RDP/WinRM for debugging
  }
  
  allow {
    protocol = "udp"
    ports    = ["47998", "47999", "48000", "48002", "48010"]
  }
  
  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["nimbus-stream"]
}

# 3. The Ephemeral Gaming VM
resource "google_compute_instance" "gaming_vm" {
  name         = "nimbus-spot-rig"
  machine_type = "g2-standard-4"
  zone         = "us-east4-a"
  tags         = ["nimbus-stream"]

  scheduling {
    provisioning_model          = "SPOT"
    preemptible                 = true
    automatic_restart           = false
    instance_termination_action = "STOP"
  }

  guest_accelerator {
    type  = "nvidia-l4"
    count = 1
  }

  boot_disk {
    initialize_params {
      image = "projects/nimbus-rig/global/images/family/nimbus-base" # From Packer
      size  = 50
      type  = "pd-balanced"
    }
  }

  # 1x 375GB Local NVMe SSD for Ephemeral Game Storage
  scratch_disk { interface = "NVME" }
  scratch_disk { interface = "NVME" }

  network_interface {
    network = "default"
    access_config {} # Ephemeral Public IP for Moonlight connection
  }

  service_account {
    email  = google_service_account.gaming_sa.email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  metadata = {
    bucket-name                   = "nimbus-rig-data"
    windows-startup-script-ps1    = file("nimbus-startup.ps1")
    windows-shutdown-script-ps1   = file("nimbus-shutdown.ps1")
  }
}
```

6. State Management & Lifecycle Scripts

Because GCP Spot instances can be preempted with a 30-second warning, relying on Steam Cloud for saves is dangerous. Furthermore, many games do not support Steam Cloud. Ludusavi is used to guarantee all local saves are backed up instantly on shutdown. The lifecycle scripts are heavily guarded with robust error handling and telemetry.

7. Cost Profile

This section previously claimed "egress costs are functionally zero". That is true only of GCS->VM
reads within a region. It ignored the actual product: Moonlight video leaving GCP is internet egress
at ~$0.12/GB, which at 50 Mbps is ~$2.70/hour -- roughly 6x the compute cost and the single largest
line item. See the Cost section of README.md.

Compute (Spot g2-standard-4): ~$0.62 / hour
Windows Server License: ~$0.16 / hour
Total Runtime Cost: ~$0.78 / hour
Resting Storage (18.35 GiB GCS Standard, measured): ~$0.37 / month; golden image <$1 / month