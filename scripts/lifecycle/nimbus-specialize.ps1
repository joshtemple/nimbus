$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\nimbus-specialize.log" -Append

Write-Host "========================================="
Write-Host "Nimbus Specialize Script Initiated"
Write-Host "Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host "========================================="

# Runs during the Windows specialize pass, which happens on first boot BEFORE winlogon starts.
# Configuring Autologon here means the keys are already in place for the very first interactive
# logon, so the rig boots once instead of twice.
#
# Because ./nimbus.sh stop destroys the instance, every session is a first boot, so this runs every
# session. It does NOT re-run on a plain stop/start, but the registry keys persist on the boot disk,
# so that case is already covered.
#
# nimbus-startup.ps1 asserts AutoAdminLogon is set and aborts if it is not, so a failure here
# surfaces immediately rather than as an unexplained "Sunshine never bound".

$username = "josh_temple032"
$regPath  = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"

try {
    Write-Host "Querying GCP Metadata API for the interactive account password..."
    $password = Invoke-RestMethod -Uri "http://metadata.google.internal/computeMetadata/v1/instance/attributes/nimbus-admin-password" `
        -Headers @{"Metadata-Flavor" = "Google"} -UseBasicParsing

    if ([string]::IsNullOrWhiteSpace($password)) {
        throw "nimbus-admin-password metadata key is empty or absent."
    }

    $secPassword = ConvertTo-SecureString $password -AsPlainText -Force

    if (!(Get-LocalUser -Name $username -ErrorAction SilentlyContinue)) {
        Write-Host "Local user $username not found. Creating local account..."
        New-LocalUser -Name $username -Password $secPassword -FullName "Josh Temple" -Description "Primary Gaming User" -PasswordNeverExpires -UserMayNotChangePassword
        Add-LocalGroupMember -Group "Administrators" -Member $username
        Write-Host "Created local user $username with Administrator privileges."
    } else {
        Write-Host "Local user $username already exists. Resetting password to the current credential."
        Get-LocalUser -Name $username | Set-LocalUser -Password $secPassword
    }

    Set-ItemProperty -Path $regPath -Name "AutoAdminLogon"   -Value "1"       -Force
    Set-ItemProperty -Path $regPath -Name "DefaultUserName"  -Value $username -Force
    Set-ItemProperty -Path $regPath -Name "DefaultPassword"  -Value $password -Force
    Set-ItemProperty -Path $regPath -Name "DefaultDomainName" -Value "."      -Force

    Write-Host "Windows Autologon configured for $username during specialize. No reboot required."
} catch {
    # Do not rethrow. A failure here must not abort the specialize pass, or the instance may never
    # finish provisioning and the serial console becomes the only diagnostic. nimbus-startup.ps1
    # asserts on AutoAdminLogon and will stop with a pointer to this log.
    Write-Warning "Specialize-time Autologon configuration FAILED: $($_.Exception.Message)"
}

Write-Host "========================================="
Write-Host "Nimbus Specialize Script Completed"
Write-Host "========================================="
Stop-Transcript
