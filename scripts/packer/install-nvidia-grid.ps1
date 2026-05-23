$ErrorActionPreference = 'Stop'
Start-Transcript -Path "C:\install-nvidia-grid.log" -Append

Write-Host "Starting NVIDIA GRID Driver installation..."

# Download official Google GPU installer script
$Url = "https://raw.githubusercontent.com/GoogleCloudPlatform/compute-gpu-installation/main/windows/install_gpu_driver.ps1"
$LocalPath = "C:\install_gpu_driver.ps1"

Write-Host "Downloading Google GPU installation script from $Url..."
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Invoke-WebRequest -Uri $Url -OutFile $LocalPath -UseBasicParsing

Write-Host "Executing GPU driver installation script..."
# Run the installation script. The script downloads the driver and executes the installer silently.
# Note: Google's script automatically detects L4 and installs the appropriate GRID driver.
& $LocalPath

Write-Host "NVIDIA GRID Driver installation completed."
Stop-Transcript
