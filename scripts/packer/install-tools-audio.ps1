$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\install-tools-audio.log" -Append

Write-Host "========================================="
Write-Host "Installing NirCmd, MultiMonitorTool and Configuring Audio Services"
Write-Host "========================================="

# 1. Pre-install NirCmd utility
$toolsDir = "C:\nimbus\tools"
$nircmdDir = "$toolsDir\nircmd"
Write-Host "Creating tool directory at $nircmdDir..."
New-Item -ItemType Directory -Path $nircmdDir -Force | Out-Null

$zipPath = "$nircmdDir\nircmd.zip"
Write-Host "Downloading NirCmd utility..."
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
Invoke-WebRequest -Uri "https://www.nirsoft.net/utils/nircmd-x64.zip" -OutFile $zipPath -UseBasicParsing

Write-Host "Extracting NirCmd to $nircmdDir..."
Expand-Archive -Path $zipPath -DestinationPath $nircmdDir -Force
Remove-Item -Path $zipPath -Force

# 1.1 Pre-install MultiMonitorTool utility
$mmtDir = "$toolsDir\multimonitor"
Write-Host "Creating tool directory at $mmtDir..."
New-Item -ItemType Directory -Path $mmtDir -Force | Out-Null

$mmtZipPath = "$mmtDir\multimonitor.zip"
Write-Host "Downloading MultiMonitorTool utility..."
Invoke-WebRequest -Uri "https://www.nirsoft.net/utils/multimonitortool-x64.zip" -OutFile $mmtZipPath -UseBasicParsing

Write-Host "Extracting MultiMonitorTool to $mmtDir..."
Expand-Archive -Path $mmtZipPath -DestinationPath $mmtDir -Force
Remove-Item -Path $mmtZipPath -Force

# 2. Append tools to Machine PATH persistently
Write-Host "Adding tools to persistent system PATH..."
$machinePath = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
$pathsToAdd = @($nircmdDir, $mmtDir)
$modified = $false

foreach ($path in $pathsToAdd) {
    if ($machinePath -notlike "*$path*") {
        $machinePath = "$machinePath;$path"
        $env:Path += ";$path"
        $modified = $true
    }
}

if ($modified) {
    [System.Environment]::SetEnvironmentVariable("Path", $machinePath, "Machine")
    Write-Host "Tools successfully appended to Machine PATH."
} else {
    Write-Host "Tools already present in Machine PATH."
}

# 3. Configure Windows Audio services to start automatically
Write-Host "Configuring Windows Audio services startup to Automatic..."
Set-Service -Name AudioEndpointBuilder -StartupType Automatic
Set-Service -Name Audiosrv -StartupType Automatic

Write-Host "Audio configuration completed successfully."
Stop-Transcript
