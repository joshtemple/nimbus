$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\install-sunshine.log" -Append

# Pinned rather than "latest stable": Sunshine is the single component whose behaviour most directly
# determines whether a session works, and resolving it at bake time made the image non-reproducible.
# Bump this deliberately and re-verify streaming after doing so.
$SunshineTag = "v2026.516.143833"  # pinned 2026-08-02

Write-Host "Downloading Sunshine $SunshineTag from GitHub..."
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
try {
    $stableRelease = Invoke-RestMethod -Uri "https://api.github.com/repos/LizardByte/Sunshine/releases/tags/$SunshineTag" -UseBasicParsing
} catch {
    throw "Pinned Sunshine release $SunshineTag could not be fetched: $($_.Exception.Message)"
}

# The installer assets can have varied casing (e.g. 'Sunshine-Windows-AMD64-installer.exe' or 'sunshine-windows-amd64-installer.exe')
$asset = $stableRelease.assets | Where-Object { $_.name -like "*Windows*installer.exe" -or $_.name -like "*Windows*AMD64*.exe" } | Select-Object -First 1

if ($asset) {
    $downloadUrl = $asset.browser_download_url
    $tempInstaller = "$env:TEMP\sunshine-installer.exe"
    Write-Host "Downloading Sunshine ($($stableRelease.tag_name)) from $downloadUrl..."
    Invoke-WebRequest -Uri $downloadUrl -OutFile $tempInstaller -UseBasicParsing
    
    Write-Host "Running Sunshine silent installer..."
    $proc = Start-Process -FilePath $tempInstaller -ArgumentList "/S" -PassThru -Wait
    if ($proc.ExitCode -eq 0) {
        Write-Host "Sunshine ($($stableRelease.tag_name)) installed successfully!"
    } else {
        Write-Error "Sunshine installation exited with code $($proc.ExitCode)"
    }
    Remove-Item $tempInstaller -Force -ErrorAction SilentlyContinue
} else {
    Write-Error "Could not find a valid Windows installer asset in the stable Sunshine release."
}

Stop-Transcript
