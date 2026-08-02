packer {
  required_plugins {
    googlecompute = {
      version = ">= 1.1.4"
      source  = "github.com/hashicorp/googlecompute"
    }
  }
}

variable "zone" {
  type    = string
  default = "us-east4-a"
}

# Supplied via PKR_VAR_winrm_password. run-packer-auto-zone.sh sources it from the macOS
# keychain (service "nimbus-vm"). No default: a missing password should fail the build
# immediately rather than bake an image with an unknown Administrator credential.
variable "winrm_password" {
  type      = string
  sensitive = true
}

source "googlecompute" "nimbus_base" {
  project_id          = "nimbus-rig"
  source_image_family = "windows-2022"
  zone                = var.zone
  machine_type        = "g2-standard-4"
  on_host_maintenance = "TERMINATE"
  communicator        = "winrm"
  winrm_username      = "Administrator"
  winrm_password      = var.winrm_password
  winrm_use_ssl       = true
  winrm_insecure      = true

  # Tunnel the WinRM bootstrap through Identity-Aware Proxy instead of a public IP. This is what
  # lets the "allow-winrm-ssl-packer" rule (5985+5986 open to 0.0.0.0/0 on every VM in the network)
  # be deleted. The nimbus-stream tag is required so the IAP admin firewall rule matches this
  # temporary build instance.
  use_iap = true
  tags    = ["nimbus-stream"]

  # The bake needs an L4 for the GRID driver install, and on-demand G2 is the single most expensive
  # thing this project does. run-packer-auto-zone.sh already cycles zones on stockout, which is the
  # same failure mode preemption produces.
  preemptible = true

  image_name          = "nimbus-base-v1-{{timestamp}}"
  image_family        = "nimbus-base"
  disk_size           = 50

  # Steam's pre-warm can take several minutes on top of the driver installs.
  state_timeout       = "20m"

  metadata = {
    windows-startup-script-cmd = "net user Administrator ${var.winrm_password} & net user Administrator /active:yes & winrm quickconfig -quiet & winrm set winrm/config/service/auth @{Basic=\"true\"} & winrm set winrm/config/service @{AllowUnencrypted=\"true\"} & netsh advfirewall firewall set rule name=\"Windows Remote Management (HTTP-In)\" new enable=yes"
  }
}

build {
  sources = ["source.googlecompute.nimbus_base"]

  provisioner "powershell" {
    scripts = [
      "./scripts/packer/install-virtual-display.ps1",
      "./scripts/packer/install-nvidia-grid.ps1"
    ]
  }

  provisioner "windows-restart" {
    restart_timeout = "10m"
  }

  provisioner "powershell" {
    scripts = [
      "./scripts/packer/install-choco-packages.ps1",
      "./scripts/packer/install-sunshine.ps1",
      "./scripts/packer/install-tools-audio.ps1"
    ]
  }

  # Static rig configuration lifted out of the per-boot startup script.
  provisioner "powershell" {
    scripts = [
      "./scripts/packer/install-nimbus-base-config.ps1"
    ]
  }

  # Reclaim installer payloads and zero the free space so the captured archive compresses.
  # Worth ~$0.10-0.25/month; rides along with a rebake rather than justifying one.
  provisioner "powershell" {
    scripts = [
      "./scripts/packer/shrink-image.ps1"
    ]
    timeout = "30m"
  }

  # Final provisioner: suppresses Server Manager and runs GCESysprep.
  # WinRM hardening is NOT done here -- see the note in finalize-image.ps1.
  provisioner "powershell" {
    scripts = [
      "./scripts/packer/finalize-image.ps1"
    ]
  }
}
