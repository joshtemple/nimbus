$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\install-sunshine.log" -Append

Write-Host "Downloading and installing latest official stable Sunshine release from GitHub..."
# Fetch the list of releases to ensure we only get a true, stable, non-prerelease version
$releasesUrl = "https://api.github.com/repos/LizardByte/Sunshine/releases"
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
$releases = Invoke-RestMethod -Uri $releasesUrl -UseBasicParsing

# Filter for the latest true stable release (prerelease = false and draft = false)
$stableRelease = $releases | Where-Object { $_.prerelease -eq $false -and $_.draft -eq $false } | Select-Object -First 1

if (-not $stableRelease) {
    # Fallback to the /latest endpoint if the list query returns nothing
    Write-Warning "Could not retrieve releases list, falling back to /releases/latest endpoint..."
    $stableRelease = Invoke-RestMethod -Uri "https://api.github.com/repos/LizardByte/Sunshine/releases/latest" -UseBasicParsing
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
