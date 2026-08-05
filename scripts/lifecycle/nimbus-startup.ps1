$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\nimbus-startup.log" -Append

$nimbusBootWatch = [Diagnostics.Stopwatch]::StartNew()
$nimbusLastMark = [TimeSpan]::Zero

# Emits both a per-section duration and a running total, so a slow boot can be attributed to a
# specific stage from the transcript alone.
function Write-NimbusTiming {
    param([string]$Section)
    $now = $nimbusBootWatch.Elapsed
    $delta = $now - $script:nimbusLastMark
    $script:nimbusLastMark = $now
    Write-Host ("[TIMING] {0,-32} +{1,6:N1}s  (total {2,6:N1}s)" -f $Section, $delta.TotalSeconds, $now.TotalSeconds)
}

# gcloud writes progress dots, "Copying gs://..." and "Updated property [...]" to stderr, and the GCE
# guest agent labels every stderr line as [ERROR]. That buries genuine failures in routine chatter.
# Merging the streams keeps the serial log readable and makes a real error mean something.
# NOTE: 2>&1 on a native command turns each stderr line into an ErrorRecord, which the script-wide
# $ErrorActionPreference = 'Stop' would treat as terminating — gcloud's routine chatter would abort
# the boot. Drop to 'Continue' for the duration of the call and restore it afterwards.
function Invoke-Gcloud {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$GcloudArgs)
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & gcloud.cmd @GcloudArgs 2>&1 | ForEach-Object { Write-Host "  gcloud> $_" }
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEAP
    }
}

# Invalidate the readiness markers immediately.
# Guest attributes live on the instance and SURVIVE a stop/start, so a restarted VM would still be
# advertising nimbus/ready=1 from its previous life -- and ./nimbus.sh start would report the rig
# ready seconds after boot, before this script had done anything. Destroy/recreate (the normal path)
# gets a fresh instance with no attributes, but the preemption-recovery path does not.
$readyHeaders = @{"Metadata-Flavor" = "Google"}
$guestAttrBase = "http://metadata.google.internal/computeMetadata/v1/instance/guest-attributes/nimbus"
foreach ($k in @("ready", "library")) {
    try {
        Invoke-RestMethod -Method PUT -Uri "$guestAttrBase/$k" -Headers $readyHeaders -Body "0" -UseBasicParsing | Out-Null
    } catch { }
}

$osBoot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
Write-Host "========================================="
Write-Host "Nimbus Startup Script Initiated"
Write-Host "Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host "OS booted at: $($osBoot.ToString('yyyy-MM-dd HH:mm:ss')) ($([int]((Get-Date) - $osBoot).TotalSeconds)s ago)"
Write-Host "========================================="

# 1. Ensure Cloud SDK binaries are in PATH
$env:Path += ";C:\Program Files (x86)\Google\Cloud SDK\google-cloud-sdk\bin;C:\Program Files\Google\Cloud SDK\google-cloud-sdk\bin"

# Autologon and the josh_temple032 account are configured by nimbus-specialize.ps1 during the
# Windows specialize pass, which runs before winlogon starts. Verify it took effect: without an
# interactive session Sunshine cannot capture the desktop, and every downstream step is pointless.
$regPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"
$autologon = Get-ItemProperty -Path $regPath -Name "AutoAdminLogon" -ErrorAction SilentlyContinue
if ($null -eq $autologon -or $autologon.AutoAdminLogon -ne "1") {
    throw "Autologon was not configured during specialize. See C:\nimbus-specialize.log."
}
Write-Host "Autologon confirmed active for $((Get-ItemProperty -Path $regPath -Name 'DefaultUserName').DefaultUserName)."

Write-NimbusTiming "Autologon check"

# Harden WinRM.
# The Packer bake enables Basic auth and AllowUnencrypted so its own communicator can bootstrap, and
# those settings are inherited by the image. They cannot be reverted during the bake -- applying them
# severs Packer's live session -- so they are reverted here, on first boot of the gaming VM.
# GCP's firewall already denies 5985 and restricts 5986 to the IAP range, so this is defence in depth.
try {
    & winrm set winrm/config/service '@{AllowUnencrypted="false"}' 2>&1 | Out-Null
    & winrm set winrm/config/service/auth '@{Basic="false"}' 2>&1 | Out-Null
    Get-ChildItem -Path WSMan:\localhost\Listener -ErrorAction SilentlyContinue |
        Where-Object { $_.Keys -contains "Transport=HTTP" } |
        ForEach-Object { Remove-Item -Path "WSMan:\localhost\Listener\$($_.Name)" -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Host "WinRM hardened: Basic auth and unencrypted transport disabled, HTTP listener removed."
} catch {
    Write-Warning "WinRM hardening failed: $($_.Exception.Message)"
}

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

Write-NimbusTiming "Metadata + helper script"

# 2.1. Restore Sunshine identity and pairing state
# Sunshine keeps its server uniqueid AND the certificates of every paired Moonlight client in
# sunshine_state.json. Moonlight keys a host entry on that uniqueid, so if Sunshine ever launches
# before this file is in place it mints a fresh identity and every client is forced to re-pair.
# This must happen before the multi-GB VHDX download, and before anything can start Sunshine.
$sunshineConfigDir = "C:\Program Files\Sunshine\config"
$sunshineConfigFile = "$sunshineConfigDir\sunshine.conf"
$sunshineStateFile = "$sunshineConfigDir\sunshine_state.json"

Write-Host "Quiescing all Sunshine instances before restoring pairing state..."
Stop-Service -Name "SunshineService" -Force -ErrorAction SilentlyContinue
Set-Service -Name "SunshineService" -StartupType Disabled -ErrorAction SilentlyContinue
Stop-ScheduledTask -TaskName "SunshineInteractive" -ErrorAction SilentlyContinue
Stop-Process -Name "sunshine" -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2

if (!(Test-Path $sunshineConfigDir)) {
    New-Item -ItemType Directory -Path $sunshineConfigDir -Force | Out-Null
}

$gcsSunshineConfigPath = "gs://$BucketName/sunshine-config.zip"
$localSunshineZip = "C:\temp\sunshine-config.zip"

$oldEAP = $ErrorActionPreference
$ErrorActionPreference = 'SilentlyContinue'
$null = gcloud.cmd storage objects describe $gcsSunshineConfigPath 2>$null
$sunshineConfigExists = ($LASTEXITCODE -eq 0)
$ErrorActionPreference = $oldEAP

if ($sunshineConfigExists) {
    Write-Host "Downloading sunshine-config.zip from GCS..."
    if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force | Out-Null }
    $null = Invoke-Gcloud storage cp $gcsSunshineConfigPath $localSunshineZip

    Write-Host "Extracting Sunshine configuration..."
    Expand-Archive -Path $localSunshineZip -DestinationPath $sunshineConfigDir -Force
    Remove-Item -Path $localSunshineZip -Force -ErrorAction SilentlyContinue
    Write-Host "Sunshine configuration restored successfully."
} else {
    Write-Host "No sunshine-config.zip found in GCS. Proceeding with clean configuration."
}

