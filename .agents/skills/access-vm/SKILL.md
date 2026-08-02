---
name: access-vm
description: Programmatically connect to, execute scripts on, and interact with the GCE Windows Server cloud gaming VM, handling UAC loopback blocks and virtual disk mounting in the active user session context.
---

# Windows VM Remote Scripting & Security Context Guide

This guide is a highly valuable, localized "agent skill" document. It explains how to programmatically connect to, run commands on, and manage the Windows Server 2022 Cloud Gaming VM from your local environment (e.g., using python scripts).

---

## 1. Remote Connectivity (WinRM)

The VM is pre-configured with Windows Remote Management (WinRM) over HTTPS on port `5986`.

### Prefer the existing CLI

**Do not hand-roll a `winrm.Session`.** `./nimbus.sh debug` already resolves the VM's
current ephemeral IP from `gcloud`, loads the password, and exposes a remote runner:

```bash
./nimbus.sh debug run-cmd "Get-Service SunshineService | Format-List | Out-String"
./nimbus.sh debug write-file ./local-script.ps1 'C:\temp\script.ps1'
```

The IP changes on every boot and the password is never a literal — both are resolved at
call time. Any snippet in this document that shows a hardcoded host or credential is wrong
by construction.

### If you genuinely need a raw session

Resolve both values instead of hardcoding them:

```python
import os, subprocess, winrm

host = subprocess.run(
    ["gcloud", "compute", "instances", "describe", "nimbus-spot-rig",
     "--zone", os.environ["NIMBUS_ZONE"], "--project", "nimbus-rig",
     "--format", "get(networkInterfaces[0].accessConfigs[0].natIP)"],
    capture_output=True, text=True, check=True).stdout.strip()

# Never inline the password. `./nimbus.sh debug` exports NIMBUS_PASSWORD for you,
# resolving it from the macOS keychain (service "nimbus-vm") with the gitignored
# .password file as a fallback.
password = os.environ["NIMBUS_PASSWORD"]

session = winrm.Session(
    f'https://{host}:5986/wsman',
    auth=("josh_temple032", password),
    server_cert_validation='ignore'
)
```

> The admin username is `josh_temple032`, but that account is created by
> `nimbus-startup.ps1`. A **freshly baked Packer image has only `Administrator`** — pass
> `--username Administrator` when debugging an image that has not run the startup script.

---

## 2. Crucial Security Contexts (Elevated vs. Unelevated)

When writing automation scripts for the VM, you must navigate a critical security distinction:

1.  **WinRM Context (Elevated Administrator / Session 0)**:
    *   Any command run directly via `session.run_ps()` executes in a non-interactive, elevated Administrator context (Session 0).
    *   This context has full system rights, meaning file writes to `C:\`, formatting disks, and system changes succeed.
    *   However, it **cannot** interact with the user's visible desktop (Session 1), and virtual disk drives mounted in this context are isolated.
2.  **Interactive User Context (Session 1)**:
    *   The user's active game stream (Moonlight/Sunshine) and standard desktop apps (like Steam) run in **Session 1** (the interactive console session).
    *   Processes started normally by the user run **unelevated** (restricted user token under Windows User Account Control - UAC).

---

## 3. The Scheduled Task Technique (Solving the Session Gap)

Because you cannot launch GUI/interactive applications or run unelevated tests directly from WinRM, you must utilize **Windows Task Scheduler** to bridge the gap.

### A. Launching GUI Applications in Session 1 (Interactive / Unelevated)
To launch a GUI program (like Steam) so it actually opens on the user's stream in Session 1:

```powershell
# Create a one-shot task to launch Steam under the user's interactive context
$action = New-ScheduledTaskAction -Execute "C:\Program Files (x86)\Steam\steam.exe"
$principal = New-ScheduledTaskPrincipal -UserId "josh_temple032" -LogonType Interactive
Register-ScheduledTask -TaskName "StartSteamInteractive" -Action $action -Principal $principal -Force | Out-Null

Start-ScheduledTask -TaskName "StartSteamInteractive"
Start-Sleep -Seconds 5
Unregister-ScheduledTask -TaskName "StartSteamInteractive" -Confirm:$false | Out-Null
```

### B. Mounting Virtual Disks (VHDX) in Elevated User Context (Bypassing UAC Blocks)
If a virtual disk (expandable `.vhdx`) is mounted globally by `SYSTEM`, Windows kernel UAC filters block standard/unelevated user processes (like Steam) from expanding/writing to it, raising a **"Disk write error"**.

To resolve this, the VHDX **must** be mounted under the active user's elevated security context using `-RunLevel Highest`:

```powershell
# Create a script file on the VM.
# NOTE: the VHDX lives at D:\nimbus\steam-library.vhdx (not D:\), matching
# nimbus-startup.ps1, nimbus-shutdown.ps1, and save-vhdx.ps1.
$mountScript = @"
Dismount-DiskImage -ImagePath "D:\nimbus\steam-library.vhdx" -ErrorAction SilentlyContinue
Mount-DiskImage -ImagePath "D:\nimbus\steam-library.vhdx" -PassThru
Get-DiskImage -ImagePath "D:\nimbus\steam-library.vhdx" | Get-Disk | Get-Partition | Where-Object { `$_.PartitionNumber -ne `$null } | Select-Object -First 1 | Set-Partition -NewDriveLetter E -ErrorAction SilentlyContinue
icacls.exe E:\ /grant "josh_temple032:(OI)(CI)F" /T /Q
icacls.exe E:\SteamLibrary /grant "josh_temple032:(OI)(CI)F" /T /Q
"@
$mountScript | Set-Content -Path "C:\temp\mount-vhdx.ps1" -Force

