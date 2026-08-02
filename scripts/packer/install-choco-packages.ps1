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

Write-Host "Installing Steam and Ludusavi via Chocolatey..."
choco install steam -y --no-progress
choco install ludusavi -y --no-progress

# Pre-warm Steam.
#
# Chocolatey only drops the bootstrapper. Until Steam actually runs it neither self-updates nor
# unpacks its redistributables -- including the Steam Streaming Speakers/Microphone virtual audio
# drivers that nimbus-startup.ps1 expects at
# C:\Program Files (x86)\Common Files\Steam\drivers\Windows10\x64\.
# Without this the rig boots with no virtual audio endpoints and streams silently, and every
# session also pays 30-60s of first-run updating.
Write-Host "Pre-warming Steam so it self-updates and unpacks its redistributables..."
$steamExe = "C:\Program Files (x86)\Steam\steam.exe"
if (Test-Path $steamExe) {
    Start-Process -FilePath $steamExe -ArgumentList "-silent","-noreactlogin" -PassThru | Out-Null

    # Steam's updater is asynchronous with no exit signal; wait for the artefact we actually need.
    $speakersInf = "C:\Program Files (x86)\Common Files\Steam\drivers\Windows10\x64\SteamStreamingSpeakers.inf"
    $deadline = (Get-Date).AddMinutes(10)
    while ((Get-Date) -lt $deadline -and !(Test-Path $speakersInf)) {
        Start-Sleep -Seconds 10
    }

    if (Test-Path $speakersInf) {
        Write-Host "Steam streaming drivers unpacked."
    } else {
        Write-Warning "Steam streaming drivers still absent after 10 minutes. Streaming audio may not work."
        Write-Warning "Check C:\Program Files (x86)\Common Files\Steam\drivers\ on the baked image."
    }

    Write-Host "Shutting Steam down cleanly before sysprep..."
    Start-Process -FilePath $steamExe -ArgumentList "-shutdown" -Wait -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 15
    Stop-Process -Name "steam","steamwebhelper" -Force -ErrorAction SilentlyContinue
} else {
    Write-Warning "steam.exe not found at $steamExe; skipping pre-warm."
}

Write-Host "Chocolatey packages installed successfully."
Stop-Transcript