if (Test-Path $sunshineStateFile) {
    try {
        $state = Get-Content $sunshineStateFile -Raw | ConvertFrom-Json
        $deviceCount = @($state.root.devices).Count
        Write-Host "Sunshine identity restored: uniqueid=$($state.root.uniqueid), paired devices=$deviceCount"
        if ($deviceCount -eq 0) {
            Write-Warning "No paired Moonlight clients present in restored state. A one-time pairing will be required."
        }
    } catch {
        Write-Warning "sunshine_state.json restored but could not be parsed: $($_.Exception.Message)"
    }
} else {
    Write-Warning "No sunshine_state.json restored. Sunshine will generate a new identity and Moonlight will require pairing."
}

Write-NimbusTiming "Sunshine pairing restore"

# 6. Configure and Ensure Streaming Services are Active
Write-Host "Configuring Sunshine secure remote access..."

# origin_web_ui_allowed: reach the web UI through the IAP tunnel.
# dd_resolution_option / dd_refresh_rate_option: let the host desktop follow the mode Moonlight asks
#   for. Without these Sunshine captures the desktop as-is, and the Virtual Display Driver mirrors
#   the client's *native* panel -- 3456x2234 on a MacBook. That is 3.7x the pixels of 1080p sharing
#   the same bitrate, which is why a correctly configured rig streamed a soft picture.
$sunshineSettings = [ordered]@{
    "origin_web_ui_allowed"   = "wan"
    "dd_resolution_option"    = "auto"
    "dd_refresh_rate_option"  = "auto"
}

$content = @()
if (Test-Path $sunshineConfigFile) { $content = @(Get-Content $sunshineConfigFile) }

$changed = $false
foreach ($key in $sunshineSettings.Keys) {
    $desired = "$key = $($sunshineSettings[$key])"
    if ($content -notcontains $desired) {
        $content = @($content | Where-Object { $_ -notmatch "^\s*$key\s*=" })
        $content += $desired
        $changed = $true
    }
}

if ($changed) {
    Set-Content -Path $sunshineConfigFile -Value $content -Force
    Write-Host "Updated sunshine.conf (IAP web UI access, client-driven resolution)."
} else {
    Write-Host "sunshine.conf already has the expected settings."
}

# The stock Steam tile runs steam://open/bigpicture. Sunshine runs elevated here -- it has to, its
# config lives under Program Files -- and an elevated Sunshine cannot hand a child process down to
# the interactive user, so EVERY cmd fails with 5 (ACCESS_DENIED) and Moonlight reports "Failed to
# start the specified application". Strip the command so the tile just opens the stream; Steam is
# started separately below, in the session where it actually works.
$appsFile = Join-Path (Split-Path $sunshineConfigFile) "apps.json"
if (Test-Path $appsFile) {
    try {
        $appsJson = Get-Content $appsFile -Raw | ConvertFrom-Json
        $appsChanged = $false
        foreach ($app in $appsJson.apps) {
            foreach ($prop in @("cmd", "auto-detach", "wait-all", "elevated")) {
                if ($app.PSObject.Properties.Name -contains $prop) {
                    $app.PSObject.Properties.Remove($prop)
                    $appsChanged = $true
                }
            }
        }
        if ($appsChanged) {
            $appsJson | ConvertTo-Json -Depth 6 | Set-Content -Path $appsFile -Encoding UTF8 -Force
            Write-Host "Stripped unlaunchable commands from apps.json."
        }
    } catch {
        Write-Warning "Could not patch apps.json: $_"
    }
}

Write-NimbusTiming "Sunshine config"

# Startup types are baked into the image; just make sure they are actually running now.
Write-Host "Starting Windows Audio services..."
Start-Service -Name AudioEndpointBuilder -ErrorAction SilentlyContinue
Start-Service -Name Audiosrv -ErrorAction SilentlyContinue

# Ensure official Steam Streaming audio drivers are staged and active
Write-Host "Checking for virtual audio drivers..."
$speakersInf = "C:\Program Files (x86)\Common Files\Steam\drivers\Windows10\x64\SteamStreamingSpeakers.inf"
$microphoneInf = "C:\Program Files (x86)\Common Files\Steam\drivers\Windows10\x64\SteamStreamingMicrophone.inf"

if (Test-Path $speakersInf) {
    if (!(Get-PnpDevice -Class Media -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -like "*Steam Streaming Speakers*" })) {
        Write-Host "Steam Streaming Speakers virtual audio driver is missing. Installing..."
        pnputil.exe /add-driver $speakersInf /install | Out-Host
    } else {
        Write-Host "Steam Streaming Speakers virtual audio driver is already active."
    }
} else {
    Write-Warning "Steam Streaming Speakers driver inf not found at $speakersInf"
}

if (Test-Path $microphoneInf) {
    if (!(Get-PnpDevice -Class Media -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -like "*Steam Streaming Microphone*" })) {
        Write-Host "Steam Streaming Microphone virtual audio driver is missing. Installing..."
        pnputil.exe /add-driver $microphoneInf /install | Out-Host
    } else {
        Write-Host "Steam Streaming Microphone virtual audio driver is already active."
    }
} else {
    Write-Warning "Steam Streaming Microphone driver inf not found at $microphoneInf"
}


