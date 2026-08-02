$ErrorActionPreference = 'Continue'
Start-Transcript -Path "C:\shrink-image.log" -Append

# Reduce the size of the captured image archive.
#
# The image is billed on its compressed archive size (~14.6 GiB as of 2026-08-02, ~$0.75/month), NOT
# on the 50GB disk. Empty space already compresses to nothing, so shrinking `disk_size` in the Packer
# source would achieve nothing. The two levers that DO work are:
#   1. deleting installer payloads the build leaves behind, and
#   2. zeroing the freed blocks, because deleted-but-nonzero blocks still compress poorly.
#
# Expected recovery is modest -- on the order of $0.10-0.25/month. This exists to ride along with a
# rebake that is happening anyway; it does not justify one on its own.

function Remove-IfPresent {
    param([string]$Path, [string]$Label)
    if (Test-Path $Path) {
        $mb = 0
        try {
            $mb = [math]::Round((Get-ChildItem $Path -Recurse -File -ErrorAction SilentlyContinue |
                    Measure-Object -Property Length -Sum).Sum / 1MB, 1)
        } catch { }
        Remove-Item -Path $Path -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host ("  reclaimed {0,8:N1} MB  {1}" -f $mb, $Label)
    }
}

Write-Host "--- removing build leftovers ---"

# Google's install_gpu_driver.ps1 downloads a ~600MB-1GB NVIDIA package and does not clean up.
Remove-IfPresent "C:\install_gpu_driver.ps1"                "GPU installer script"
Remove-IfPresent "C:\ProgramData\Google\Compute Engine\sysprep\gpu_driver" "GPU driver payload (GCE)"
Get-ChildItem -Path "C:\" -Filter "*.exe" -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match 'nvidia|grid|driver' } |
    ForEach-Object { Remove-IfPresent $_.FullName "stray installer $($_.Name)" }

Remove-IfPresent "C:\temp\driver.zip"      "Virtual Display Driver zip"
Remove-IfPresent "C:\temp\nefcon.zip"      "nefcon zip"
Remove-IfPresent "C:\temp\nefcon_ext"      "nefcon extract dir"

Remove-IfPresent "C:\ProgramData\chocolatey\lib-bkp" "chocolatey backup"
Get-ChildItem -Path "C:\Users\*\AppData\Local\Temp\chocolatey" -Directory -ErrorAction SilentlyContinue |
    ForEach-Object { Remove-IfPresent $_.FullName "chocolatey cache" }

# Windows Update download cache. Safe to clear; Windows repopulates on demand.
Stop-Service -Name wuauserv -Force -ErrorAction SilentlyContinue
Remove-IfPresent "C:\Windows\SoftwareDistribution\Download" "Windows Update cache"
Set-Service -Name wuauserv -StartupType Manual -ErrorAction SilentlyContinue

Remove-IfPresent "$env:TEMP\*"          "user temp"
Remove-IfPresent "C:\Windows\Temp\*"    "windows temp"

# Component store cleanup. /ResetBase makes installed updates permanent (they can no longer be
# uninstalled), which is fine for an image that is rebuilt from scratch rather than patched in place.
Write-Host "--- DISM component cleanup (several minutes) ---"
& dism.exe /Online /Cleanup-Image /StartComponentCleanup /ResetBase /Quiet
Write-Host "  dism exit code: $LASTEXITCODE"

# Zero the free space so deleted blocks compress away in the captured archive. This is the step that
# actually shrinks the image; deleting files alone leaves their old contents on disk as random bytes.
Write-Host "--- zeroing free space ---"
$drive = Get-PSDrive -Name C
$freeMB = [math]::Floor($drive.Free / 1MB)
$targetMB = $freeMB - 2048          # leave 2GB headroom so nothing fails on a full disk
if ($targetMB -gt 0) {
    $zeroFile = "C:\__zerofill.tmp"
    try {
        $buf = New-Object byte[] (1MB)      # already zero-filled
        $fs = [System.IO.File]::Create($zeroFile)
        for ($i = 0; $i -lt $targetMB; $i++) { $fs.Write($buf, 0, $buf.Length) }
        $fs.Flush($true); $fs.Close()
        Write-Host "  wrote ${targetMB} MB of zeros"
    } catch {
        Write-Warning "  zero-fill stopped early: $($_.Exception.Message)"
    } finally {
        Remove-Item $zeroFile -Force -ErrorAction SilentlyContinue
    }
} else {
    Write-Warning "  less than 2GB free; skipping zero-fill"
}

$after = Get-PSDrive -Name C
Write-Host ("--- C: now {0:N1} GB used, {1:N1} GB free ---" -f ($after.Used/1GB), ($after.Free/1GB))
Stop-Transcript
