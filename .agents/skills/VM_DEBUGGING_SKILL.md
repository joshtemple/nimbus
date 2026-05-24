---
name: VM_DEBUGGING_SKILL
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

To query system health, always leverage the local wrapper `./nimbus.sh debug` which dynamically pulls the active ephemeral VM public IP from `gcloud compute` and credentials from `.password`.

### A. Subcommands Overview

| Command | Purpose | Output Details |
| :--- | :--- | :--- |
| `./nimbus.sh debug all` | Run full health check suite | Performs connectivity, audio, display, and Sunshine checks in sequence. |
| `./nimbus.sh debug status` | Check general VM health | Verifies WinRM connection ping latency, GCE Agent status, and `GCEStartup` scheduler task history. |
| `./nimbus.sh debug check-audio` | Inspect the audio subsystem | Returns active Windows audio services, PnP media devices, and executes a direct WASAPI COM query. |
| `./nimbus.sh debug check-display` | Query active monitors & GPU | Displays active video adapters, plug-and-play displays, and parsed VDD XML config parameters. |
| `./nimbus.sh debug check-sunshine`| Query Sunshine runtime state | Shows Sunshine processes, service state, `sunshine.conf` properties, and warns about binding errors. |
| `./nimbus.sh debug logs <type>` | Retrieve remote log tails | Fetches specific log tails (`startup`, `shutdown`, `sunshine`, or `gce` events) up to an optional `--tail` length. |
| `./nimbus.sh debug run-cmd "<cmd>"`| Arbitrary remote shell runner | Runs any raw PowerShell command in remote Session 0 and displays STDOUT/STDERR outputs. |

---

## 3. Playbook: Interpreting Diagnostics

### A. Diagnosing GCEStartup Task & Lifecycle Logs
If the workstation did not hydrate or configure properly on boot:
1.  Run `./nimbus.sh debug status` to check the `GCEStartup` scheduled task status.
    *   **Healthy State**: State should be `Ready` or `Running`. `LastResult` should be `0x0` (success).
2.  If the result is non-zero (e.g. `0x1`), view the startup log tail:
    ```bash
    ./nimbus.sh debug logs startup --tail 100
    ```
    Look for errors installing virtual display drivers, mounting the expandable VHDX game binary drive, or configuring Steam folders.

### B. Diagnosing Audio & Stream Muteness
If Moonlight connects but there is no sound on the streaming client:
1.  Run `./nimbus.sh debug check-audio`.
2.  Inspect the **Audio Services Status**:
    *   **Healthy State**: Both `Audiosrv` (Windows Audio) and `AudioEndpointBuilder` (Windows Audio Endpoint Builder) must be `Running`.
3.  Inspect the **WASAPI Active Endpoints (Direct COM Query)**:
    *   **Healthy State**: The Steam Streaming Speakers device ID `{a528e7f6-6760-491b-9142-14296d66b8a7}` must be listed under Render Endpoints.
    *   **Healthy State**: `Default Render Device` must match that Steam Streaming Speakers device ID.
4.  Run `./nimbus.sh debug check-sunshine`.
    *   Check for log errors like `WASAPI: Failed to initialize...` or `audio_sink` errors, which mean Sunshine failed to bind to the active playback endpoint.

### C. Diagnosing Display & Stream Resolution issues
If the host resolution is stuck at `1280x800` or fails to capture:
1.  Run `./nimbus.sh debug check-display`.
2.  Inspect **Video Controllers**:
    *   **Healthy State**: There must be an active NVIDIA L4 controller listed alongside the Virtual Display Driver (VDD) hardware adapter.
3.  Inspect **PnP Display Devices**:
    *   **Healthy State**: At least one display must have a status of `OK`.
4.  Inspect **Virtual Display Driver (VDD) Settings File**:
    *   **Healthy State**: Monitor count should be `1` (or more if multiple virtual displays are configured).
    *   The `Configured Resolutions` list must include your client device's native resolution and target refresh rate (e.g., `3456x2234 @ 120Hz` or `2560x1600 @ 120Hz`).

---

## 4. Retrieving Logs Programmatically
Always use the specialized `logs` command rather than manually executing `Get-Content` commands:
*   View Sunshine Service boot bindings and stream pairings:
    ```bash
    ./nimbus.sh debug logs sunshine --tail 50
    ```
*   View what occurred during the last VM shutdown cycle (such as save files compression and GCS sync):
    ```bash
    ./nimbus.sh debug logs shutdown --tail 80
    ```
*   View GCE Metadata script hooks and service logs:
    ```bash
    ./nimbus.sh debug logs gce --tail 30
    ```
