---
name: debug-vm
description: Localized knowledge document and diagnostic playbook for troubleshooting GCE Windows Server cloud gaming VMs, including audio endpoints, virtual display configurations, and Sunshine streaming status.
---

# Windows VM Remote Diagnostics & Debugging Playbook

This document serves as a specialized agent skill guide for investigating, diagnosing, and inspecting the GCE Windows Server 2022 cloud gaming instance. It introduces the unified `./nimbus.sh debug` diagnostics tool and explains how to read and interpret its outputs.

---

## 1. Remote Security & Execution Contexts

When analyzing remote VM logs or testing commands, it is crucial to understand the distinct execution contexts on Windows:

1.  **Session 0 (WinRM / Elevated Administrator)**:
    *   Commands run over WinRM execute in Session 0.
    *   This is a non-interactive, headless, high-privilege system context.
    *   **Limitation**: Session 0 cannot interact with the user's visible desktop environment (Session 1). Traditional GUI applications started here will run invisibly in the background or hang indefinitely waiting for interactive prompts.
    *   **Limitation**: COM APIs (like WASAPI audio endpoints) are isolated in Session 0, which makes querying the active default audio device using standard Windows CLI cmdlets return empty or misleading results.

2.  **Session 1 (Interactive User Context)**:
    *   This is the interactive console session where the user log-in occurs and Sunshine / Moonlight / Steam streams are rendered.
    *   Standard processes run under the logged-in user context (`josh_temple032`) and are governed by standard User Account Control (UAC).

---

## 2. Using the Unified Diagnostics CLI

To query system health, always leverage the local wrapper `./nimbus.sh debug`, which
resolves the active ephemeral VM public IP from `gcloud compute`, loads the password from
`.password`, and passes the zone/project through for serial-console access.

### A. Machine-readable output — read this first

Every check emits a structured result and the **process exit code is meaningful**:

* exit `0` — no check failed
* exit `1` — at least one check has status `fail`

Add `--json` to get `{"results": [{"check", "status", "detail", "data"}], "ok": bool}`
instead of prose. Prefer this over parsing the human output:

```bash
./nimbus.sh debug all --json | jq -r '.results[] | select(.status=="fail") | .check'
```

Statuses are `ok`, `warn` (degraded but not broken — e.g. no paired Moonlight clients), and
`fail`. Only `fail` affects the exit code.

### B. Subcommands Overview

| Command | Purpose | Output Details |
| :--- | :--- | :--- |
| `./nimbus.sh debug all` | Run full health check suite | Connectivity, audio, display, and Sunshine checks in sequence. |
| `./nimbus.sh debug status` | Check general VM health | WinRM latency, Google guest agent state, and `GCEStartup` task result. |
| `./nimbus.sh debug check-audio` | Inspect the audio subsystem | Audio services, PnP media devices, and a direct WASAPI COM endpoint query. Asserts the Steam Streaming Speakers endpoint exists and is the default render device. |
| `./nimbus.sh debug check-display` | Query active monitors & GPU | Video adapters, PnP displays, and parsed VDD XML config. Asserts an NVIDIA controller and at least one healthy display. |
| `./nimbus.sh debug check-sunshine`| Query Sunshine runtime state | Process (and its **session id**), scheduled task state, `sunshine.conf`, paired client count, and log errors. |
| `./nimbus.sh debug logs <type>` | Retrieve remote log tails | See the log table below. Accepts `--tail N` (default 50). |
| `./nimbus.sh debug run-cmd "<cmd>"`| Arbitrary remote shell runner | Runs raw PowerShell in remote Session 0. Exits nonzero if the remote command does. |
| `./nimbus.sh debug write-file <local> <remote>` | Push a file to the VM | Chunks the upload to stay under the WinRM command-length limit. **Fails loudly** if any chunk fails. |

---

## 3. Playbook: Acting on Failed Checks

The health criteria below are **asserted by the tool** — you do not need to eyeball tables.
Run the check, read the failing `check` names, then follow the matching entry here.

### A. `gce.startup_task` fails
The boot hydration did not complete. `lastResult` should be `0x0`; anything else means the
startup script threw.
```bash
./nimbus.sh debug logs startup --tail 100   # if WinRM is up
./nimbus.sh debug logs serial  --tail 200   # if it is not
```
Look for failures installing the virtual display driver, mounting the expandable VHDX, or
configuring Steam library folders.

