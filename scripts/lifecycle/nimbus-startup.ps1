$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\nimbus-startup.log" -Append

Write-Host "========================================="
Write-Host "Nimbus Startup Script Initiated"
Write-Host "Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host "========================================="

# 1. Ensure Cloud SDK binaries are in PATH
$env:Path += ";C:\Program Files (x86)\Google\Cloud SDK\google-cloud-sdk\bin;C:\Program Files\Google\Cloud SDK\google-cloud-sdk\bin"

# 2. Retrieve GCS Bucket Name from GCP Metadata API
$metadataUrl = "http://metadata.google.internal/computeMetadata/v1/instance/attributes/bucket-name"
$headers = @{"Metadata-Flavor" = "Google"}
Write-Host "Querying GCP Metadata API for GCS bucket name..."
$BucketName = Invoke-RestMethod -Uri $metadataUrl -Headers $headers -UseBasicParsing
Write-Host "Nimbus GCS Bucket Name: $BucketName"

# 3. RAID 0 Striping of 2x Local NVMe SSDs
if (Test-Path "D:") {
    Write-Host "Drive D: already exists. Skipping RAID 0 storage pool initialization."
} else {
    Write-Host "Scanning for raw uninitialized NVMe disks..."
    $PhysicalDisks = Get-PhysicalDisk -CanPool $true | Where-Object { $_.BusType -eq 'NVMe' }
    Write-Host "Found $($PhysicalDisks.Count) raw NVMe disks."

    if ($PhysicalDisks.Count -ge 2) {
        Write-Host "Creating Storage Pool 'NimbusStoragePool' with physical NVMe disks..."
        New-StoragePool -FriendlyName "NimbusStoragePool" -StorageSubsystemFriendlyName "Windows Storage*" -PhysicalDisks $PhysicalDisks

        Write-Host "Creating Virtual Disk 'NimbusVirtualDisk' (Simple/Striped resiliency)..."
        New-VirtualDisk -StoragePoolFriendlyName "NimbusStoragePool" -FriendlyName "NimbusVirtualDisk" -ResiliencySettingName Simple -NumberOfColumns 2 -UseMaximumSize

        Write-Host "Formatting striped volume at D: with 64KB Allocation Unit Size for peak I/O..."
        Initialize-Disk -VirtualDisk (Get-VirtualDisk -FriendlyName "NimbusVirtualDisk") -PartitionStyle GPT -PassThru |
            New-Partition -DriveLetter D -UseMaximumSize |
            Format-Volume -FileSystem NTFS -AllocationUnitSize 65536 -NewFileSystemLabel "SteamLibrary" -Confirm:$false
        
        Write-Host "RAID 0 storage pool initialized successfully at D:."
    } else {
        Write-Warning "Fewer than 2 raw NVMe disks found. Attempting to fall back to a single raw disk..."
        $RawDisk = Get-Disk | Where-Object { $_.PartitionStyle -eq 'Raw' } | Select-Object -First 1
        if ($null -ne $RawDisk) {
            Initialize-Disk -Number $RawDisk.Number -PartitionStyle GPT -PassThru |
                New-Partition -DriveLetter D -UseMaximumSize |
                Format-Volume -FileSystem NTFS -AllocationUnitSize 65536 -NewFileSystemLabel "SteamLibrary" -Confirm:$false
            Write-Host "Single local SSD formatted successfully at D:."
        } else {
            Write-Error "No suitable disks found to format at D:. VHDX hydration cannot proceed!"
            throw "Storage initialization failed."
        }
    }
}

# 4. Download and Mount the Game VHDX
$vhdxPath = "D:\steam-library.vhdx"
$gcsVhdxPath = "gs://$BucketName/steam-library.vhdx"

Write-Host "Checking if steam-library.vhdx exists in GCS bucket..."
gsutil -q stat $gcsVhdxPath
$vhdxExists = ($LASTEXITCODE -eq 0)

if ($vhdxExists) {
    Write-Host "Downloading steam-library.vhdx from GCS (gs://$BucketName/steam-library.vhdx)..."
    # Using multi-threaded fast download
    gsutil -m cp $gcsVhdxPath $vhdxPath
    Write-Host "VHDX download completed."
} else {
    Write-Host "steam-library.vhdx NOT found in GCS. Bootstrapping a fresh 700GB expandable VHDX..."
    $diskpartScript = @"
create vdisk file="$vhdxPath" maximum=700000 type=expandable
attach vdisk
create partition primary
format fs=ntfs quick label="SteamGames"
assign letter=E
detach vdisk
"@
    $diskpartScript | diskpart
    Write-Host "Fresh expandable VHDX bootstrapped successfully at $vhdxPath."
}

Write-Host "Mounting VHDX to the system..."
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

# 5. Restore Game Saves with Ludusavi
$gcsSavesPath = "gs://$BucketName/saves.zip"
$localSavesZip = "C:\temp\saves.zip"
$localSavesDir = "C:\temp\saves"

Write-Host "Checking if saves.zip exists in GCS..."
gsutil -q stat $gcsSavesPath
$savesExist = ($LASTEXITCODE -eq 0)

if ($savesExist) {
    Write-Host "Downloading saves.zip from GCS..."
    if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force }
    gsutil cp $gcsSavesPath $localSavesZip

    Write-Host "Extracting game saves delta..."
    if (Test-Path $localSavesDir) { Remove-Item -Recurse -Force $localSavesDir }
    New-Item -ItemType Directory -Path $localSavesDir -Force
    Expand-Archive -Path $localSavesZip -DestinationPath $localSavesDir -Force

    Write-Host "Restoring saves via Ludusavi CLI..."
    # Execute restore silently and overwrite existing
    ludusavi restore --path $localSavesDir --force
    Write-Host "Saves restored successfully."
} else {
    Write-Host "No saves.zip found in GCS. Skipping save restoration (first-time session)."
}

# 6. Ensure Streaming Services are Active
Write-Host "Starting Sunshine service..."
Start-Service -Name "sunshine" -ErrorAction SilentlyContinue

Write-Host "========================================="
Write-Host "Nimbus Startup Script Completed Successfully"
Write-Host "========================================="
Stop-Transcript
