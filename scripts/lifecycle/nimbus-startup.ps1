$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\nimbus-startup.log" -Append

Write-Host "========================================="
Write-Host "Nimbus Startup Script Initiated"
Write-Host "Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host "========================================="

# 1. Ensure Cloud SDK binaries are in PATH
$env:Path += ";C:\Program Files (x86)\Google\Cloud SDK\google-cloud-sdk\bin;C:\Program Files\Google\Cloud SDK\google-cloud-sdk\bin"

# 2. Retrieve GCS Bucket Name and Helper Script from GCP Metadata API
$metadataUrl = "http://metadata.google.internal/computeMetadata/v1/instance/attributes/bucket-name"
$headers = @{"Metadata-Flavor" = "Google"}
Write-Host "Querying GCP Metadata API for GCS bucket name..."
$BucketName = Invoke-RestMethod -Uri $metadataUrl -Headers $headers -UseBasicParsing
Write-Host "Nimbus GCS Bucket Name: $BucketName"

Write-Host "Syncing manual save helper script (save-vhdx.ps1) locally..."
$helperUrl = "http://metadata.google.internal/computeMetadata/v1/instance/attributes/save-vhdx-script"
$helperScript = Invoke-RestMethod -Uri $helperUrl -Headers $headers -UseBasicParsing
$helperScript | Set-Content -Path "C:\save-vhdx.ps1" -Force
Write-Host "Helper script C:\save-vhdx.ps1 populated successfully."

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
            Format-Volume -FileSystem NTFS -AllocationUnitSize 65536 -NewFileSystemLabel "NimbusSSD" -Confirm:$false
        
        Write-Host "RAID 0 storage pool initialized successfully at D:."
    } else {
        Write-Warning "Fewer than 2 raw NVMe disks found. Attempting to fall back to a single raw disk..."
        $RawDisk = Get-Disk | Where-Object { $_.PartitionStyle -eq 'Raw' } | Select-Object -First 1
        if ($null -ne $RawDisk) {
            Initialize-Disk -Number $RawDisk.Number -PartitionStyle GPT -PassThru |
                New-Partition -DriveLetter D -UseMaximumSize |
                Format-Volume -FileSystem NTFS -AllocationUnitSize 65536 -NewFileSystemLabel "NimbusSSD" -Confirm:$false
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
$null = gcloud storage objects describe $gcsVhdxPath 2>$null
$vhdxExists = ($LASTEXITCODE -eq 0)

if ($vhdxExists) {
    Write-Host "Downloading steam-library.vhdx from GCS (gs://$BucketName/steam-library.vhdx)..."
    # gcloud storage handles parallel/multi-threaded copy automatically for peak performance
    gcloud storage cp $gcsVhdxPath $vhdxPath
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

Write-Host "Mounting VHDX under interactive user context to bypass UAC loopback driver write isolation..."
$mountScriptPath = "C:\\temp\\mount-vhdx.ps1"
if (!(Test-Path "C:\\temp")) { New-Item -ItemType Directory -Path "C:\\temp" -Force | Out-Null }
$mountScriptContent = @"
Dismount-DiskImage -ImagePath "$vhdxPath" -ErrorAction SilentlyContinue
Mount-DiskImage -ImagePath "$vhdxPath" -PassThru
Get-DiskImage -ImagePath "$vhdxPath" | Get-Disk | Get-Partition | Where-Object { `$_.PartitionNumber -ne `$null } | Select-Object -First 1 | Set-Partition -NewDriveLetter E -ErrorAction SilentlyContinue
icacls.exe E:\\ /grant "josh_temple032:(OI)(CI)F" /T /Q
icacls.exe E:\\SteamLibrary /grant "josh_temple032:(OI)(CI)F" /T /Q
icacls.exe E:\\SteamLibrary /grant "*S-1-5-32-545:(OI)(CI)F" /T /Q
"@
$mountScriptContent | Set-Content -Path $mountScriptPath -Force

$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -File $mountScriptPath"
$principal = New-ScheduledTaskPrincipal -UserId "josh_temple032" -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName "UserVHDXMount" -Action $action -Principal $principal -Force | Out-Null
Start-ScheduledTask -TaskName "UserVHDXMount"
Start-Sleep -Seconds 5
Unregister-ScheduledTask -TaskName "UserVHDXMount" -Confirm:$false | Out-Null
Remove-Item -Path $mountScriptPath -Force -ErrorAction SilentlyContinue

Write-Host "VHDX user-context mounting sequence finished."

# 4.1. Pre-configure Steam Library to recognize drive E:\
Write-Host "Pre-configuring Steam Library to recognize E:\..."
$vdfContent = @"
"libraryfolders"
{
	"0"
	{
		"path"		"C:\\\\Program Files (x86)\\\\Steam"
		"label"		""
		"contentid"		"5478597769529844361"
		"totalsize"		"0"
		"update_clean_bytes_tally"		"2148191947"
		"time_last_update_verified"		"1779595298"
		"apps"
		{
			"228980"		"0"
		}
	}
	"1"
	{
		"path"		"E:\\\\SteamLibrary"
		"label"		"Nimbus Games"
		"contentid"		"6570286390091631894"
		"totalsize"		"734001098752"
		"update_clean_bytes_tally"		"0"
		"time_last_update_verified"		"0"
		"apps"
		{
		}
	}
}
"@

# Ensure directory structures on E:\ exist
if (Test-Path "E:") {
    $libDir = "E:\\SteamLibrary"
    if (!(Test-Path $libDir)) {
        New-Item -ItemType Directory -Path $libDir -Force | Out-Null
    }
    if (!(Test-Path "$libDir\\steamapps")) {
        New-Item -ItemType Directory -Path "$libDir\\steamapps" -Force | Out-Null
    }
    if (!(Test-Path "$libDir\\steamapps\\common")) {
        New-Item -ItemType Directory -Path "$libDir\\steamapps\\common" -Force | Out-Null
    }
    if (!(Test-Path "$libDir\\steamapps\\downloading")) {
        New-Item -ItemType Directory -Path "$libDir\\steamapps\\downloading" -Force | Out-Null
    }
    Write-Host "SteamLibrary directory structures verified."
}

# Write VDF file to both active and config directories to support all Steam versions
$steamConfigDir = "C:\\Program Files (x86)\\Steam\\config"
$steamAppsDir = "C:\\Program Files (x86)\\Steam\\steamapps"

if (!(Test-Path $steamConfigDir)) { New-Item -ItemType Directory -Path $steamConfigDir -Force | Out-Null }
if (!(Test-Path $steamAppsDir)) { New-Item -ItemType Directory -Path $steamAppsDir -Force | Out-Null }

Set-Content -Path "$steamConfigDir\\libraryfolders.vdf" -Value $vdfContent -Force
Set-Content -Path "$steamAppsDir\\libraryfolders.vdf" -Value $vdfContent -Force
Write-Host "Steam Library folders file initialized."

# 4.2. Clean up any corrupted Recycle Bins to prevent Windows pop-up warnings
Write-Host "Cleaning up Recycle Bin directories..."
foreach ($drive in @("D:", "E:")) {
    $recyclePath = "$drive\`$RECYCLE.BIN"
    if (Test-Path $recyclePath -ErrorAction SilentlyContinue) {
        Remove-Item -Path $recyclePath -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "Purged corrupted Recycle Bin folder at $recyclePath."
    }
}

# 5. Restore Game Saves with Ludusavi
$gcsSavesPath = "gs://$BucketName/saves.zip"
$localSavesZip = "C:\temp\saves.zip"
$localSavesDir = "C:\temp\saves"

Write-Host "Checking if saves.zip exists in GCS..."
$null = gcloud storage objects describe $gcsSavesPath 2>$null
$savesExist = ($LASTEXITCODE -eq 0)

if ($savesExist) {
    Write-Host "Downloading saves.zip from GCS..."
    if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force }
    gcloud storage cp $gcsSavesPath $localSavesZip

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

# 5.1. Install and Enable OpenSSH Server for secure gcloud compute ssh access
Write-Host "Checking OpenSSH Server status..."
if (!(Get-Service -Name sshd -ErrorAction SilentlyContinue)) {
    Write-Host "Installing OpenSSH Server capability..."
    Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 -ErrorAction SilentlyContinue
}

if (Get-Service -Name sshd -ErrorAction SilentlyContinue) {
    Write-Host "Starting OpenSSH Server (sshd)..."
    Set-Service -Name sshd -StartupType Automatic
    Start-Service sshd -ErrorAction SilentlyContinue
    
    # Ensure port 22 is open in Windows Defender Firewall
    if (!(Get-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -DisplayName "OpenSSH SSH Server (gcloud)" -Direction Inbound -Action Allow -Protocol TCP -LocalPort 22 -Enabled True
        Write-Host "Created guest firewall rule for SSH (port 22)."
    }
} else {
    Write-Warning "OpenSSH Server could not be installed or started!"
}

# 6. Configure and Ensure Streaming Services are Active
Write-Host "Configuring Sunshine secure remote access..."
$sunshineConfigDir = "C:\Program Files\Sunshine\config"
$sunshineConfigFile = "$sunshineConfigDir\sunshine.conf"

if (!(Test-Path $sunshineConfigDir)) {
    New-Item -ItemType Directory -Path $sunshineConfigDir -Force
}

$allowedLine = "origin_web_ui_allowed = lan"
if (Test-Path $sunshineConfigFile) {
    $content = Get-Content $sunshineConfigFile
    if ($content -notcontains $allowedLine) {
        $content = $content | Where-Object { $_ -notmatch "^origin_web_ui_allowed\s*=" }
        $content += $allowedLine
        Set-Content -Path $sunshineConfigFile -Value $content -Force
        Write-Host "Updated sunshine.conf to allow LAN/Local Web UI access."
    } else {
        Write-Host "sunshine.conf already configured for LAN/Local Web UI access."
    }
} else {
    Set-Content -Path $sunshineConfigFile -Value $allowedLine -Force
    Write-Host "Created sunshine.conf with LAN/Local Web UI access enabled."
}

# 7. Configure Windows Defender Firewall rules for Sunshine/Moonlight
Write-Host "Configuring Windows Defender Firewall rules for Sunshine/Moonlight..."
$tcpPorts = @(47984, 47989, 48010, 47990, 3389, 5985, 5986)
$udpPorts = @(47998, 47999, 48000, 48002, 48010)

foreach ($port in $tcpPorts) {
    $ruleName = "Nimbus-TCP-$port"
    if (!(Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $ruleName -Name $ruleName -Direction Inbound -Action Allow -Protocol TCP -LocalPort $port -Enabled True -ErrorAction SilentlyContinue
        Write-Host "Created inbound Windows Firewall rule for TCP port $port."
    }
}

foreach ($port in $udpPorts) {
    $ruleName = "Nimbus-UDP-$port"
    if (!(Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $ruleName -Name $ruleName -Direction Inbound -Action Allow -Protocol UDP -LocalPort $port -Enabled True -ErrorAction SilentlyContinue
        Write-Host "Created inbound Windows Firewall rule for UDP port $port."
    }
}

Write-Host "Restarting Sunshine service to apply configuration..."
Stop-Service -Name "sunshine" -ErrorAction SilentlyContinue
Start-Service -Name "sunshine" -ErrorAction SilentlyContinue

Write-Host "========================================="
Write-Host "Nimbus Startup Script Completed Successfully"
Write-Host "========================================="
Stop-Transcript
