$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\nimbus-shutdown.log" -Append

Write-Host "========================================="
Write-Host "Nimbus Shutdown Script Initiated"
Write-Host "Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host "========================================="

# 1. Ensure Cloud SDK binaries are in PATH
$env:Path += ";C:\Program Files (x86)\Google\Cloud SDK\google-cloud-sdk\bin;C:\Program Files\Google\Cloud SDK\google-cloud-sdk\bin"

# 1.1. Bypass bucket compatibility check to allow fast parallel composite uploads without requiring bucket GET permissions
Write-Host "Configuring gcloud storage to bypass bucket metadata checks for parallel composite uploads..."
gcloud config set storage/parallel_composite_upload_compatibility_check False
gcloud config set storage/parallel_composite_upload_enabled True

# 2. Retrieve GCS Bucket Name from GCP Metadata API
$metadataUrl = "http://metadata.google.internal/computeMetadata/v1/instance/attributes/bucket-name"
$headers = @{"Metadata-Flavor" = "Google"}
Write-Host "Querying GCP Metadata API for GCS bucket name..."
$BucketName = Invoke-RestMethod -Uri $metadataUrl -Headers $headers -UseBasicParsing
Write-Host "Nimbus GCS Bucket Name: $BucketName"

# 3. Terminate Steam, Games, and Sunshine to Flush File Locks
Write-Host "Forcefully terminating Steam and game processes to flush active file handles..."
Stop-Process -Name "steam" -Force -ErrorAction SilentlyContinue
Stop-Process -Name "ludusavi" -Force -ErrorAction SilentlyContinue
Stop-ScheduledTask -TaskName "SunshineInteractive" -ErrorAction SilentlyContinue
Stop-Process -Name "sunshine" -Force -ErrorAction SilentlyContinue

# Quiesce the periodic pairing sync so it cannot race the authoritative shutdown upload below
foreach ($t in @("SunshineStateSync", "NimbusSaveSync")) {
    Disable-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue | Out-Null
    Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
}

# Wait for the killed processes to actually exit rather than sleeping a flat 5s, which is pure
# cost on the ~30s preemption path.
$settle = 20
while ($settle -gt 0 -and (Get-Process -Name "steam","sunshine","ludusavi" -ErrorAction SilentlyContinue)) {
    Start-Sleep -Milliseconds 250
    $settle--
}

# 4. Perform Game Save Backup via Ludusavi
# Saves go FIRST. On the Spot preemption path the whole script has ~30s, and saves are the only
# state here without a periodic sync -- NimbusSaveSync covers them only to a 5-minute granularity,
# whereas SunshineStateSync has already persisted pairing within the last 60s. Spending the scarce
# window re-uploading pairing state ahead of saves inverted the risk.
$localSavesDir = "C:\temp\saves"
$localSavesZip = "C:\temp\saves.zip"

Write-Host "Cleaning up local backup directories..."
if (Test-Path $localSavesDir) { Remove-Item -Recurse -Force $localSavesDir }
New-Item -ItemType Directory -Path $localSavesDir -Force

Write-Host "Executing Ludusavi backup CLI..."
ludusavi backup --path $localSavesDir --force

# Check if Ludusavi successfully backed up any saves (the directory should contain files)
$backupFiles = Get-ChildItem -Path $localSavesDir -Recurse
if ($backupFiles.Count -gt 0) {
    Write-Host "Compressing game saves into saves.zip..."
    if (Test-Path $localSavesZip) { Remove-Item -Force $localSavesZip }
    Compress-Archive -Path "$localSavesDir\*" -DestinationPath $localSavesZip -CompressionLevel Fastest -Force

    Write-Host "Uploading saves.zip to GCS (gs://$BucketName/saves.zip)..."
    gcloud storage cp $localSavesZip "gs://$BucketName/saves.zip"
    Write-Host "Saves backup completed and uploaded successfully."
} else {
    Write-Host "No local game saves were detected or backed up by Ludusavi. Skipping zip upload."
}

# 5. Backup Sunshine identity and pairing state
# Runs after the saves: SunshineStateSync has already pushed this within the last 60 seconds, so on
# a truncated shutdown it is the more expendable of the two. On a graceful stop there is ample time
# for both. sunshine_state.json carries the server uniqueid Moonlight keys its host entry on plus
# the certificates of every paired client, so it still matters -- just less urgently.
$sunshineConfigDir = "C:\Program Files\Sunshine\config"
$sunshineStateFile = "$sunshineConfigDir\sunshine_state.json"
$localSunshineZip = "C:\temp\sunshine-config.zip"

