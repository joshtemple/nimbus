# Project Nimbus: Ephemeral Cloud Gaming Workstation on GCP

Project Nimbus is a production-grade Infrastructure-as-Code (IaC) setup for a high-performance, stateless Windows Server 2022 cloud gaming workstation on Google Cloud Platform (GCP). It is designed to minimize resting storage costs to **~$5/month** while delivering an exceptional **120Hz ProMotion AV1 streaming experience** to Apple Silicon Macs.

---

## 📂 Project Architecture & Directory Layout

To maintain a clean and modular workspace, the repository is organized as follows:

```text
nimbus/
├── nimbus.pkr.hcl          # Packer Golden Image baking pipeline HCL
├── providers.tf            # Terraform backend & provider setup
├── variables.tf            # Terraform environment variables
├── nimbus.tf               # Terraform compute & networking declarations
├── outputs.tf              # Terraform deployment output keys
├── nimbus.sh               # Local UNIX CLI shell controller (start/stop/tunnel)
├── nimbus-startup.ps1      # VM boot script (RAID-0 pool, VHDX hydration, saves restore)
├── nimbus-shutdown.ps1     # VM shutdown script (process flush, saves GCS sync, dismount)
├── save-vhdx.ps1           # VM manual utility to persist new game installs to GCS
├── SPEC.md                 # Original architecture specification document
└── scripts/                # Provisioner scripts executed during Packer bake
    ├── install-nvidia-grid.ps1     # Silent GRID/vWS GPU driver automated install
    ├── install-choco-packages.ps1  # Installs Chocolatey, Steam, Sunshine, Ludusavi
    └── install-virtual-display.ps1 # Setup for signed Virtual Display Driver (120Hz)
```

---

## ⚡ Technical Highlights

### 🚀 Decoupled Stateless Gaming
Standard cloud gaming VM storage is expensive (~$30–$50/month). Project Nimbus decouples game data into a **Standard GCS bucket (`gs://nimbus-rig-data`)**, resting at **~$5/month**.
*   **Immutable Data**: Games are stored in a virtual disk (`steam-library.vhdx`). It is hydrated at multi-gigabit speeds on boot, and is *never* uploaded on standard shutdowns. Egress cost: **$0.00**.
*   **Mutable Data**: Save games are automatically backed up using **Ludusavi** to a lightweight ZIP (`saves.zip`) on shutdown.

### 🏎️ High-IOPS RAID 0 Ephemeral Array
The boot script dynamically detects GCP's dual 375GB local NVMe SSDs, stripes them into a **RAID 0 storage pool**, and formats them with a **64KB allocation unit size** to maximize Steam read/write I/O and fully saturate GCP's network interface during game hydration.

### 📺 120Hz Apple Silicon Native Streaming
Sunshine on the host streams native AV1 video directly to Moonlight on your Mac, utilizing:
*   An indirect Virtual Display Driver pre-seeded with native MacBook Pro liquid retina pixel configurations (`3024x1964` and `3456x2234` at **120Hz**).
*   Dual hardware 8th-Gen NVENC AV1 encoders on the GCP **NVIDIA L4 GPU**.

---

## 🛠️ CLI Quick Start

Use the custom local CLI script `nimbus.sh` to manage your gaming lifecycle from your Mac:

```bash
# 1. Boot up your Spot instance and get your public streaming IP
./nimbus.sh start

# 2. Open a secure SSH tunnel to manage your Sunshine parameters
./nimbus.sh tunnel

# 3. View active rig statistics
./nimbus.sh status

# 4. Shut down the VM (automatically triggers the Ludusavi GCS backup)
./nimbus.sh stop
```

---

## 📝 Deployment Flow

### Phase 1: GCS Bootstrapping
```bash
# Create the Terraform Remote State bucket (with versioning)
gcloud storage buckets create gs://nimbus-rig-tfstate --project=nimbus-rig --location=us-east4
gcloud storage buckets update gs://nimbus-rig-tfstate --versioning

# Create the Game Data & Saves bucket (without versioning)
gcloud storage buckets create gs://nimbus-rig-data --project=nimbus-rig --location=us-east4
```

### Phase 2: Packer Golden Image Bake
```bash
# Initialize Packer plugins and build the Windows machine image
packer init nimbus.pkr.hcl
packer build nimbus.pkr.hcl
```

### Phase 3: Terraform Deploy
```bash
# Initialize remote state and launch the Spot compute architecture
terraform init
terraform apply
```
