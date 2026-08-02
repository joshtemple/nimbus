$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\finalize-image.log" -Append

# Final provisioner. Suppresses Server Manager at logon and generalises the image.
#
# NOTE: WinRM hardening deliberately does NOT happen here. Packer drives the build over WinRM, and
# `winrm set winrm/config/service/auth @{Basic="false"}` severs that session the instant it applies --
# the build dies mid-script with "Couldn't create shell: 401 - invalid content type", regardless of
# whether sysprep follows in the same provisioner. Two bakes were lost proving this.
#
# The hardening now runs on the gaming VM instead, in nimbus-startup.ps1. That is a fine place for it:
# GCP's firewall already denies 5985 outright and restricts 5986 to the IAP range, so the OS-level
# setting is defence in depth rather than the primary control.

Write-Host "Suppressing Server Manager at logon..."
Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\ServerManager' -Name 'DoNotOpenServerManagerAtLogon' -Value 1 -Force

Write-Host "Running GCESysprep to generalise the image..."
Stop-Transcript

GCESysprep -NoShutdown
