$ErrorActionPreference = 'Stop'
try {
    if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force | Out-Null }
    Start-Transcript -Path "C:\temp\save-vhdx.log" -Append
} catch {
    Write-Warning "Could not start transcript logging: $_"
}

Write-Host "========================================="
Write-Host "Nimbus Manual Game VHDX Save Utility"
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

# 3. Stop Steam & Sunshine
Write-Host "Terminating Steam to release file handles..."
Stop-Process -Name "steam" -Force -ErrorAction SilentlyContinue
Stop-Process -Name "ludusavi" -Force -ErrorAction SilentlyContinue
# Sunshine runs as the SunshineInteractive scheduled task, not a service -- nimbus-startup.ps1
# explicitly disables SunshineService. Targeting a service here silently did nothing, so Sunshine
# was never actually quiesced before the dismount below.
Stop-ScheduledTask -TaskName "SunshineInteractive" -ErrorAction SilentlyContinue
Stop-Process -Name "sunshine" -Force -ErrorAction SilentlyContinue

Write-Host "Forcefully terminating any active game or library processes on drive E:\ to release active file locks..."
Get-Process | Where-Object { $_.Path -like "E:\*" } | Stop-Process -Force -ErrorAction SilentlyContinue

Write-Host "Waiting 5 seconds for filesystem locks to clear..."
Start-Sleep -Seconds 5

# 4. Dismount the VHDX
$vhdxPath = "D:\nimbus\steam-library.vhdx"
if (Test-Path $vhdxPath) {
    Write-Host "Dismounting VHDX disk image..."
    Dismount-DiskImage -ImagePath $vhdxPath
    Write-Host "VHDX disk image dismounted."
} else {
    Write-Error "Could not find VHDX at $vhdxPath!"
    throw "VHDX not found."
}

# 5. Upload VHDX to GCS
$gcsVhdxPath = "gs://$BucketName/steam-library.vhdx"
Write-Host "Uploading steam-library.vhdx to GCS bucket ($gcsVhdxPath)..."
Write-Host "Note: This upload may take several minutes depending on the file size."
# gcloud storage handles parallel/multi-threaded copy automatically for peak performance
gcloud storage cp $vhdxPath $gcsVhdxPath

# 6. Re-mount the VHDX so gaming can continue
Write-Host "Re-mounting VHDX disk image..."
$mountResult = Mount-DiskImage -ImagePath $vhdxPath -PassThru
$diskImage = Get-DiskImage -ImagePath $vhdxPath | Get-Disk
$partition = $diskImage | Get-Partition | Where-Object { $_.DriveLetter -ne $null }

if ($null -eq $partition) {
    Write-Host "Assigning drive letter E: to the mounted VHDX..."
    $diskImage | Get-Partition | Where-Object { $_.PartitionNumber -ne $null } | Select-Object -First 1 | Set-Partition -NewDriveLetter E
    Write-Host "Mounted VHDX drive letter forced to E:."
} else {
    Write-Host "VHDX mounted successfully at drive letter $($partition.DriveLetter):"
}

# 7. Restart Sunshine
Write-Host "Restarting the interactive Sunshine task..."
Start-ScheduledTask -TaskName "SunshineInteractive" -ErrorAction SilentlyContinue

Write-Host "========================================="
Write-Host "Game VHDX Persistent Save Utility Finished"
Write-Host "========================================="
try { Stop-Transcript } catch {}