if (Test-Path $sunshineConfigDir) {
    try {
        if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force | Out-Null }
        if (Test-Path $localSunshineZip) { Remove-Item -Force $localSunshineZip }

        if (!(Test-Path $sunshineStateFile)) {
            Write-Warning "sunshine_state.json is absent. No Moonlight pairing exists to persist for the next session."
        }

        $pathsToCompress = @()
        foreach ($candidate in @($sunshineStateFile, "$sunshineConfigDir\apps.json", "$sunshineConfigDir\sunshine.conf", "$sunshineConfigDir\credentials")) {
            if (Test-Path $candidate) { $pathsToCompress += $candidate }
        }

        if ($pathsToCompress.Count -gt 0) {
            Compress-Archive -Path $pathsToCompress -DestinationPath $localSunshineZip -CompressionLevel Fastest -Force

            Write-Host "Uploading sunshine-config.zip to GCS (gs://$BucketName/sunshine-config.zip)..."
            gcloud storage cp $localSunshineZip "gs://$BucketName/sunshine-config.zip"
            Remove-Item -Path $localSunshineZip -Force -ErrorAction SilentlyContinue
            Write-Host "Sunshine configuration backup completed successfully."
        } else {
            Write-Warning "Sunshine configuration directory is empty. Nothing to back up."
        }
    } catch {
        Write-Warning "Sunshine configuration backup failed: $($_.Exception.Message)"
    }
} else {
    Write-Warning "Sunshine configuration directory not found at $sunshineConfigDir. Skipping backup."
}

# 5b. Persist the Steam session so the next rig does not need a fresh login + 2FA.
#
# The VHDX carries game binaries on E:, but Steam's authorisation lives on the ephemeral C: drive,
# so every destroy/recreate otherwise lands on the login page with an emailed Steam Guard code.
# The ssfn* files are the machine-authorisation tokens and loginusers.vdf records the remembered
# account; together they are what let Steam skip the second factor.
#
# These are credential-equivalent. They are only ever written to the private nimbus bucket
# (uniform bucket-level access, public access prevention enforced, readable by the project and the
# gaming service account). Treat losing that bucket as losing the Steam session.
$steamRoot = "C:\Program Files (x86)\Steam"
$localSteamZip = "C:\temp\steam-auth.zip"

if (Test-Path $steamRoot) {
    try {
        if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force | Out-Null }
        if (Test-Path $localSteamZip) { Remove-Item -Force $localSteamZip }

        $steamPaths = @()
        $steamPaths += @(Get-ChildItem -Path $steamRoot -Filter "ssfn*" -File -ErrorAction SilentlyContinue |
            ForEach-Object { $_.FullName })
        foreach ($candidate in @("$steamRoot\config\loginusers.vdf", "$steamRoot\config\config.vdf")) {
            if (Test-Path $candidate) { $steamPaths += $candidate }
        }

        if ($steamPaths.Count -gt 0) {
            # Stage into a mirror of Steam's layout: Compress-Archive given a list of file paths
            # flattens them, which restored loginusers.vdf to Steam\ instead of Steam\config\.
            $stage = "C:\temp\steam-auth-stage"
            if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
            New-Item -ItemType Directory -Path "$stage\config" -Force | Out-Null
            foreach ($p in $steamPaths) {
                if ($p -like "*\config\*") { Copy-Item $p "$stage\config\" -Force }
                else { Copy-Item $p "$stage\" -Force }
            }
            Compress-Archive -Path "$stage\*" -DestinationPath $localSteamZip -CompressionLevel Fastest -Force
            Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
            Write-Host "Uploading steam-auth.zip to GCS (gs://$BucketName/steam-auth.zip)..."
            gcloud storage cp $localSteamZip "gs://$BucketName/steam-auth.zip"
            if ($LASTEXITCODE -eq 0) {
                Write-Host "Steam session backup completed successfully."
            } else {
                Write-Warning "Steam session upload failed with exit code $LASTEXITCODE."
            }
            Remove-Item -Path $localSteamZip -Force -ErrorAction SilentlyContinue
        } else {
            Write-Warning "No Steam authorisation files found. The next rig will need a fresh login."
        }
    } catch {
        Write-Warning "Steam session backup failed: $($_.Exception.Message)"
    }
}

# 6. Dismount the Game VHDX to Maintain Disk Integrity
$vhdxPath = "D:\nimbus\steam-library.vhdx"
if (Test-Path $vhdxPath) {
    Write-Host "Dismounting VHDX disk image to prevent filesystem corruption..."
    Dismount-DiskImage -ImagePath $vhdxPath -ErrorAction SilentlyContinue
    Write-Host "VHDX disk image dismounted successfully."
}

Write-Host "========================================="
Write-Host "Nimbus Shutdown Script Completed Successfully"
Write-Host "========================================="
Stop-Transcript
