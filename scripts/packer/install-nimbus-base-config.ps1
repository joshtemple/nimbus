$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\install-nimbus-base-config.log" -Append

# Static rig configuration that used to run on every boot in nimbus-startup.ps1. None of it varies
# between sessions, so it belongs in the image: the firewall rules alone cost ~15-25s per boot
# because PowerShell creates them one at a time.

Write-Host "========================================="
Write-Host "Baking static Nimbus configuration"
Write-Host "========================================="

# 1. UAC linked connections, so Steam (unelevated) can reach the elevated mounted E:\ volume.
Write-Host "Setting EnableLinkedConnections..."
New-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" `
    -Name "EnableLinkedConnections" -Value 1 -PropertyType DWord -Force | Out-Null

# 2. Firewall rules for Sunshine/Moonlight. Batched into two calls rather than twelve.
Write-Host "Creating inbound firewall rules..."
$tcpPorts = @(47984, 47989, 48010, 47990, 3389, 5986)
$udpPorts = @(47998, 47999, 48000, 48002, 48010)

Remove-NetFirewallRule -Name "Nimbus-TCP" -ErrorAction SilentlyContinue
Remove-NetFirewallRule -Name "Nimbus-UDP" -ErrorAction SilentlyContinue
New-NetFirewallRule -Name "Nimbus-TCP" -DisplayName "Nimbus streaming (TCP)" -Direction Inbound `
    -Action Allow -Protocol TCP -LocalPort $tcpPorts -Enabled True | Out-Null
New-NetFirewallRule -Name "Nimbus-UDP" -DisplayName "Nimbus streaming (UDP)" -Direction Inbound `
    -Action Allow -Protocol UDP -LocalPort $udpPorts -Enabled True | Out-Null
Write-Host "Created 2 firewall rules covering $($tcpPorts.Count) TCP and $($udpPorts.Count) UDP ports."

# 3. Audio services. AudioEndpointBuilder must be running before Sunshine enumerates endpoints.
Write-Host "Setting audio services to Automatic..."
Set-Service -Name AudioEndpointBuilder -StartupType Automatic
Set-Service -Name Audiosrv -StartupType Automatic

# 4. SunshineService stays installed but disabled. It must never start as SYSTEM on boot: a Session 0
#    Sunshine cannot capture the desktop, yet it binds 47989 and makes the rig look ready ~3 minutes
#    early. nimbus-startup.ps1 launches Sunshine interactively instead.
Write-Host "Disabling SunshineService (Sunshine runs as an interactive scheduled task)..."
Stop-Service -Name "SunshineService" -Force -ErrorAction SilentlyContinue
Set-Service -Name "SunshineService" -StartupType Disabled -ErrorAction SilentlyContinue

# 5. gcloud storage tuning, set MACHINE-WIDE.
#    `gcloud config set` writes per-user config, so settings applied by the SYSTEM-context startup
#    script are invisible to anything running as the interactive user (save-vhdx.ps1, for instance).
#    Environment variables at machine scope apply to every context uniformly.
Write-Host "Setting machine-wide CLOUDSDK storage tuning..."
$cloudsdkEnv = @{
    "CLOUDSDK_STORAGE_PARALLEL_COMPOSITE_UPLOAD_COMPATIBILITY_CHECK" = "False"
    "CLOUDSDK_STORAGE_PARALLEL_COMPOSITE_UPLOAD_ENABLED"             = "True"
    "CLOUDSDK_STORAGE_SLICED_OBJECT_DOWNLOAD_MAX_COMPONENTS"         = "16"
    "CLOUDSDK_STORAGE_SLICED_OBJECT_DOWNLOAD_THRESHOLD"              = "50MiB"
}
foreach ($k in $cloudsdkEnv.Keys) {
    [System.Environment]::SetEnvironmentVariable($k, $cloudsdkEnv[$k], "Machine")
    Write-Host "  $k = $($cloudsdkEnv[$k])"
}

# 6. Pre-seed the Steam library descriptor. Static content; Steam rewrites it if it disagrees.
Write-Host "Pre-seeding Steam libraryfolders.vdf..."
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
foreach ($dir in @("C:\Program Files (x86)\Steam\config", "C:\Program Files (x86)\Steam\steamapps")) {
    if (!(Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Set-Content -Path "$dir\libraryfolders.vdf" -Value $vdfContent -Force
}

Write-Host "========================================="
Write-Host "Static configuration baked successfully"
Write-Host "========================================="
Stop-Transcript
