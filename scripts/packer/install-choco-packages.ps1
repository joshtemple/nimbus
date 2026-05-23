$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\install-choco-packages.log" -Append

Write-Host "Installing Chocolatey..."
Set-ExecutionPolicy Bypass -Scope Process -Force
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
Invoke-Expression ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))

# Force reload PATH environment variable so choco command is recognized immediately
$env:Path = [System.Environment]::GetEnvironmentVariable("Path","Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path","User")

Write-Host "Verifying Chocolatey installation..."
choco --version

Write-Host "Installing Steam, Sunshine, and Ludusavi via Chocolatey..."
choco install steam -y --no-progress
choco install sunshine -y --no-progress
choco install ludusavi -y --no-progress

Write-Host "Chocolatey packages installed successfully."
Stop-Transcript