# Register and trigger elevated mounting task in user session
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -File C:\temp\mount-vhdx.ps1"
$principal = New-ScheduledTaskPrincipal -UserId "josh_temple032" -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName "UserVHDXMount" -Action $action -Principal $principal -Force | Out-Null

Start-ScheduledTask -TaskName "UserVHDXMount"
Start-Sleep -Seconds 5
Unregister-ScheduledTask -TaskName "UserVHDXMount" -Confirm:$false | Out-Null
```

---

## 4. Programmatic Virtual Device Node Staging (UMDF Drivers)

On headless Windows Server environments, software-only (root-enumerated) drivers (such as Virtual Display Drivers, virtual audio loops, or virtual gamepads) require special handling:
*   **Avoid pnputil-only installs**: Staging a driver using `pnputil.exe /add-driver <inf> /install` only registers the driver in the system store; it **does not create the virtual device instance**. No monitor or hardware adapter will appear.
*   **The nefcon / devcon Requirement**: You must explicitly instantiate a root-enumerated software device node using a specialized tool like **Nefcon** (`nefconw.exe`) with the target Hardware ID (e.g., `Root\MttVDD`):
    ```powershell
    & "C:\VirtualDisplayDriver\nefconw.exe" install "C:\VirtualDisplayDriver\MttVDD.inf" "Root\MttVDD"
    ```
*   **Registry Config Pathing**: The User-Mode Driver Framework (UMDF) hosts the driver DLL under `WUDFHost.exe`, whose working directory is `C:\Windows\System32`. If the driver supports custom resolutions via a configuration file (like `vdd_settings.xml`), you must set a registry key instructing the driver where to look, otherwise it falls back to parsing `System32`:
    ```powershell
    New-Item -Path "HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver" -Force | Out-Null
    New-ItemProperty -Path "HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver" -Name "vddpath" -Value "C:\VirtualDisplayDriver\" -PropertyType String -Force | Out-Null
    ```
    > **Known gap:** `scripts/packer/install-virtual-display.ps1` does *not* currently set
    > this key. Verify it with `./nimbus.sh debug check-display` before assuming the
    > driver is reading `vdd_settings.xml` from the expected location.
*   **Setting Virtual Display as Primary Display**: When multiple displays are connected (the baseline headless display plus the virtual monitor), Windows will prioritize the baseline display as primary (coordinates `0, 0`). To force Windows and streaming applications (like Sunshine) to capture the virtual monitor, it must be designated as the Primary Display. Direct display configuration changes require interactive context Session 1. You can automate this by registering a one-shot task to execute NirSoft's `MultiMonitorTool.exe`:
    ```powershell
    # MultiMonitorTool is baked into the image at C:\nimbus\tools\multimonitor\ by
    # install-tools-audio.ps1; nimbus-startup.ps1 falls back to C:\temp\multimonitor\
    # and re-downloads only if the baked copy is missing.
    $action = New-ScheduledTaskAction -Execute "C:\nimbus\tools\multimonitor\MultiMonitorTool.exe" -Argument "/SetPrimary \\.\DISPLAY6"
    $principal = New-ScheduledTaskPrincipal -UserId "josh_temple032" -LogonType Interactive
    Register-ScheduledTask -TaskName "SetDisplay6Primary" -Action $action -Principal $principal -Force | Out-Null
    Start-ScheduledTask -TaskName "SetDisplay6Primary"
    ```

---

## 5. Key Lessons Learned

*   **WinRM Command Line Length Limits**: PowerShell script blocks passed to `pywinrm`'s `session.run_ps()` are marshaled as long encoded arguments. If a script block is too large, WinRM fails with the silent error: `"The command line is too long."` Keep remote script payloads concise, or write them to a local `.ps1` file on the VM first and execute the path directly.
*   **WinRM Session 0 GUI Hangs**: Running full application installer executables (like standard `.exe` installers) directly via WinRM frequently hangs forever. This is because they run under non-interactive **Session 0** and wait indefinitely for driver signing confirmation dialogs or administrative UAC pop-ups that cannot be rendered. Always perform silent, headless extractions or CLI-driven, non-interactive installations.
*   **Post-Decompression File Overwrites**: Decompressing or updating driver packages (e.g., extracting updated ZIPs) will silently overwrite custom XML files (like `vdd_settings.xml`) back to default driver settings. Proactively write configuration files *after* the extraction, and apply the read-only file attribute to lock them down:
    ```powershell
    Set-ItemProperty -Path "C:\VirtualDisplayDriver\vdd_settings.xml" -Name IsReadOnly -Value $true
    ```
*   **Do not pipe to custom logging functions**: PowerShell functions require `[Parameter(ValueFromPipeline=$true)]` inside a `process {}` block to read piped output.
*   **Steam config paths**: In modern Steam versions, `libraryfolders.vdf` is loaded from `C:\Program Files (x86)\Steam\steamapps\libraryfolders.vdf` rather than the legacy `config\` directory. Always write to both paths to guarantee compatibility.
*   **Avoid C:\ Root writes in tests**: Standard user interactive tasks will fail to write test output logs to `C:\` root. Always target `C:\temp\` or the user's home directory.
