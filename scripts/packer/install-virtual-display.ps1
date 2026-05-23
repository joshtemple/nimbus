$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\install-virtual-display.log" -Append

Write-Host "Creating driver directories..."
New-Item -ItemType Directory -Force -Path "C:\VirtualDisplayDriver"
New-Item -ItemType Directory -Force -Path "C:\IddSampleDriver"
New-Item -ItemType Directory -Force -Path "C:\temp"

Write-Host "Creating configuration files with Apple Silicon resolutions (120Hz)..."
$optionContent = @"
1
3456, 2234, 120
3024, 1964, 120
2560, 1600, 120
1920, 1080, 120
"@
$optionContent | Out-File -FilePath "C:\IddSampleDriver\option.txt" -Encoding ascii -Force
$optionContent | Out-File -FilePath "C:\VirtualDisplayDriver\option.txt" -Encoding ascii -Force

$xmlContent = @"
<?xml version="1.0" encoding="utf-8"?>
<vdd_settings>
    <resolutions>
        <resolution>
            <width>3456</width>
            <height>2234</height>
            <refresh_rate>120</refresh_rate>
        </resolution>
        <resolution>
            <width>3024</width>
            <height>1964</height>
            <refresh_rate>120</refresh_rate>
        </resolution>
        <resolution>
            <width>2560</width>
            <height>1600</height>
            <refresh_rate>120</refresh_rate>
        </resolution>
        <resolution>
            <width>1920</width>
            <height>1080</height>
            <refresh_rate>120</refresh_rate>
        </resolution>
    </resolutions>
</vdd_settings>
"@
$xmlContent | Out-File -FilePath "C:\VirtualDisplayDriver\vdd_settings.xml" -Encoding utf8 -Force

# Mark the files as Read-Only to prevent driver/utility overwrite
Set-ItemProperty -Path "C:\VirtualDisplayDriver\vdd_settings.xml" -Name IsReadOnly -Value $true
Set-ItemProperty -Path "C:\VirtualDisplayDriver\option.txt" -Name IsReadOnly -Value $true
Set-ItemProperty -Path "C:\IddSampleDriver\option.txt" -Name IsReadOnly -Value $true

Write-Host "Fetching latest Virtual Display Driver from GitHub..."
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$githubApiUrl = "https://api.github.com/repos/VirtualDrivers/Virtual-Display-Driver/releases/latest"
$release = Invoke-RestMethod -Uri $githubApiUrl -UseBasicParsing
$asset = $release.assets | Where-Object { $_.name -like "*Driver.Only.zip" -and $_.name -like "*x64*" }

if ($null -eq $asset) {
    # Fallback to a known stable download URL if parsing latest fails
    Write-Warning "Could not find x64 Driver.Only zip in latest release. Trying specific fallback version..."
    $downloadUrl = "https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/download/v2.3.0/VirtualDisplayDriver-x64.Driver.Only.zip"
} else {
    $downloadUrl = $asset.browser_download_url
}

Write-Host "Downloading driver from $downloadUrl..."
$zipPath = "C:\temp\driver.zip"
Invoke-WebRequest -Uri $downloadUrl -OutFile $zipPath -UseBasicParsing

Write-Host "Extracting driver zip to C:\VirtualDisplayDriver..."
Expand-Archive -Path $zipPath -DestinationPath "C:\VirtualDisplayDriver" -Force

# Locate the inf file
$infFile = Get-ChildItem -Path "C:\VirtualDisplayDriver" -Filter "*.inf" -Recurse | Select-Object -First 1
if ($null -eq $infFile) {
    throw "IddSampleDriver.inf not found in extracted files"
}
$infPath = $infFile.FullName
Write-Host "Found driver INF file at: $infPath"

# Check if nefconw.exe exists
$nefcon = Get-ChildItem -Path "C:\VirtualDisplayDriver" -Filter "nefconw.exe" -Recurse | Select-Object -First 1
if ($null -ne $nefcon) {
    $nefconPath = $nefcon.FullName
    Write-Host "Installing driver using nefconw.exe..."
    # Root\MttVDD is the Hardware ID
    Start-Process -FilePath $nefconPath -ArgumentList "install", "`"$infPath`"", "Root\MttVDD" -NoNewWindow -Wait
} else {
    Write-Host "nefconw.exe not found. Falling back to native Windows pnputil.exe..."
    # Install driver package
    pnputil.exe /add-driver $infPath /install
}

Write-Host "Virtual Display Driver installation process finished."
Stop-Transcript
