$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\install-virtual-display.log" -Append

Write-Host "Creating driver directories..."
New-Item -ItemType Directory -Force -Path "C:\VirtualDisplayDriver"
New-Item -ItemType Directory -Force -Path "C:\IddSampleDriver"
New-Item -ItemType Directory -Force -Path "C:\temp"

# 1. Fetch the stable certified Microsoft-signed Virtual Display Driver release
$downloadUrl = "https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/download/25.5.2/Signed-Driver-v24.12.24-x64.zip"
Write-Host "Downloading signed display driver from $downloadUrl..."
$zipPath = "C:\temp\driver.zip"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
Invoke-WebRequest -Uri $downloadUrl -OutFile $zipPath -UseBasicParsing

Write-Host "Extracting driver zip to C:\VirtualDisplayDriver..."
Expand-Archive -Path $zipPath -DestinationPath "C:\VirtualDisplayDriver" -Force

# 2. Fetch proper nefcon executable to allow creating the software device node
$nefconUrl = "https://github.com/nefarius/nefcon/releases/download/v1.17.40/nefcon_v1.17.40.zip"
Write-Host "Downloading nefcon from $nefconUrl..."
$nefconZip = "C:\temp\nefcon.zip"
Invoke-WebRequest -Uri $nefconUrl -OutFile $nefconZip -UseBasicParsing

Write-Host "Extracting nefcon zip..."
$nefconExtract = "C:\temp\nefcon_ext"
if (Test-Path $nefconExtract) { Remove-Item -Recurse -Force $nefconExtract }
Expand-Archive -Path $nefconZip -DestinationPath $nefconExtract -Force

$x64Nefcon = Get-ChildItem -Path $nefconExtract -Filter "nefconw.exe" -Recurse | Where-Object { $_.FullName -like "*x64*" } | Select-Object -First 1
if ($null -eq $x64Nefcon) {
    $x64Nefcon = Get-ChildItem -Path $nefconExtract -Filter "nefconw.exe" -Recurse | Select-Object -First 1
}
$nefconPath = "C:\VirtualDisplayDriver\nefconw.exe"
Copy-Item -Path $x64Nefcon.FullName -Destination $nefconPath -Force
Write-Host "Copied nefconw.exe to $nefconPath"

# 3. Creating custom configuration files with Apple Silicon resolutions (120Hz)
# Write option.txt for backwards compatibility/alternative drivers
Write-Host "Creating custom configuration files..."
$optionContent = @"
1
3456, 2234, 120
3024, 1964, 120
2560, 1600, 120
1920, 1080, 120
"@
$optionContent | Out-File -FilePath "C:\IddSampleDriver\option.txt" -Encoding ascii -Force
$optionContent | Out-File -FilePath "C:\VirtualDisplayDriver\option.txt" -Encoding ascii -Force

# Write the formal vdd_settings.xml that this modern version expects
$xmlContent = @"
<?xml version="1.0" encoding="utf-8"?>
<vdd_settings>
    <monitors>
        <count>1</count>
    </monitors>
    <gpu>
        <friendlyname>default</friendlyname>
    </gpu>
    <global>
        <g_refresh_rate>120</g_refresh_rate>
    </global>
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
    <options>
        <CustomEdid>false</CustomEdid>
        <PreventSpoof>false</PreventSpoof>
        <EdidCeaOverride>false</EdidCeaOverride>
        <HardwareCursor>true</HardwareCursor>
        <SDR10bit>false</SDR10bit>
        <HDRPlus>false</HDRPlus>
        <logging>false</logging>
        <debuglogging>false</debuglogging> 
    </options>
</vdd_settings>
"@
$xmlPath = "C:\VirtualDisplayDriver\vdd_settings.xml"
if (Test-Path $xmlPath) {
    Set-ItemProperty -Path $xmlPath -Name IsReadOnly -Value $false
}
$xmlContent | Out-File -FilePath $xmlPath -Encoding utf8 -Force

# Mark the files as Read-Only to prevent driver/utility overwrite
Set-ItemProperty -Path "C:\VirtualDisplayDriver\vdd_settings.xml" -Name IsReadOnly -Value $true
Set-ItemProperty -Path "C:\VirtualDisplayDriver\option.txt" -Name IsReadOnly -Value $true
Set-ItemProperty -Path "C:\IddSampleDriver\option.txt" -Name IsReadOnly -Value $true

# 4. Import driver certificates to TrustedPublisher and Root stores to enable silent installation
Write-Host "Importing driver certificates to TrustedPublisher and Root stores..."
Get-ChildItem -Path "C:\VirtualDisplayDriver" -File -Recurse | ForEach-Object {
    $sig = Get-AuthenticodeSignature $_.FullName
    if ($null -ne $sig.SignerCertificate) {
        $cert = $sig.SignerCertificate
        Write-Host "Found certificate for $($_.Name): $($cert.Subject)"
        
        $storeNames = @("TrustedPublisher", "Root")
        foreach ($storeName in $storeNames) {
            $store = New-Object System.Security.Cryptography.X509Certificates.X509Store($storeName, "LocalMachine")
            $store.Open("ReadWrite")
            $store.Add($cert)
            $store.Close()
            Write-Host "Successfully imported certificate to LocalMachine\$storeName"
        }
    }
}

# 5. Locate INF and perform installation using nefconw.exe
$infFile = Get-ChildItem -Path "C:\VirtualDisplayDriver" -Filter "*.inf" -Recurse | Select-Object -First 1
if ($null -eq $infFile) {
    throw "MttVDD.inf not found in extracted files"
}
$infPath = $infFile.FullName
Write-Host "Found driver INF file at: $infPath"

Write-Host "Installing Virtual Display Driver using nefconw.exe..."
$process = Start-Process -FilePath $nefconPath -ArgumentList "install", "`"$infPath`"", "Root\MttVDD" -NoNewWindow -Wait -PassThru
Write-Host "nefconw.exe exit code: $($process.ExitCode)"

Write-Host "Virtual Display Driver installation process finished."
Stop-Transcript