# Write a session configuration script to set default audio device and promote virtual display to primary in interactive Session 1
$sessionScriptPath = "C:\temp\configure_session.ps1"
if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force | Out-Null }

# Bind the default render endpoint by device rather than by name. The Steam Streaming Microphone
# also publishes a render endpoint whose friendly name is literally "Speakers" -- exactly what
# `nircmd setdefaultsounddevice Speakers` matched on -- so which device won was a coin flip, and
# when the microphone won, Sunshine captured it and the stream was silent.
# Written as a literal here-string: the C# below must reach disk verbatim, unexpanded.
$audioScriptPath = "C:\temp\set_default_audio.ps1"
$audioScriptContent = @'
$ErrorActionPreference = "Stop"

# This runs seconds after pnputil installed the driver, and the audio ENDPOINT appears some time
# after the device does. Firing once lost that race on a cold boot and left the microphone bound as
# the default, which streams silence -- while the task still reported success. Wait for it.
$endpoint = $null
$deadline = 90
while (-not $endpoint -and $deadline -gt 0) {
    $endpoint = Get-PnpDevice -Class AudioEndpoint -ErrorAction SilentlyContinue |
        Where-Object { $_.FriendlyName -like "*(Steam Streaming Speakers)*" -and $_.Status -eq "OK" } |
        Select-Object -First 1
    if (-not $endpoint) {
        Start-Sleep -Seconds 3
        $deadline -= 3
    }
}

if (-not $endpoint) {
    Write-Warning "Steam Streaming Speakers render endpoint never appeared; leaving the default device alone."
    exit 1
}

