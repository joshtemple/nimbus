# Project Nimbus: Ephemeral Cloud Gaming Workstation on GCP

Project Nimbus is an Infrastructure-as-Code setup for a stateless Windows Server 2022 cloud gaming
workstation on Google Cloud Platform. The VM is created on demand and destroyed afterwards, so resting
cost is **under $1.50/month** (GCS + the golden image) and you pay for compute only while playing.
It streams **120Hz AV1** to Apple Silicon Macs.

> **The dominant cost is streaming egress, not compute.** See [Cost](#-cost) before you tune anything.

---

## 📂 Project Architecture & Directory Layout

To maintain a clean and modular workspace, the repository is organized as follows:

```text
nimbus/
├── nimbus.sh                       # Local CLI controller (start/stop/status/tunnel/debug)
├── nimbus.pkr.hcl                  # Packer Golden Image baking pipeline HCL
├── CLAUDE.md                       # Agent/contributor guide (AGENTS.md symlinks here)
├── SPEC.md                         # Original architecture specification document
├── terraform/
│   ├── providers.tf                # Terraform backend & provider setup
│   ├── variables.tf                # Terraform environment variables
│   ├── nimbus.tf                   # Terraform compute & networking declarations
│   └── outputs.tf                  # Terraform deployment output keys
├── scripts/
│   ├── nimbus-debug.py             # WinRM diagnostics suite (via ./nimbus.sh debug)
│   ├── lifecycle/                  # Executed ON THE VM, delivered as GCE metadata
│   │   ├── nimbus-startup.ps1      #   Boot script (storage, VHDX hydration, saves restore)
│   │   ├── nimbus-shutdown.ps1     #   Shutdown script (process flush, saves GCS sync)
│   │   └── save-vhdx.ps1           #   Manual utility to persist new game installs to GCS
│   └── packer/                     # Provisioner scripts executed during the Packer bake
│       ├── install-nvidia-grid.ps1      # Silent GRID/vWS GPU driver install
│       ├── install-choco-packages.ps1   # Installs Chocolatey, Steam, Ludusavi
│       ├── install-sunshine.ps1         # Installs the Sunshine streaming host
│       ├── install-tools-audio.ps1      # NirCmd, MultiMonitorTool, audio services
│       ├── install-virtual-display.ps1  # Signed Virtual Display Driver (120Hz)
│       └── run-packer-auto-zone.sh      # Multi-zone bake wrapper for Spot stockouts
└── .agents/skills/                 # Agent skills (.claude/skills symlinks here)
    ├── access-vm/                  #   Remote scripting & Session 0/1 security contexts
    └── debug-vm/                   #   Diagnostics playbook keyed to failing checks
```

---

## ⚡ Technical Highlights

### 🚀 Decoupled Stateless Gaming
Keeping a gaming VM's disk around costs ~$30–$50/month. Nimbus keeps game data in a **Standard GCS
bucket (`gs://nimbus-rig-data`)** instead and destroys the VM between sessions.
*   **Immutable data**: games live in a virtual disk (`steam-library.vhdx`), hydrated on boot and
    uploaded only via the manual `save-vhdx.ps1` helper. Same-region reads are free.
*   **Mutable data**: saves are captured by **Ludusavi**, synced to GCS every 5 minutes during play
    *and* on shutdown — the periodic sync is what survives a Spot preemption, which only grants a
    30-second warning that the shutdown script cannot finish inside.

### 🏎️ Ephemeral Local NVMe
`g2-standard-4` provides **one** 375GB local NVMe SSD, formatted with a 64KB allocation unit.
Measured sequential write: **~345 MB/s**; hydration currently achieves ~178 MB/s.

> Earlier revisions of this document described a 2-disk RAID 0 array. That was never real — the
> machine type supports a single local SSD, and the striping code could not execute.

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
#    Hunts us-east4 only by default. --any-region widens the search but bills
#    cross-region GCS egress on every boot.

# 2. Open a secure IAP tunnel to the Sunshine web UI (https://127.0.0.1:47990)
./nimbus.sh tunnel

# 3. View active rig statistics
./nimbus.sh status

# 4. Shut down the VM (automatically triggers the Ludusavi GCS backup)
./nimbus.sh stop
```

> ⚠️ `stop` stops the VM and then runs `terraform destroy` to eliminate resting boot-disk
> cost. The stop-then-destroy order matters: destroying without stopping first skips the
> guest shutdown script that backs up your saves.

### 🩺 Diagnostics

`./nimbus.sh debug` runs a health suite over WinRM. Every check reports `ok`/`warn`/`fail`
and the **exit code is meaningful**, so it can be scripted:

```bash
./nimbus.sh debug all                  # full suite: connectivity, audio, display, Sunshine
./nimbus.sh debug all --json | jq      # machine-readable results
./nimbus.sh debug check-audio          # stream is silent?
./nimbus.sh debug check-display        # stuck at 1280x800?
./nimbus.sh debug logs startup --tail 100
./nimbus.sh debug logs serial          # works even when WinRM is unreachable
```

If the rig boots but never becomes reachable, start with `logs serial` — every other log
requires WinRM, which requires an account the startup script itself creates.

---

## 💰 Cost

Measured 2026-08-02. List prices — check your billing export before acting on them.

### Resting (VM destroyed)

| Item | Cost |
|---|---|
| GCS `nimbus-rig-data` (18.35 GiB Standard, us-east4) | ~$0.37/mo |
| Golden image (billed on compressed size) | <$1/mo |
| **Total** | **under $1.50/mo** |

Nothing else should exist between sessions. If `gcloud compute disks list` shows anything, something
leaked — see the Packer cleanup note below.

### Per hour of play

| Item | Cost/hr |
|---|---|
| Spot `g2-standard-4` | ~$0.25–0.35 |
| Windows Server licence (billed per vCPU, **no Spot discount**) | $0.16 |
| **Compute subtotal** | **~$0.45** |
| Streaming egress @ 20 Mbps (current) | ~$1.08 |
| Streaming egress @ 60 Mbps | ~$3.24 |

**Egress is the dominant cost — up to ~6× compute.** The single most effective saving available is
capping the bitrate in Moonlight's client settings:

> **Moonlight is set to 20 Mbps** (was 60). AV1 on an L4 holds up well there, and the change cut
> the per-hour cost from $3.69 to $1.53 — more than doubling the play time affordable on a
> $5–10/month budget. This is a client-side setting on the Mac; nothing in this repo enforces it:
>
> ```bash
> defaults write com.moonlight-stream.Moonlight bitrate -int 20000
> ```
>
> If the picture is visibly soft in a fast-moving game, step up to 25–30 Mbps and re-check the cost
> table above — every 10 Mbps is roughly $0.54/hour.

Because the licence is per-vCPU, `g2-standard-8` doubles it to $0.32/hr on top of the larger machine.

### Guardrails in place

- **Idle watchdog** (`NimbusIdleWatchdog` on the VM) shuts the rig down after ~20 minutes with no
  Moonlight client connected, with a 25-minute grace from boot. This is the real control — a
  forgotten VM overnight otherwise costs more than a year of resting spend.
- **Budget alert**: $30/month with notifications at 50/90/100%. Alerts only; GCP budgets cannot cap.
- **Cross-region opt-in**: `./nimbus.sh start` hunts `us-east4` only unless given `--any-region`,
  because hydrating from another region bills egress on every boot.
- **Packer disk cleanup**: `run-packer-auto-zone.sh` sweeps the temp disks Packer leaks when a build
  aborts on a Spot stockout. Eight of these once accumulated to ~$16/month.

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
# Run from the repo root: the template references ./scripts/packer/*
packer init nimbus.pkr.hcl
packer build nimbus.pkr.hcl

# Or hunt across zones automatically when G2/L4 Spot capacity is short
./scripts/packer/run-packer-auto-zone.sh
```

### Phase 3: Terraform Deploy
```bash
# Terraform must run from terraform/ -- running it from the repo root
# initializes a second, incorrect backend.
cd terraform
terraform init
terraform apply
```