### B. `audio.*` fails — Moonlight connects but there is no sound
* `audio.service.*` — `Audiosrv` / `AudioEndpointBuilder` are not running.
* `audio.wasapi` reporting **no render endpoints at all** means the Steam virtual audio
  drivers were never installed. `nimbus-startup.ps1` only installs them when
  `C:\Program Files (x86)\Common Files\Steam\drivers\Windows10\x64\SteamStreamingSpeakers.inf`
  exists — and **Steam does not ship that INF until Remote Play has initialized once**. On a
  fresh image the startup script silently takes its `Write-Warning` branch. Confirm with:
  ```bash
  ./nimbus.sh debug run-cmd "Test-Path 'C:\Program Files (x86)\Common Files\Steam\drivers\Windows10\x64\SteamStreamingSpeakers.inf'"
  ```
  The fix is a human one: launch Steam in the stream so it stages its drivers.
* `audio.steam_speakers` / `audio.default_render` — the endpoint `{a528e7f6-6760-491b-9142-14296d66b8a7}`
  exists but is not the default. `nimbus-startup.ps1` sets this via `nircmd setdefaultsounddevice`
  in the `SetSessionDefaults` task, which only runs in **Session 1**.
* Then check `sunshine.log` for `WASAPI: Failed to initialize` or `audio_sink` errors, which
  mean Sunshine could not bind the playback endpoint.

### C. `display.*` fails — resolution stuck at 1280x800, or capture fails
* `display.gpu` — no NVIDIA controller; the GRID driver install failed (`logs install-nvidia`).
* `display.vdd_adapter` / `display.vdd_settings` — the Virtual Display Driver did not
  instantiate. Remember `pnputil` alone does not create the device node; `nefconw.exe` must
  stage `Root\MttVDD` (see the `access-vm` skill).
* `display.pnp` — no display reporting `OK`, so there is nothing to capture.
* A resolution list missing your client's native mode means `vdd_settings.xml` was
  overwritten — the driver package resets it on extraction unless marked read-only.

### D. `sunshine.process` reports Session 0
This is the classic failure. Sunshine running in Session 0 **cannot capture the desktop or
bind audio**. It must run as the `SunshineInteractive` scheduled task in Session 1; the
`SunshineService` Windows service is deliberately disabled for exactly this reason.

### E. `sunshine.pairing` warns
Zero paired clients means `sunshine_state.json` was not restored from
`gs://<bucket>/sunshine-config.zip`. Moonlight keys its host entry on the server `uniqueid`
stored there, so a fresh identity forces a **manual re-pair** (a human must enter the PIN via
`./nimbus.sh tunnel` → `https://127.0.0.1:47990`).

---

## 4. Retrieving Logs Programmatically

Always use the specialized `logs` command rather than hand-writing `Get-Content` calls.

| Type | Source | Use it for |
| :--- | :--- | :--- |
| `startup` | `C:\nimbus-startup.log` | Boot hydration: RAID, VHDX mount, saves restore, display/audio setup |
| `shutdown` | `C:\nimbus-shutdown.log` | Save compression and GCS sync on the last stop |
| `save-vhdx` | `C:\temp\save-vhdx.log` | The manual game-library persist utility |
| `sunshine` | Sunshine `config\sunshine.log` | Stream bindings and pairing |
| `install-choco` | `C:\install-choco-packages.log` | Packer bake: Chocolatey, Steam, Ludusavi |
| `install-nvidia` | `C:\install-nvidia-grid.log` | Packer bake: GRID driver |
| `install-sunshine` | `C:\install-sunshine.log` | Packer bake: Sunshine installer |
| `install-tools-audio` | `C:\install-tools-audio.log` | Packer bake: NirCmd, MultiMonitorTool, audio services |
| `install-vdd` | `C:\install-virtual-display.log` | Packer bake: virtual display driver + nefcon |
| `gce` | Windows Application event log | GCE metadata script hooks |
| `serial` | `gcloud ... get-serial-port-output` | **Works without WinRM** — see below |

```bash
./nimbus.sh debug logs startup --tail 100
./nimbus.sh debug logs serial --tail 200
```

### The serial console is the escape hatch

Every other log requires a working WinRM session, which requires the `josh_temple032`
account, which is created *by* `nimbus-startup.ps1`. If the startup script fails early, the
log explaining why is unreachable — a circular dependency.

`logs serial` goes through `gcloud` instead of WinRM, needs no public IP and no
credentials, and shows the guest agent's own transcript of the startup script. **Reach for
it first when the VM boots but never becomes reachable.**