$endpointId = $endpoint.InstanceId.Substring($endpoint.InstanceId.LastIndexOf('\') + 1)

$policyConfig = @"
using System;
using System.Runtime.InteropServices;

[Guid("f8679f50-850a-41cf-9c72-430f290290c8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IPolicyConfig
{
    int GetMixFormat(string deviceName, IntPtr format);
    int GetDeviceFormat(string deviceName, bool isDefault, IntPtr format);
    int ResetDeviceFormat(string deviceName);
    int SetDeviceFormat(string deviceName, IntPtr endpointFormat, IntPtr mixFormat);
    int GetProcessingPeriod(string deviceName, bool isDefault, IntPtr defaultPeriod, IntPtr minimumPeriod);
    int SetProcessingPeriod(string deviceName, IntPtr period);
    int GetShareMode(string deviceName, IntPtr mode);
    int SetShareMode(string deviceName, IntPtr mode);
    int GetPropertyValue(string deviceName, bool fxStore, IntPtr key, IntPtr value);
    int SetPropertyValue(string deviceName, bool fxStore, IntPtr key, IntPtr value);
    int SetDefaultEndpoint(string deviceName, int role);
    int SetEndpointVisibility(string deviceName, bool visible);
}

[ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")]
public class CPolicyConfigClient { }

// [PreserveSig] is required: without it .NET treats the int return as an HRESULT and throws.
[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceEnumerator
{
    [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr collection);
    [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
}

[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDevice
{
    [PreserveSig] int Activate(ref Guid iid, int cls, IntPtr p, out IntPtr ppv);
    [PreserveSig] int OpenPropertyStore(int stgm, out IntPtr props);
    [PreserveSig] int GetId(out IntPtr id);
    [PreserveSig] int GetState(out uint state);
}

[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
public class MMDeviceEnumerator { }

// The coclass -> interface cast has to happen in C#: PowerShell's cast operator does not perform
// the COM QueryInterface, so [IPolicyConfig](New-Object CPolicyConfigClient) fails outright.
public static class AudioDefault
{
    public static int SetDefault(string deviceId, int role)
    {
        IPolicyConfig config = (IPolicyConfig)(new CPolicyConfigClient());
        return config.SetDefaultEndpoint(deviceId, role);
    }

    // Needed to tell whether the binding actually stuck: Windows promotes a newly arrived endpoint
    // to default, and the Steam Streaming Microphone's render endpoint arrives alongside the
    // speakers -- so setting once and walking away silently loses the slot.
    public static string GetDefault(int role)
    {
        IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumerator());
        IMMDevice device;
        if (enumerator.GetDefaultAudioEndpoint(0, role, out device) != 0 || device == null) { return null; }
        IntPtr idPtr;
        device.GetId(out idPtr);
        string id = Marshal.PtrToStringUni(idPtr);
        Marshal.FreeCoTaskMem(idPtr);
        return id;
    }
}
"@

if (-not ("AudioDefault" -as [type])) { Add-Type -TypeDefinition $policyConfig }

# eConsole = 0, eMultimedia = 1, eCommunications = 2. Sunshine captures console/multimedia; all
# three are set so nothing can drift back to the microphone endpoint.
#
# Setting once is not enough. Windows makes each newly arrived endpoint the default, and the Steam
# Streaming Microphone publishes its own render endpoint moments after the speakers -- so a single
# bind is silently overridden and the stream goes out silent. Re-apply until it sticks.
$bound = $false
$attempts = 12

while (-not $bound -and $attempts -gt 0) {
    foreach ($role in 0, 1, 2) {
        $hr = [AudioDefault]::SetDefault($endpointId, $role)
        if ($hr -ne 0) { Write-Warning "SetDefaultEndpoint role $role failed (hr=0x$('{0:X8}' -f $hr))" }
    }

    Start-Sleep -Seconds 5
    $current = [AudioDefault]::GetDefault(0)
    if ($current -and $current.ToLower() -eq $endpointId.ToLower()) {
        # Confirm it survives another moment rather than trusting the read immediately after writing.
        Start-Sleep -Seconds 5
        $current = [AudioDefault]::GetDefault(0)
        $bound = ($current -and $current.ToLower() -eq $endpointId.ToLower())
    }
    $attempts -= 1
}

if ($bound) {
    Write-Host "Default render endpoint bound to $($endpoint.FriendlyName)."
} else {
    Write-Warning "Could not keep $($endpoint.FriendlyName) as the default render endpoint; the stream may be silent."
}
'@
Set-Content -Path $audioScriptPath -Value $audioScriptContent -Force

$sessionScriptContent = @"
& powershell.exe -ExecutionPolicy Bypass -NoProfile -File "$audioScriptPath"
`$mmtPath = "C:\nimbus\tools\multimonitor\MultiMonitorTool.exe"
if (!(Test-Path `$mmtPath)) {
    `$mmtPath = "C:\temp\multimonitor\MultiMonitorTool.exe"
}
if (!(Test-Path `$mmtPath)) {
    # Self-healing fallback: Download on the fly if not baked into base image yet
    New-Item -ItemType Directory -Path C:\temp\multimonitor -Force | Out-Null
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
    Invoke-WebRequest -Uri "https://www.nirsoft.net/utils/multimonitortool-x64.zip" -OutFile "C:\temp\multimonitor\multimonitor.zip" -UseBasicParsing
    Expand-Archive -Path "C:\temp\multimonitor\multimonitor.zip" -DestinationPath C:\temp\multimonitor -Force
    Remove-Item -Path "C:\temp\multimonitor\multimonitor.zip" -Force
}
if (Test-Path `$mmtPath) {
    # Sunshine captures whichever display is PRIMARY. This runs seconds after the virtual display
    # driver was installed, and on a cold boot /SetPrimary silently did nothing that early -- the
    # NVIDIA adapter kept the slot and the rig streamed its 1280x800 desktop instead of the VDD.
    # MultiMonitorTool reports no error when that happens, so retry until the promotion is visible.
    Add-Type -AssemblyName System.Windows.Forms
    `$csvPath = "C:\temp\monitors.txt"
    `$promoted = `$false
    `$attempts = 10

    while (-not `$promoted -and `$attempts -gt 0) {
        & `$mmtPath /scomma `$csvPath
        Start-Sleep -Seconds 2
        if (Test-Path `$csvPath) {
            `$monitors = Import-Csv -Path `$csvPath
            `$vddMonitor = `$monitors | Where-Object { `$_.Adapter -like "*Virtual Display*" -or `$_.`"Monitor Name`" -like "*VDD*" -or `$_.`"Short Monitor ID`" -eq "MTT1337" } | Select-Object -First 1
            if (`$vddMonitor) {
                if (`$vddMonitor.Primary -eq "Yes") {
                    `$promoted = `$true
                } else {
                    & `$mmtPath /SetPrimary `$vddMonitor.Name
                    Start-Sleep -Seconds 3
                }
            }
            Remove-Item -Path `$csvPath -Force -ErrorAction SilentlyContinue
        }
        `$attempts -= 1
        if (-not `$promoted) { Start-Sleep -Seconds 2 }
    }

    if (`$promoted) {
        Write-Host "Virtual Display Driver promoted to primary."
    } else {
        Write-Warning "Could not make the Virtual Display Driver primary; the stream may capture the wrong display."
    }
}
"@

Set-Content -Path $sessionScriptPath -Value $sessionScriptContent -Force

Write-Host "Registering task to configure audio and display defaults in user session..."
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -File $sessionScriptPath"
$principal = New-ScheduledTaskPrincipal -UserId "josh_temple032" -LogonType Interactive -RunLevel Highest
$logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User "josh_temple032"
Register-ScheduledTask -TaskName "SetSessionDefaults" -Action $action -Principal $principal -Trigger $logonTrigger -Force | Out-Null
Start-ScheduledTask -TaskName "SetSessionDefaults"

# Wait for the task to finish running to ensure primary monitor and default audio are promoted
$defaultsTimeout = 120
while (((Get-ScheduledTask -TaskName "SetSessionDefaults").State -eq "Running") -and ($defaultsTimeout -gt 0)) {
    Start-Sleep -Milliseconds 250
    $defaultsTimeout--
}
# Wait for the display topology change to actually land rather than guessing at a fixed delay.
# Win32_VideoController reports CurrentHorizontalResolution as null until a mode is set.
$topologyTimeout = 40
while ($topologyTimeout -gt 0) {
    $active = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
        Where-Object { $_.CurrentHorizontalResolution -gt 0 }
    if ($active) {
        Write-Host "Display topology settled at $($active[0].CurrentHorizontalResolution)x$($active[0].CurrentVerticalResolution)."
        break
    }
    Start-Sleep -Milliseconds 250
    $topologyTimeout--
}
if ($topologyTimeout -le 0) {
    Write-Warning "Display topology did not report an active mode within 10s. Continuing anyway."
}

# Clean up any existing sunshine process
Stop-Process -Name "sunshine" -Force -ErrorAction SilentlyContinue

# Register Sunshine as an interactive task running hidden in user Session 1
Write-Host "Registering Sunshine as an interactive scheduled task under josh_temple032..."
$nircmdPath = "C:\nimbus\tools\nircmd\nircmd.exe"
if (Test-Path $nircmdPath) {
    $sunshineAction = New-ScheduledTaskAction -Execute $nircmdPath -Argument 'exec hide "C:\Program Files\Sunshine\sunshine.exe"' -WorkingDirectory "C:\Program Files\Sunshine"
} else {
    # Fallback to standard execution if nircmd is not present
    $sunshineAction = New-ScheduledTaskAction -Execute "C:\Program Files\Sunshine\sunshine.exe" -WorkingDirectory "C:\Program Files\Sunshine"
}
$sunshinePrincipal = New-ScheduledTaskPrincipal -UserId "josh_temple032" -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName "SunshineInteractive" -Action $sunshineAction -Principal $sunshinePrincipal -Trigger $logonTrigger -Force | Out-Null

# Launch the interactive Sunshine task
Start-ScheduledTask -TaskName "SunshineInteractive"

# Continuously persist Sunshine pairing state to GCS.
# Relying on the shutdown script alone loses every pairing to a Spot preemption, which only grants
# a 30 second notice that the save/upload sequence can easily outrun.
Write-Host "Registering continuous Sunshine pairing state sync..."
$syncScriptPath = "C:\nimbus\sync-sunshine-state.ps1"
if (!(Test-Path "C:\nimbus")) { New-Item -ItemType Directory -Path "C:\nimbus" -Force | Out-Null }

$syncScriptContent = @"
`$env:Path += ";C:\Program Files (x86)\Google\Cloud SDK\google-cloud-sdk\bin;C:\Program Files\Google\Cloud SDK\google-cloud-sdk\bin"
`$configDir = "C:\Program Files\Sunshine\config"
`$stateFile = "`$configDir\sunshine_state.json"
`$markerFile = "C:\nimbus\.sunshine-state-hash"
`$zipPath = "C:\temp\sunshine-config-sync.zip"

if (!(Test-Path `$stateFile)) { exit 0 }

# Only upload when the pairing state has actually changed
`$hash = (Get-FileHash -Path `$stateFile -Algorithm SHA256).Hash
`$lastHash = if (Test-Path `$markerFile) { Get-Content `$markerFile -Raw } else { "" }
if (`$hash -eq `$lastHash.Trim()) { exit 0 }

`$paths = @(`$stateFile)
foreach (`$extra in @("`$configDir\apps.json", "`$configDir\sunshine.conf", "`$configDir\credentials")) {
    if (Test-Path `$extra) { `$paths += `$extra }
}

if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force | Out-Null }
if (Test-Path `$zipPath) { Remove-Item -Force `$zipPath }
Compress-Archive -Path `$paths -DestinationPath `$zipPath -CompressionLevel Fastest -Force

gcloud storage cp `$zipPath "gs://$BucketName/sunshine-config.zip"
if (`$LASTEXITCODE -eq 0) {
    Set-Content -Path `$markerFile -Value `$hash -Force
    Write-Output "[`$(Get-Date -Format 'u')] Synced Sunshine pairing state (`$hash)."
}
Remove-Item -Path `$zipPath -Force -ErrorAction SilentlyContinue
"@

Set-Content -Path $syncScriptPath -Value $syncScriptContent -Force

$syncAction = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File $syncScriptPath"
$syncPrincipal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$syncTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName "SunshineStateSync" -Action $syncAction -Principal $syncPrincipal -Trigger $syncTrigger -Force | Out-Null
Write-Host "Sunshine pairing state will be persisted to GCS within 60s of any pairing change."

Write-NimbusTiming "Firewall/audio/display/Sunshine"

# Publish an explicit readiness marker.
#
# TCP 47989 is NOT a valid readiness signal: the SunshineService baked into the image starts during
# Windows boot and answers HTTP 200 within ~25s of instance start, long before this script has run.
# That Sunshine lives in Session 0 and cannot capture the desktop; this script kills it and relaunches
# Sunshine interactively. A client connecting on the strength of the open port gets a black screen.
#
# What actually matters is Sunshine running in a non-zero (interactive) session, so wait for that,
# then publish the result as a guest attribute the CLI can poll.
$sessionTimeout = 60
$sunshineSession = $null
while ($sessionTimeout -gt 0) {
    $proc = Get-Process -Name "sunshine" -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -gt 0 } | Select-Object -First 1
    if ($proc) { $sunshineSession = $proc.SessionId; break }
    Start-Sleep -Milliseconds 500
    $sessionTimeout--
}

if ($sunshineSession) {
    Write-Host "Sunshine is running interactively in session $sunshineSession."
    $readyValue = "1"
} else {
    Write-Warning "Sunshine did not appear in an interactive session within 30s. Marking rig degraded."
    $readyValue = "0"
}

try {
    Invoke-RestMethod -Method PUT -Uri "$guestAttrBase/ready" -Headers $readyHeaders -Body $readyValue -UseBasicParsing | Out-Null
    Invoke-RestMethod -Method PUT -Uri "$guestAttrBase/boot-seconds" -Headers $readyHeaders -Body ([int]$nimbusBootWatch.Elapsed.TotalSeconds) -UseBasicParsing | Out-Null
    Write-Host "Published guest attribute nimbus/ready=$readyValue."
} catch {
    Write-Warning "Could not publish readiness guest attribute: $($_.Exception.Message)"
    Write-Warning "Is enable-guest-attributes set on the instance metadata?"
}

# ---------------------------------------------------------------------------------
# HYDRATION. Deliberately runs AFTER Sunshine is live.
# Nothing below is a prerequisite for Sunshine accepting a Moonlight connection, and
# this block is ~2/3 of the script. Running it first meant the user waited out the whole
# library download before the desktop was reachable. Now the rig is streamable in ~60s
# and the games appear underneath it. The readiness marker distinguishes the two states.
# ---------------------------------------------------------------------------------

# 3. Initialise the local NVMe SSD at D:
# g2-standard-4 supports exactly one 375GB local SSD, so there is nothing to stripe. An earlier
# RAID-0 branch here could never execute and every boot fell through its warning path.
if (Test-Path "D:") {
    Write-Host "Drive D: already exists. Skipping local SSD initialisation."
} else {
    $RawDisk = Get-Disk | Where-Object { $_.PartitionStyle -eq 'Raw' } | Select-Object -First 1
    if ($null -eq $RawDisk) {
        throw "No raw disk found to initialise as D:. VHDX hydration cannot proceed."
    }

    Write-Host "Initialising local SSD (disk $($RawDisk.Number), $([math]::Round($RawDisk.Size/1GB,1))GB) at D: with a 64KB allocation unit..."
    Initialize-Disk -Number $RawDisk.Number -PartitionStyle GPT -PassThru |
        New-Partition -DriveLetter D -UseMaximumSize |
        Format-Volume -FileSystem NTFS -AllocationUnitSize 65536 -NewFileSystemLabel "NimbusSSD" -Confirm:$false | Out-Null
    Write-Host "Local SSD formatted successfully at D:."
}

Write-NimbusTiming "Local SSD init"

# 4. Download and Mount the Game VHDX
$vhdxPath = "D:\nimbus\steam-library.vhdx"
$targetDir = Split-Path -Path $vhdxPath -Parent
if (!(Test-Path $targetDir)) {
    New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
}
$gcsVhdxPath = "gs://$BucketName/steam-library.vhdx"

Write-Host "Checking if steam-library.vhdx exists in GCS bucket..."
$oldEAP = $ErrorActionPreference
$ErrorActionPreference = 'SilentlyContinue'
$null = gcloud.cmd storage objects describe $gcsVhdxPath 2>$null
$vhdxExists = ($LASTEXITCODE -eq 0)
$ErrorActionPreference = $oldEAP

if ($vhdxExists) {
    Write-Host "Downloading steam-library.vhdx from GCS (gs://$BucketName/steam-library.vhdx)..."
    # gcloud storage handles parallel/multi-threaded copy automatically for peak performance
    $null = Invoke-Gcloud storage cp $gcsVhdxPath $vhdxPath
    Write-Host "VHDX download completed."
} else {
    # The ceiling must fit the 375GB local SSD that backs it. The previous 700000 MB value was larger
    # than the volume, so the disk would appear to have ~700GB free and then fail on write once the
    # underlying SSD filled. 340000 MB leaves room for the filesystem and the saves/temp working set.
    # unit=65536 matches the host volume; the default 4K was leaving Steam I/O on the table.
    Write-Host "steam-library.vhdx NOT found in GCS. Bootstrapping a fresh 340GB expandable VHDX..."
    $diskpartScript = @"
create vdisk file="$vhdxPath" maximum=340000 type=expandable
attach vdisk
create partition primary
format fs=ntfs quick label="SteamGames" unit=65536
assign letter=E
detach vdisk
"@
    $diskpartScript | diskpart
    Write-Host "Fresh expandable VHDX bootstrapped successfully at $vhdxPath."
}

# Grant josh_temple032 full permissions to the backing VHDX file and parent directory to satisfy UAC write isolation
icacls.exe "$targetDir" /grant "josh_temple032:(OI)(CI)F" /T /Q
icacls.exe "$vhdxPath" /grant "josh_temple032:(F)" /Q

Write-Host "Mounting VHDX under interactive user context to bypass UAC loopback driver write isolation..."
$mountScriptPath = "C:\\temp\\mount-vhdx.ps1"
if (!(Test-Path "C:\\temp")) { New-Item -ItemType Directory -Path "C:\\temp" -Force | Out-Null }
$mountScriptContent = @"
Dismount-DiskImage -ImagePath "$vhdxPath" -ErrorAction SilentlyContinue
Mount-DiskImage -ImagePath "$vhdxPath" -PassThru
Get-DiskImage -ImagePath "$vhdxPath" | Get-Disk | Get-Partition | Where-Object { `$_.PartitionNumber -ne `$null } | Select-Object -First 1 | Set-Partition -NewDriveLetter E -ErrorAction SilentlyContinue
icacls.exe E:\\ /grant "josh_temple032:(OI)(CI)F" /Q
icacls.exe E:\\SteamLibrary /grant "josh_temple032:(OI)(CI)F" /Q
icacls.exe E:\\SteamLibrary /grant "*S-1-5-32-545:(OI)(CI)F" /Q
"@
$mountScriptContent | Set-Content -Path $mountScriptPath -Force

$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -File $mountScriptPath"
$principal = New-ScheduledTaskPrincipal -UserId "josh_temple032" -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName "UserVHDXMount" -Action $action -Principal $principal -Force | Out-Null
Start-ScheduledTask -TaskName "UserVHDXMount"
# Wait for the task to finish running to prevent premature deletion of the script file.
# Poll at 250ms: the mount typically completes in a fraction of a second, so second-granularity
# polling spent most of its time asleep after the work was already done.
$timeout = 120
while (((Get-ScheduledTask -TaskName "UserVHDXMount").State -eq "Running") -and ($timeout -gt 0)) {
    Start-Sleep -Milliseconds 250
    $timeout--
}
Unregister-ScheduledTask -TaskName "UserVHDXMount" -Confirm:$false | Out-Null
Remove-Item -Path $mountScriptPath -Force -ErrorAction SilentlyContinue

Write-Host "VHDX user-context mounting sequence finished."

Write-NimbusTiming "VHDX hydrate + mount"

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

# Restore the Steam session saved by the shutdown script. The ssfn* machine-authorisation tokens and
# loginusers.vdf are what let Steam skip the emailed Steam Guard code, so without them every fresh
# rig lands on the login page. Restored before Steam is launched below.
$steamRoot = "C:\Program Files (x86)\Steam"
$steamAuthZip = "C:\temp\steam-auth.zip"
if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force | Out-Null }

$gcsSteamAuthPath = "gs://$BucketName/steam-auth.zip"

# gcloud.cmd, not gcloud, and an explicit $LASTEXITCODE check: the bare name resolves to a wrapper
# that does not reliably set it, and Invoke-Gcloud returns the exit code rather than a boolean --
# where 0 means success, so testing it directly would invert the result.
$oldEAP = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$null = gcloud.cmd storage objects describe $gcsSteamAuthPath 2>$null
$steamAuthExists = ($LASTEXITCODE -eq 0)
$ErrorActionPreference = $oldEAP

if ($steamAuthExists) {
    Write-Host "Restoring saved Steam session from GCS..."
    $null = Invoke-Gcloud storage cp $gcsSteamAuthPath $steamAuthZip
    if (Test-Path $steamAuthZip) {
        try {
            Expand-Archive -Path $steamAuthZip -DestinationPath $steamRoot -Force
            Write-Host "Steam session restored; login should not require a fresh 2FA code."
        } catch {
            Write-Warning "Could not expand steam-auth.zip: $_"
        }
        Remove-Item -Path $steamAuthZip -Force -ErrorAction SilentlyContinue
    }
} else {
    Write-Host "No saved Steam session in GCS. Steam will require a login and 2FA this session."
}

# Launch Steam Big Picture in the interactive session. Sunshine cannot do this itself: it runs
# elevated (its config lives under Program Files) and an elevated Sunshine cannot hand a child
# process down to the interactive user, so every app command fails with 5. Starting Steam here means
# the Moonlight tile only has to open the stream.
$bigPictureTask = "NimbusSteamBigPicture"
$steamExe = "$steamRoot\steam.exe"
if (Test-Path $steamExe) {
    # No -RunLevel Highest: Steam must run unelevated, which is precisely what Sunshine could not do.
    $bpAction = New-ScheduledTaskAction -Execute $steamExe -Argument "-- steam://open/bigpicture"
    $bpPrincipal = New-ScheduledTaskPrincipal -UserId "josh_temple032" -LogonType Interactive
    $bpTrigger = New-ScheduledTaskTrigger -AtLogOn -User "josh_temple032"
    Register-ScheduledTask -TaskName $bigPictureTask -Action $bpAction -Principal $bpPrincipal `
        -Trigger $bpTrigger -Force | Out-Null
    Start-ScheduledTask -TaskName $bigPictureTask
    Write-Host "Steam Big Picture launched in the interactive session."
} else {
    Write-Warning "steam.exe not found at $steamExe; skipping Big Picture launch."
}

Write-NimbusTiming "Steam library config"

# 4.2. Clean up any corrupted Recycle Bins to prevent Windows pop-up warnings
Write-Host "Cleaning up Recycle Bin directories..."
foreach ($drive in @("D:", "E:")) {
    $recyclePath = "$drive\`$RECYCLE.BIN"
    if (Test-Path $recyclePath -ErrorAction SilentlyContinue) {
        Remove-Item -Path $recyclePath -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "Purged corrupted Recycle Bin folder at $recyclePath."
    }
}

Write-NimbusTiming "Recycle bin purge"

# 5. Restore Game Saves with Ludusavi
$gcsSavesPath = "gs://$BucketName/saves.zip"
$localSavesZip = "C:\temp\saves.zip"
$localSavesDir = "C:\temp\saves"

Write-Host "Checking if saves.zip exists in GCS..."
$oldEAP = $ErrorActionPreference
$ErrorActionPreference = 'SilentlyContinue'
$null = gcloud.cmd storage objects describe $gcsSavesPath 2>$null
$savesExist = ($LASTEXITCODE -eq 0)
$ErrorActionPreference = $oldEAP

if ($savesExist) {
    Write-Host "Downloading saves.zip from GCS..."
    if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force }
    $null = Invoke-Gcloud storage cp $gcsSavesPath $localSavesZip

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

Write-NimbusTiming "Ludusavi save restore"

# Continuously persist game saves to GCS.
# SPEC.md justifies Ludusavi by the 30-second Spot preemption notice, but nimbus-shutdown.ps1 cannot
# kill processes, run a full Ludusavi backup, compress and upload inside that window -- so the very
# scenario Ludusavi exists for is the one it does not cover. A periodic sync caps the loss at one
# interval. Five minutes rather than the pairing sync's 60s: a Ludusavi backup walks the filesystem
# and is far heavier than hashing a single JSON file.
Write-Host "Registering continuous game save sync..."
$saveSyncScriptPath = "C:\nimbus\sync-saves.ps1"

$saveSyncContent = @"
`$env:Path += ";C:\Program Files (x86)\Google\Cloud SDK\google-cloud-sdk\bin;C:\Program Files\Google\Cloud SDK\google-cloud-sdk\bin"
`$saveDir = "C:\temp\saves-sync"
`$zipPath = "C:\temp\saves-sync.zip"
`$markerFile = "C:\nimbus\.saves-hash"

if (Test-Path `$saveDir) { Remove-Item -Recurse -Force `$saveDir -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Path `$saveDir -Force | Out-Null

ludusavi backup --path `$saveDir --force 2>&1 | Out-Null

`$files = Get-ChildItem -Path `$saveDir -Recurse -File -ErrorAction SilentlyContinue
if (-not `$files -or `$files.Count -eq 0) { exit 0 }

# Hash the backup contents so an unchanged save set costs nothing but the local scan.
`$hash = (`$files | Sort-Object FullName | ForEach-Object { (Get-FileHash `$_.FullName -Algorithm SHA256).Hash } | Out-String)
`$hash = (Get-FileHash -InputStream ([IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes(`$hash))) -Algorithm SHA256).Hash
`$lastHash = if (Test-Path `$markerFile) { (Get-Content `$markerFile -Raw).Trim() } else { "" }
if (`$hash -eq `$lastHash) { exit 0 }

if (Test-Path `$zipPath) { Remove-Item -Force `$zipPath }
Compress-Archive -Path "`$saveDir\*" -DestinationPath `$zipPath -CompressionLevel Fastest -Force

gcloud storage cp `$zipPath "gs://$BucketName/saves.zip"
if (`$LASTEXITCODE -eq 0) {
    Set-Content -Path `$markerFile -Value `$hash -Force
    Write-Output "[`$(Get-Date -Format 'u')] Synced game saves (`$hash)."
}
Remove-Item -Path `$zipPath -Force -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force `$saveDir -ErrorAction SilentlyContinue
"@

Set-Content -Path $saveSyncScriptPath -Value $saveSyncContent -Force

$saveSyncAction = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File $saveSyncScriptPath"
$saveSyncTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Minutes 5)
Register-ScheduledTask -TaskName "NimbusSaveSync" -Action $saveSyncAction -Principal $syncPrincipal -Trigger $saveSyncTrigger -Force | Out-Null
Write-Host "Game saves will be persisted to GCS within 5 minutes of any change."

# Steam session sync.
# The shutdown script also backs this up, but that is not sufficient on its own: GCE's shutdown
# window is short, and an observed teardown uploaded the saves and the Sunshine config and then ran
# out of time before reaching the Steam block, leaving the session unsaved. Preemption is worse --
# roughly 30 seconds' notice. Syncing periodically means the login survives either.
$steamSyncScriptPath = "C:\nimbus\sync-steam-auth.ps1"
$steamSyncContent = @"
`$ErrorActionPreference = 'Continue'
`$steamRoot = "C:\Program Files (x86)\Steam"
`$zipPath = "C:\temp\steam-auth.zip"
`$markerFile = "C:\nimbus\.steam-auth-hash"

`$paths = @()
`$paths += @(Get-ChildItem -Path `$steamRoot -Filter "ssfn*" -File -ErrorAction SilentlyContinue | ForEach-Object { `$_.FullName })
foreach (`$c in @("`$steamRoot\config\loginusers.vdf", "`$steamRoot\config\config.vdf")) {
    if (Test-Path `$c) { `$paths += `$c }
}
if (`$paths.Count -eq 0) { exit 0 }

# Only upload when something actually changed, so this is nearly free to run every few minutes.
`$hash = (Get-FileHash -Algorithm MD5 -Path `$paths | ForEach-Object { `$_.Hash }) -join ""
`$previous = if (Test-Path `$markerFile) { Get-Content `$markerFile -Raw } else { "" }
if (`$hash -eq `$previous.Trim()) { exit 0 }

# Stage into a mirror of Steam's own layout before zipping. Compress-Archive given a list of file
# paths flattens them to the archive root, so loginusers.vdf restored to Steam\ instead of
# Steam\config\ -- Steam never saw it, stayed logged out, and the next sync then backed up only
# what it could find and overwrote the good copy.
`$stage = "C:\temp\steam-auth-stage"
if (Test-Path `$stage) { Remove-Item -Recurse -Force `$stage }
New-Item -ItemType Directory -Path "`$stage\config" -Force | Out-Null
foreach (`$p in `$paths) {
    if (`$p -like "*\config\*") { Copy-Item `$p "`$stage\config\" -Force }
    else { Copy-Item `$p "`$stage\" -Force }
}

if (!(Test-Path "C:\temp")) { New-Item -ItemType Directory -Path "C:\temp" -Force | Out-Null }
if (Test-Path `$zipPath) { Remove-Item -Force `$zipPath }
Compress-Archive -Path "`$stage\*" -DestinationPath `$zipPath -CompressionLevel Fastest -Force
Remove-Item -Recurse -Force `$stage -ErrorAction SilentlyContinue

gcloud storage cp `$zipPath "gs://$BucketName/steam-auth.zip"
if (`$LASTEXITCODE -eq 0) {
    Set-Content -Path `$markerFile -Value `$hash -Force
    Write-Output "[`$(Get-Date -Format 'u')] Synced Steam session (`$hash)."
}
Remove-Item -Path `$zipPath -Force -ErrorAction SilentlyContinue
"@
Set-Content -Path $steamSyncScriptPath -Value $steamSyncContent -Force

$steamSyncAction = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File $steamSyncScriptPath"
$steamSyncTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) `
    -RepetitionInterval (New-TimeSpan -Minutes 5)
Register-ScheduledTask -TaskName "NimbusSteamAuthSync" -Action $steamSyncAction -Principal $syncPrincipal `
    -Trigger $steamSyncTrigger -Force | Out-Null
Write-Host "Steam session will be persisted to GCS within 5 minutes of any change."

# Keep the audio default bound.
# Windows promotes each newly arrived endpoint to default, and the Steam Streaming Microphone's
# render endpoint can appear well after the speakers -- late enough that a bind performed at logon,
# even one that re-applies until it looks stable, is still overridden afterwards. Two cold boots
# ended up on the microphone this way, which streams silence. Rather than try to win that race at
# one moment, re-assert it on a schedule: the script is idempotent and costs a COM read when the
# binding is already correct.
$audioSyncTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes 1)
$audioSyncAction = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -NoProfile -File $audioScriptPath"
# Interactive, not SYSTEM: the default render device is a per-user setting, so it has to be applied
# in the session Sunshine is capturing.
$audioSyncPrincipal = New-ScheduledTaskPrincipal -UserId "josh_temple032" -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName "NimbusAudioDefaultSync" -Action $audioSyncAction `
    -Principal $audioSyncPrincipal -Trigger $audioSyncTrigger -Force | Out-Null
Write-Host "Default audio endpoint will be re-asserted every minute."

# Idle watchdog.
# Nothing otherwise stops the rig if the session is abandoned. At ~$0.45/hour of compute plus
# streaming egress, a VM left overnight costs more than a year of resting spend. Moonlight holds a
# TCP control connection to Sunshine for the duration of a session, so its absence is a reliable
# idle signal. Stop-Computer (not an API call) is used deliberately: it fires the Windows shutdown
# script, so saves are backed up on the way down.
Write-Host "Registering idle watchdog..."
$watchdogScriptPath = "C:\nimbus\idle-watchdog.ps1"
$idleLimit = 10      # consecutive idle checks (2 min apart) before shutting down = 20 minutes
$graceMinutes = 25   # never fire within this many minutes of boot: the rig is idle by definition
                     # while it hydrates and before the user has had a chance to connect.

$watchdogContent = @"
`$counterFile = "C:\nimbus\.idle-count"
`$uptime = ((Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalMinutes
if (`$uptime -lt $graceMinutes) { Set-Content -Path `$counterFile -Value 0 -Force; exit 0 }

`$active = Get-NetTCPConnection -LocalPort 47984,47989 -State Established -ErrorAction SilentlyContinue
if (`$active) { Set-Content -Path `$counterFile -Value 0 -Force; exit 0 }

`$count = 0
if (Test-Path `$counterFile) { [int]::TryParse((Get-Content `$counterFile -Raw).Trim(), [ref]`$count) | Out-Null }
`$count++
Set-Content -Path `$counterFile -Value `$count -Force

if (`$count -ge $idleLimit) {
    Write-Output "[`$(Get-Date -Format 'u')] Idle for `$count consecutive checks. Shutting down."
    Set-Content -Path "C:\nimbus\.idle-shutdown" -Value (Get-Date -Format 'u') -Force
    Stop-Computer -Force
}
"@

Set-Content -Path $watchdogScriptPath -Value $watchdogContent -Force

$watchdogAction = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File $watchdogScriptPath"
$watchdogTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 2)
Register-ScheduledTask -TaskName "NimbusIdleWatchdog" -Action $watchdogAction -Principal $syncPrincipal -Trigger $watchdogTrigger -Force | Out-Null
Write-Host "Idle watchdog armed: shuts down after ~$($idleLimit * 2) min with no Moonlight client, ${graceMinutes}min grace from boot."

Write-NimbusTiming "Sync tasks + watchdog"

Write-NimbusTiming "Hydration"

# The library is mounted and saves are restored. Published separately from nimbus/ready because the
# rig becomes streamable well before this point -- a client can connect and use the desktop while
# the games are still landing.
try {
    Invoke-RestMethod -Method PUT -Uri "$guestAttrBase/library" -Headers $readyHeaders -Body "1" -UseBasicParsing | Out-Null
    Write-Host "Published guest attribute nimbus/library=1."
} catch {
    Write-Warning "Could not publish library guest attribute: $($_.Exception.Message)"
}

Write-Host "========================================="
Write-Host "Nimbus Startup Script Completed Successfully"
Write-Host "========================================="
Stop-Transcript
