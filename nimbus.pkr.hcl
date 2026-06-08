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

source "googlecompute" "nimbus_base" {
  project_id          = "nimbus-rig"
  source_image_family = "windows-2022"
  zone                = var.zone
  machine_type        = "g2-standard-4"
  on_host_maintenance = "TERMINATE"
  communicator        = "winrm"
  winrm_username      = "Administrator"
  winrm_password      = "NimbusSuperSafePassword2026"
  winrm_use_ssl       = true
  winrm_insecure      = true
  image_name          = "nimbus-base-v1-{{timestamp}}"
  image_family        = "nimbus-base"
  disk_size           = 50
  
  # Ensure WinRM setup has time to finish
  state_timeout       = "15m"

  metadata = {
    windows-startup-script-cmd = "net user Administrator NimbusSuperSafePassword2026 & net user Administrator /active:yes & winrm quickconfig -quiet & winrm set winrm/config/service/auth @{Basic=\"true\"} & winrm set winrm/config/service @{AllowUnencrypted=\"true\"} & netsh advfirewall firewall set rule name=\"Windows Remote Management (HTTP-In)\" new enable=yes"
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

  provisioner "powershell" {
    inline = [
      "Set-ItemProperty -Path 'HKLM:\\SOFTWARE\\Microsoft\\ServerManager' -Name 'DoNotOpenServerManagerAtLogon' -Value 1 -Force",
      "GCESysprep -NoShutdown"
    ]
  }
}
