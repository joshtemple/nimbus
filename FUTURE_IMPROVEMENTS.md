# Project Nimbus Future Improvements: Automated Windows Autologon

This document details the architectural plan to implement secure, passwordless **Windows Autologon** for the Nimbus Cloud Gaming Rig. While keyboard and mouse controls work fine by bypassing RDP blocks, executing Autologon directly on boot creates a truly console-like, frictionless cloud gaming experience.

---

## 1. Architectural Concept

For an ephemeral, stateless rig, manually logging into Windows via RDP or custom clipboard shortcuts on every session is tedious. Automating the login process has two major benefits:
1. **Zero-Password Boot**: The moment the VM boots, Windows logs into the active console session. Moonlight connects directly to the desktop with no lock screen interruption.
2. **Consistent Save Game Paths**: Game saves are restored to a static user directory (e.g. `C:\Users\nimbus\`), preventing Ludusavi save path conflicts across session regenerations when GCP generates randomized user accounts.

---

## 2. Implementation Script

To enable Autologon programmatically, add the following block directly to the end of the guest OS startup script [`nimbus-startup.ps1`](./scripts/lifecycle/nimbus-startup.ps1):

```powershell
# =====================================================================
# FUTURE IMPROVEMENT: Windows Autologon Automation
# =====================================================================
Write-Host "Configuring Windows Autologon..."

$username = "nimbus"
$password = "NimbusSuperSafePassword2026"
$secPassword = ConvertTo-SecureString $password -AsPlainText -Force

# 1. Create the static gaming local account if missing
if (!(Get-LocalUser -Name $username -ErrorAction SilentlyContinue)) {
    New-LocalUser -Name $username -Password $secPassword -FullName "Nimbus Gamer" -Description "Static Gaming Session User" -PasswordNeverExpires $true -UserMayNotChangePassword $true
    Add-LocalGroupMember -Group "Administrators" -Member $username
    Write-Host "Created static gamer account '$username' with Administrator privileges."
}

# 2. Update Registry key configurations for Winlogon
$regPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"

# AutoAdminLogon must be set to "1"
Set-ItemProperty -Path $regPath -Name "AutoAdminLogon" -Value "1" -Force
# DefaultUserName sets the active login user
Set-ItemProperty -Path $regPath -Name "DefaultUserName" -Value $username -Force
# DefaultPassword is required to prevent immediate disabling of autologon
Set-ItemProperty -Path $regPath -Name "DefaultPassword" -Value $password -Force
# DefaultDomainName uses local database loopback
Set-ItemProperty -Path $regPath -Name "DefaultDomainName" -Value "." -Force

Write-Host "Windows Autologon configured successfully for '$username'."
```

---

## 3. Security Considerations

> [!WARNING]
> Storing the password in plaintext in the Windows Registry is a potential security risk in shared or enterprise settings. However, for a isolated, short-lived cloud gaming Spot rig behind GCP VPC firewalls, this risk is negligible and represents the ideal usability/security trade-off.
