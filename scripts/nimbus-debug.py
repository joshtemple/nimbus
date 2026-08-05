#!/usr/bin/env python3
"""Project Nimbus ephemeral workstation diagnostics.

Every check emits a structured result (ok / warn / fail) so callers can branch on
the process exit code instead of parsing prose. Use --json for machine-readable
output.
"""
import sys
import os
import json
import argparse
import time
import base64
import shutil
import textwrap
import subprocess

# Color/Symbol definitions for a premium CLI look
C_RESET = "\033[0m"
C_BLUE = "\033[1;34m"
C_GREEN = "\033[1;32m"
C_YELLOW = "\033[1;33m"
C_RED = "\033[1;31m"
C_CYAN = "\033[1;36m"
C_BOLD = "\033[1m"

SYM_INFO = f"{C_BLUE}[INFO]{C_RESET}"
SYM_SUCCESS = f"{C_GREEN}[✓]{C_RESET}"
SYM_WARNING = f"{C_YELLOW}[!]{C_RESET}"
SYM_ERROR = f"{C_RED}[✗]{C_RESET}"

# Sunshine must bind the Steam Streaming Speakers as the default render device or the Moonlight
# stream is silent. Identify it by endpoint name: the endpoint GUID is generated per install, so a
# hardcoded one fails on every VM but the machine it was read off.
STEAM_SPEAKERS_ENDPOINT = "(steam streaming speakers)"

# Marker used to separate a PowerShell payload's JSON result from any stray host
# output (Write-Host, warnings) that lands on the same stream.
JSON_MARKER = "###NIMBUS_JSON###"

OK, WARN, FAIL = "ok", "warn", "fail"

# 1. Self-check for pywinrm dependency
try:
    import winrm
except ImportError:
    print(f"{SYM_ERROR} The 'pywinrm' package is not installed.", file=sys.stderr)
    print("Please install it locally using your package manager:", file=sys.stderr)
    print("  uv sync   (or: pip install pywinrm)\n", file=sys.stderr)
    sys.exit(1)


class Reporter:
    """Collects check results and renders them as text or JSON."""

    def __init__(self, as_json=False):
        self.as_json = as_json
        self.results = []

    def header(self, title):
        if not self.as_json:
            print(f"\n{C_CYAN}{C_BOLD}=== {title} ==={C_RESET}")

    def sub_header(self, subtitle):
        if not self.as_json:
            print(f"\n{C_BOLD}--- {subtitle} ---{C_RESET}")

    def info(self, message):
        if not self.as_json:
            print(f"{SYM_INFO} {message}")

    def detail(self, text):
        """Free-form supporting output, shown only in text mode."""
        if self.as_json or not text:
            return
        if not isinstance(text, str):
            text = json.dumps(text, indent=2)
        if text.strip():
            print(text.strip())

    def record(self, check, status, detail, data=None):
        self.results.append(
            {"check": check, "status": status, "detail": detail, "data": data or {}}
        )
        if self.as_json:
            return
        symbol = {OK: SYM_SUCCESS, WARN: SYM_WARNING, FAIL: SYM_ERROR}[status]
        print(f"{symbol} {check}: {detail}")

    @property
    def failed(self):
        return any(r["status"] == FAIL for r in self.results)

    def finish(self):
        if self.as_json:
            json.dump({"results": self.results, "ok": not self.failed}, sys.stdout, indent=2)
            sys.stdout.write("\n")
        return 1 if self.failed else 0


def as_list(value):
    """PowerShell's ConvertTo-Json unwraps single-element arrays. Re-wrap them."""
    if value is None:
        return []
    return value if isinstance(value, list) else [value]


def as_text_list(value):
    """as_list, but tolerant of PowerShell serializing decorated strings as objects.

    A string carrying note properties (Get-Content attaches ReadCount) round-trips through
    ConvertTo-Json as a dict, which then blows up any downstream str.join.
    """
    items = []
    for item in as_list(value):
        if isinstance(item, dict):
            item = item.get("value", item.get("Value")) or json.dumps(item)
        items.append(item if isinstance(item, str) else str(item))
    return items


def clean_stderr(text):
    """Drop PowerShell's CLIXML stream when it carries only progress records.

    pywinrm surfaces the serialized progress stream on stderr, which otherwise
    reads as an error on every successful command.
    """
    if not text or not text.lstrip().startswith("#< CLIXML"):
        return text
    # Anything other than progress objects is a genuine error worth surfacing.
    if 'S="Error"' in text or 'S="Warning"' in text:
        return text
    return ""


def run_ps(session, cmd_string):
    try:
        res = session.run_ps(cmd_string)
        stdout = res.std_out.decode("utf-8", errors="ignore")
        stderr = clean_stderr(res.std_err.decode("utf-8", errors="ignore"))
        return stdout, stderr, res.status_code
    except Exception as e:
        return "", str(e), -1


def run_ps_json(session, cmd_string):
    """Run a payload that prints JSON_MARKER followed by a JSON document.

    Returns (parsed_or_None, raw_stdout, stderr).
    """
    stdout, stderr, _ = run_ps(session, cmd_string)
    if JSON_MARKER not in stdout:
        return None, stdout, stderr
    blob = stdout.split(JSON_MARKER, 1)[1].strip()
    try:
        return json.loads(blob), stdout, stderr
    except json.JSONDecodeError as e:
        return None, stdout, f"{stderr}\nJSON decode failed: {e}"


def write_remote_file(session, remote_path, content):
    """Write a text block to the VM in small base64 batches.

    WinRM fails with 'The command line is too long.' on large script blocks, so
    the payload is chunked. Raises on failure -- callers must not report success
    unconditionally.
    """
    escaped = remote_path.replace("'", "''")
    # Split-Path of a path at a drive root (C:\foo.ps1) yields 'C:\', which New-Item cannot create --
    # it fails with CreateDirectoryArgumentError. Only create the parent when there is a real one.
    _, err, code = run_ps(
        session,
        f"$p = Split-Path '{escaped}'; "
        f"if ($p -and -not (Test-Path -LiteralPath $p)) {{ New-Item -ItemType Directory -Path $p -Force | Out-Null }}",
    )
    if code != 0:
        raise RuntimeError(f"could not create remote directory for {remote_path}: {err}")

    _, err, code = run_ps(session, f"Set-Content -Path '{escaped}' -Value '' -Force")
    if code != 0:
        raise RuntimeError(f"could not create remote file {remote_path}: {err}")

    def flush(lines):
        batch_str = "\n".join(lines) + "\n"
        b64 = base64.b64encode(batch_str.encode("utf-8")).decode("utf-8")
        cmd = f"""
        $b64 = '{b64}'
        $bytes = [System.Convert]::FromBase64String($b64)
        $text = [System.Text.Encoding]::UTF8.GetString($bytes)
        Add-Content -Path '{escaped}' -Value $text -NoNewline
        """
        _, err, code = run_ps(session, cmd)
        if code != 0:
            raise RuntimeError(f"chunk write to {remote_path} failed: {err}")

    batch, batch_len = [], 0
    for line in content.splitlines():
        if batch_len + len(line) > 1000:
            flush(batch)
            batch, batch_len = [], 0
        batch.append(line)
        batch_len += len(line) + 1
    if batch:
        flush(batch)


# --- Diagnostics ------------------------------------------------------------

STATUS_PS = f"""
$task = Get-ScheduledTask -TaskName 'GCEStartup' -ErrorAction SilentlyContinue
$info = $null
if ($task) {{ $info = Get-ScheduledTaskInfo -TaskName 'GCEStartup' -ErrorAction SilentlyContinue }}
# Current GCE Windows images ship GCEAgent disabled and let GCEAgentManager
# supervise the guest agent plugins, so collect both rather than assuming one.
$agents = @(Get-Service -Name GCEAgent, GCEAgentManager -ErrorAction SilentlyContinue |
    ForEach-Object {{ [PSCustomObject]@{{ name = $_.Name; status = "$($_.Status)" }} }})
$out = [PSCustomObject]@{{
    time        = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss K')
    taskPresent = [bool]$task
    taskState   = if ($task) {{ "$($task.State)" }} else {{ $null }}
    lastRun     = if ($info) {{ $info.LastRunTime.ToString('yyyy-MM-dd HH:mm:ss') }} else {{ $null }}
    lastResult  = if ($info) {{ "0x" + $info.LastTaskResult.ToString("X") }} else {{ $null }}
    agents      = $agents
}}
Write-Output "{JSON_MARKER}"
$out | ConvertTo-Json -Compress -Depth 4
"""


def diag_status(session, rep):
    """Baseline connectivity plus GCE lifecycle state. Returns False if unreachable."""
    rep.header("VM Connectivity & Baseline Diagnostics")

    start_time = time.time()
    data, raw, stderr = run_ps_json(session, STATUS_PS)
    latency = (time.time() - start_time) * 1000

    if data is None:
        rep.record(
            "winrm.connectivity",
            FAIL,
            f"WinRM unreachable or returned no parseable result: {(stderr or raw or '').strip()[:200]}",
        )
        return False

    rep.record(
        "winrm.connectivity",
        OK,
        f"responsive ({latency:.0f}ms), VM time {data.get('time')}",
        {"latency_ms": round(latency, 1)},
    )

    last_result = data.get("lastResult")
    if not data.get("taskPresent"):
        rep.record("gce.startup_task", FAIL, "GCEStartup scheduled task not found")
    elif last_result == "0x0":
        rep.record(
            "gce.startup_task",
            OK,
            f"state={data.get('taskState')} lastResult=0x0 lastRun={data.get('lastRun')}",
            {"state": data.get("taskState"), "last_run": data.get("lastRun")},
        )
    elif data.get("taskState") == "Running":
        rep.record("gce.startup_task", WARN, "GCEStartup still running (VM is hydrating)")
    else:
        rep.record(
            "gce.startup_task",
            FAIL,
            f"GCEStartup lastResult={last_result} (expected 0x0) -- see: logs startup",
            {"last_result": last_result},
        )

    # The guest agent is what executes the shutdown script, so at least one of the
    # pair must be running or saves never get backed up to GCS.
    agents = {a["name"]: a["status"] for a in as_list(data.get("agents"))}
    running = [name for name, status in agents.items() if status == "Running"]
    summary = ", ".join(f"{n}={s}" for n, s in agents.items()) or "none installed"
    if running:
        rep.record("gce.agent", OK, summary, {"agents": agents})
    else:
        rep.record(
            "gce.agent",
            FAIL,
            f"no Google guest agent running ({summary}) -- the shutdown script will not run",
            {"agents": agents},
        )

    return True


# The WASAPI endpoint list is only reachable through COM. Session 0 isolation
# makes the standard cmdlets return misleading results, so this drops to a C#
# shim that prints a parseable line protocol.
WASAPI_CSHARP = textwrap.dedent(
    """
    $code = @"
    using System;
    using System.Runtime.InteropServices;

    namespace WASAPIDiag {
        // [PreserveSig] is required: without it .NET treats the int return as an
        // HRESULT and throws, so the explicit hr checks below never execute.
        [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDeviceEnumerator {
            [PreserveSig] int EnumAudioEndpoints(int d, int s, out IMMDeviceCollection pp);
            [PreserveSig] int GetDefaultAudioEndpoint(int d, int r, out IMMDevice pp);
            [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice pp);
        }

        [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDeviceCollection {
            [PreserveSig] int GetCount(out uint c);
            [PreserveSig] int Item(uint n, out IMMDevice pp);
        }

        [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDevice {
            [PreserveSig] int Activate(ref Guid iid, int cls, IntPtr p, out IntPtr ppv);
            [PreserveSig] int OpenPropertyStore(int stgm, out IntPtr prop);
            [PreserveSig] int GetId(out IntPtr id);
            [PreserveSig] int GetState(out uint state);
        }

        [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
        class MMDeviceEnumerator {}

        public class AudioCheck {
            public static void Run() {
                try {
                    var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumerator();
                    IMMDeviceCollection collection;
                    int hr = enumerator.EnumAudioEndpoints(0, 0xF, out collection);
                    if (hr != 0) { Console.WriteLine("ERR|EnumAudioEndpoints 0x" + hr.ToString("X")); return; }

                    uint count;
                    collection.GetCount(out count);
                    Console.WriteLine("COUNT|" + count);
                    for (uint i = 0; i < count; i++) {
                        IMMDevice device;
                        collection.Item(i, out device);
                        IntPtr idPtr;
                        device.GetId(out idPtr);
                        string id = Marshal.PtrToStringUni(idPtr);
                        Marshal.FreeCoTaskMem(idPtr);
                        uint state;
                        device.GetState(out state);
                        string stateStr = "Unknown";
                        if (state == 1) stateStr = "Active";
                        else if (state == 2) stateStr = "Disabled";
                        else if (state == 4) stateStr = "NotPresent";
                        else if (state == 8) stateStr = "Unplugged";
                        Console.WriteLine("EP|" + id + "|" + stateStr);
                    }

                } catch (Exception ex) { Console.WriteLine("ERR|" + ex.Message); return; }

                // Queried separately: with no endpoints installed this legitimately
                // fails, and that must not discard the enumeration results above.
                try {
                    var enumerator2 = (IMMDeviceEnumerator)new MMDeviceEnumerator();
                    IMMDevice defaultDevice;
                    int hr2 = enumerator2.GetDefaultAudioEndpoint(0, 0, out defaultDevice);
                    if (hr2 != 0 || defaultDevice == null) {
                        Console.WriteLine("DEFAULT|none");
                    } else {
                        IntPtr idPtr;
                        defaultDevice.GetId(out idPtr);
                        Console.WriteLine("DEFAULT|" + Marshal.PtrToStringUni(idPtr));
                        Marshal.FreeCoTaskMem(idPtr);
                    }
                } catch (Exception ex) { Console.WriteLine("DEFAULT|none"); Console.WriteLine("NOTE|" + ex.Message); }
            }
        }
    }
    "@
    Add-Type -TypeDefinition $code -ErrorAction SilentlyContinue
    [WASAPIDiag.AudioCheck]::Run()

    # WASAPI exposes only opaque endpoint IDs, and those GUIDs are generated per install -- they are
    # not stable across VMs. Emit the PnP friendly names alongside so checks can match on the device
    # rather than on a GUID that changes every bake.
    Get-PnpDevice -Class AudioEndpoint -ErrorAction SilentlyContinue | ForEach-Object {
        # Deliberately not -replace: this payload is a plain (non-raw) Python string, so regex
        # backslashes would need quadrupling to survive the trip and otherwise reach PowerShell as an
        # invalid escape plus a dangling one. The endpoint ID is simply the last path segment.
        $epId = $_.InstanceId.Substring($_.InstanceId.LastIndexOf('\\') + 1)
        Write-Output ("NAME|" + $epId + "|" + $_.FriendlyName)
    }
    """
).strip()

AUDIO_SERVICES_PS = f"""
$svcs = @(Get-Service -Name Audiosrv, AudioEndpointBuilder -ErrorAction SilentlyContinue |
    ForEach-Object {{ [PSCustomObject]@{{ name = $_.Name; status = "$($_.Status)" }} }})
$pnp = @(Get-PnpDevice -Class Media -ErrorAction SilentlyContinue |
    ForEach-Object {{ [PSCustomObject]@{{ name = $_.FriendlyName; status = "$($_.Status)" }} }})
Write-Output "{JSON_MARKER}"
[PSCustomObject]@{{ services = $svcs; media = $pnp }} | ConvertTo-Json -Compress -Depth 4
"""


def diag_audio(session, rep):
    rep.header("Audio Subsystem Diagnostics")

    data, raw, stderr = run_ps_json(session, AUDIO_SERVICES_PS)
    if data is None:
        rep.record("audio.services", FAIL, f"could not query audio services: {(stderr or raw)[:200]}")
    else:
        services = {s["name"]: s["status"] for s in as_list(data.get("services"))}
        for name in ("Audiosrv", "AudioEndpointBuilder"):
            status = services.get(name)
            if status == "Running":
                rep.record(f"audio.service.{name}", OK, "running")
            else:
                rep.record(
                    f"audio.service.{name}",
                    FAIL,
                    f"expected Running, got {status or 'not installed'}",
                )
        media = as_list(data.get("media"))
        rep.detail("Media devices: " + (", ".join(f"{m['name']} ({m['status']})" for m in media) or "none"))

    # WASAPI endpoint enumeration has to run from a file: the C# payload exceeds
    # the WinRM command-line length limit when inlined.
    rep.sub_header("WASAPI Active Endpoints (Direct COM Query)")
    remote_script = "C:\\temp\\wasapi_diag.ps1"
    try:
        write_remote_file(session, remote_script, WASAPI_CSHARP)
    except RuntimeError as e:
        rep.record("audio.wasapi", FAIL, f"could not stage WASAPI probe: {e}")
        return

    stdout, stderr, _ = run_ps(session, f"& '{remote_script}'")
    endpoints, default_id, errors, notes, names = [], None, [], [], {}
    enumerated = False
    for line in stdout.splitlines():
        line = line.strip()
        if line.startswith("COUNT|"):
            enumerated = True
        elif line.startswith("EP|"):
            _, dev_id, state = line.split("|", 2)
            endpoints.append({"id": dev_id, "state": state})
        elif line.startswith("DEFAULT|"):
            default_id = line.split("|", 1)[1]
            if default_id == "none":
                default_id = None
        elif line.startswith("NAME|"):
            parts = line.split("|", 2)
            if len(parts) == 3:
                names[parts[1].strip().lower()] = parts[2].strip()
        elif line.startswith("ERR|"):
            errors.append(line.split("|", 1)[1])
        elif line.startswith("NOTE|"):
            notes.append(line.split("|", 1)[1])

    if errors or not enumerated:
        rep.record(
            "audio.wasapi",
            FAIL,
            f"endpoint enumeration failed: {'; '.join(errors) or (stderr or 'no result returned').strip()[:200]}",
        )
        return

    rep.detail("\n".join(f"  {e['id']} ({e['state']})" for e in endpoints))
    if endpoints:
        rep.record(
            "audio.wasapi",
            OK,
            f"{len(endpoints)} render endpoint(s) enumerated",
            {"endpoints": endpoints},
        )
    else:
        rep.record(
            "audio.wasapi",
            FAIL,
            "no render endpoints present at all -- the stream will be silent"
            + (f" ({notes[0]})" if notes else ""),
            {"endpoints": []},
        )

    steam_ep = next(
        (e for e in endpoints if STEAM_SPEAKERS_ENDPOINT in names.get(e["id"].lower(), "").lower()),
        None,
    )
    if steam_ep is None:
        rep.record(
            "audio.steam_speakers",
            FAIL,
            "Steam Streaming Speakers render endpoint not present -- stream will be silent",
        )
    elif steam_ep["state"] != "Active":
        rep.record("audio.steam_speakers", FAIL, f"Steam Streaming Speakers state={steam_ep['state']}")
    else:
        rep.record("audio.steam_speakers", OK, "present and active")

    # Match on the parent device, not the endpoint name: the Steam Streaming Microphone also exposes
    # a render endpoint called plain "Speakers", and binding that one streams silence.
    default_name = names.get((default_id or "").lower(), "")
    if default_id and STEAM_SPEAKERS_ENDPOINT in default_name.lower():
        rep.record("audio.default_render", OK, "default render device is Steam Streaming Speakers")
    else:
        rep.record(
            "audio.default_render",
            FAIL,
            f"default render device is {default_name or default_id or 'none'}, "
            "expected Speakers (Steam Streaming Speakers)",
            {"default": default_id, "defaultName": default_name},
        )


DISPLAY_PS = f"""
$controllers = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
    ForEach-Object {{ [PSCustomObject]@{{ name = $_.Name; status = "$($_.Status)"; driver = $_.DriverVersion }} }})
$displays = @(Get-PnpDevice -Class Display -ErrorAction SilentlyContinue |
    ForEach-Object {{ [PSCustomObject]@{{ name = $_.FriendlyName; status = "$($_.Status)" }} }})
$xmlPath = "C:\\VirtualDisplayDriver\\vdd_settings.xml"
$vdd = $null
if (Test-Path $xmlPath) {{
    try {{
        $xml = [xml](Get-Content $xmlPath)
        $vdd = [PSCustomObject]@{{
            monitorCount = $xml.vdd_settings.monitors.count
            refreshRate  = $xml.vdd_settings.global.g_refresh_rate
            resolutions  = @($xml.vdd_settings.resolutions.resolution |
                ForEach-Object {{ "$($_.width)x$($_.height)@$($_.refresh_rate)" }})
        }}
    }} catch {{ $vdd = $null }}
}}
Write-Output "{JSON_MARKER}"
[PSCustomObject]@{{ controllers = $controllers; displays = $displays; vdd = $vdd }} |
    ConvertTo-Json -Compress -Depth 5
"""


def diag_display(session, rep):
    rep.header("Display Subsystem Diagnostics")

    data, raw, stderr = run_ps_json(session, DISPLAY_PS)
    if data is None:
        rep.record("display.query", FAIL, f"could not query display subsystem: {(stderr or raw)[:200]}")
        return

    controllers = as_list(data.get("controllers"))
    rep.detail("\n".join(f"  {c['name']} ({c.get('status')}) driver={c.get('driver')}" for c in controllers))

    if any("nvidia" in (c.get("name") or "").lower() for c in controllers):
        rep.record("display.gpu", OK, "NVIDIA controller present")
    else:
        rep.record(
            "display.gpu",
            FAIL,
            "no NVIDIA video controller found -- GRID driver may have failed to install",
            {"controllers": [c.get("name") for c in controllers]},
        )

    if any("virtual display" in (c.get("name") or "").lower() for c in controllers):
        rep.record("display.vdd_adapter", OK, "Virtual Display Driver adapter present")
    else:
        rep.record("display.vdd_adapter", WARN, "no Virtual Display Driver adapter listed")

    displays = as_list(data.get("displays"))
    ok_displays = [d for d in displays if d.get("status") == "OK"]
    if ok_displays:
        rep.record("display.pnp", OK, f"{len(ok_displays)} display(s) reporting OK")
    else:
        rep.record("display.pnp", FAIL, "no PnP display with status OK -- capture will fail")

    vdd = data.get("vdd")
    if not vdd:
        rep.record("display.vdd_settings", FAIL, "vdd_settings.xml missing or unparseable")
        return

    resolutions = as_list(vdd.get("resolutions"))
    rep.detail("Configured resolutions: " + ", ".join(resolutions))
    try:
        monitor_count = int(vdd.get("monitorCount") or 0)
    except (TypeError, ValueError):
        monitor_count = 0

    if monitor_count >= 1:
        rep.record(
            "display.vdd_settings",
            OK,
            f"monitorCount={monitor_count} refresh={vdd.get('refreshRate')}Hz, {len(resolutions)} resolutions",
            {"resolutions": resolutions},
        )
    else:
        rep.record("display.vdd_settings", FAIL, f"monitorCount={monitor_count}, expected >= 1")


# Sunshine captures whatever display is PRIMARY, so a rig can pass every other display check and
# still stream a small, soft picture because the NVIDIA adapter won the primary slot instead of the
# Virtual Display Driver. That is invisible from Session 0: EnumDisplaySettings there describes
# Session 0's own phantom desktop (typically 1024x768 "WinDisc"), not the desktop being streamed.
# So this probe has to run inside Session 1, via the same scheduled-task bridge everything else uses.
DISPLAY_PROBE_PS = r"""
Add-Type -AssemblyName System.Windows.Forms

# Screen.Bounds reports LOGICAL pixels. Under Windows' default 200% scaling on a high-resolution
# virtual display that halves every number -- 3456x2234 reads as 1728x1117 -- which looks exactly
# like a rig that lost the primary slot. Declaring DPI awareness first makes Bounds physical, which
# is what Sunshine actually captures.
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class NimbusDpi {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
    [DllImport("gdi32.dll")] public static extern int GetDeviceCaps(IntPtr hdc, int nIndex);
    public static int Dpi() {
        IntPtr dc = GetDC(IntPtr.Zero);
        int dpi = GetDeviceCaps(dc, 88);  // LOGPIXELSX
        ReleaseDC(IntPtr.Zero, dc);
        return dpi;
    }
}
"@
[NimbusDpi]::SetProcessDPIAware() | Out-Null
$dpi = [NimbusDpi]::Dpi()

$screens = @([System.Windows.Forms.Screen]::AllScreens | ForEach-Object {
    [PSCustomObject]@{
        device  = $_.DeviceName
        primary = [bool]$_.Primary
        width   = $_.Bounds.Width
        height  = $_.Bounds.Height
    }
})
$adapters = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | ForEach-Object {
    [PSCustomObject]@{
        name    = $_.Name
        width   = $_.CurrentHorizontalResolution
        height  = $_.CurrentVerticalResolution
        refresh = $_.CurrentRefreshRate
    }
})
[PSCustomObject]@{ screens = $screens; adapters = $adapters; dpi = $dpi } |
    ConvertTo-Json -Compress -Depth 4 |
    Set-Content -Path "C:\nimbus-display-probe.json" -Encoding UTF8
"""

DISPLAY_PROBE_RUNNER_PS = f"""
$probe = "C:\\nimbus-display-probe.ps1"
$out = "C:\\nimbus-display-probe.json"
Remove-Item -Path $out -Force -ErrorAction SilentlyContinue

$action = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-ExecutionPolicy Bypass -NoProfile -File $probe"
$principal = New-ScheduledTaskPrincipal -UserId "josh_temple032" -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName "NimbusDisplayProbe" -Action $action -Principal $principal -Force | Out-Null
Start-ScheduledTask -TaskName "NimbusDisplayProbe"

$deadline = 30
while (((Get-ScheduledTask -TaskName "NimbusDisplayProbe").State -eq "Running") -and ($deadline -gt 0)) {{
    Start-Sleep -Seconds 1
    $deadline -= 1
}}
Unregister-ScheduledTask -TaskName "NimbusDisplayProbe" -Confirm:$false -ErrorAction SilentlyContinue

Write-Output "{JSON_MARKER}"
if (Test-Path $out) {{ Get-Content $out -Raw }} else {{ "null" }}
"""

# Below this the picture is upscaled by the client and looks soft; 1080p is the floor worth having.
MIN_STREAM_WIDTH, MIN_STREAM_HEIGHT = 1920, 1080


def diag_display_primary(session, rep):
    """Check the resolution of the display Sunshine will actually capture."""
    try:
        write_remote_file(session, "C:\\nimbus-display-probe.ps1", DISPLAY_PROBE_PS)
    except RuntimeError as e:
        rep.record("display.primary", FAIL, f"could not stage the Session 1 probe: {e}")
        return

    data, raw, stderr = run_ps_json(session, DISPLAY_PROBE_RUNNER_PS)
    if not data:
        rep.record(
            "display.primary",
            FAIL,
            f"Session 1 display probe returned nothing: {(stderr or raw)[:160]}",
        )
        return

    screens = as_list(data.get("screens"))
    adapters = as_list(data.get("adapters"))
    rep.detail("\n".join(f"  {a.get('name')}: {a.get('width')}x{a.get('height')}@{a.get('refresh')}Hz" for a in adapters))

    primary = next((s for s in screens if s.get("primary")), None)
    if primary is None:
        rep.record("display.primary", FAIL, "no primary display reported in Session 1")
        return

    width, height = primary.get("width") or 0, primary.get("height") or 0

    # Name the adapter driving the primary by matching its mode, so the failure says which display
    # won rather than just quoting numbers.
    driver = next(
        (a.get("name") for a in adapters if a.get("width") == width and a.get("height") == height),
        None,
    )
    on_vdd = "virtual display" in (driver or "").lower()
    described = f"{width}x{height}" + (f" on {driver}" if driver else "")

    if width < MIN_STREAM_WIDTH or height < MIN_STREAM_HEIGHT:
        rep.record(
            "display.primary",
            FAIL,
            f"primary display is {described} -- below {MIN_STREAM_WIDTH}x{MIN_STREAM_HEIGHT}, so the "
            "stream will look low-res. The Virtual Display Driver likely lost the primary slot; "
            "rerun the SetSessionDefaults task to promote it.",
            {"primary": primary, "adapters": adapters},
        )
    elif not on_vdd:
        rep.record(
            "display.primary",
            WARN,
            f"primary display is {described} -- not the Virtual Display Driver, which is the one "
            "tuned for streaming",
            {"primary": primary, "adapters": adapters},
        )
    else:
        rep.record("display.primary", OK, f"streaming {described}")

    # Scaling does NOT cost sharpness -- Sunshine captures the framebuffer at physical resolution
    # either way. What it costs is workspace: at 200% a 3456x2234 desktop fits only as much as
    # 1728x1117 would, which reads as "everything is huge". Reported as a note, not a fault.
    try:
        dpi = int(data.get("dpi") or 0)
    except (TypeError, ValueError):
        dpi = 0

    if dpi:
        scale = round(dpi / 96 * 100)
        if scale > 100:
            rep.record(
                "display.scaling",
                WARN,
                f"desktop scaling is {scale}% ({dpi} DPI) -- fits only as much as "
                f"{width * 100 // scale}x{height * 100 // scale} would, so everything renders large. "
                "Sharpness is unaffected; set scaling to 100% if you want the full workspace.",
                {"dpi": dpi, "scalePercent": scale},
            )
        else:
            rep.record("display.scaling", OK, f"desktop scaling is {scale}%")


SUNSHINE_PS = f"""
$svc = Get-Service -Name SunshineService -ErrorAction SilentlyContinue
$task = Get-ScheduledTask -TaskName 'SunshineInteractive' -ErrorAction SilentlyContinue
$proc = @(Get-Process -Name sunshine -ErrorAction SilentlyContinue |
    ForEach-Object {{ [PSCustomObject]@{{ id = $_.Id; session = $_.SessionId }} }})
$confPath = "C:\\Program Files\\Sunshine\\config\\sunshine.conf"
$logPath  = "C:\\Program Files\\Sunshine\\config\\sunshine.log"
$statePath = "C:\\Program Files\\Sunshine\\config\\sunshine_state.json"
$conf = if (Test-Path $confPath) {{ (Get-Content $confPath -Raw) }} else {{ $null }}
$issues = @()
if (Test-Path $logPath) {{
    # [string] casting is load-bearing: Get-Content decorates each line with a ReadCount note
    # property, and ConvertTo-Json then serializes the line as an object rather than a string.
    $issues = @(Get-Content -Path $logPath -Tail 150 |
        Where-Object {{ $_ -match 'error|fatal|cannot|exception' }} |
        ForEach-Object {{ [string]$_ }})
}}
$devices = $null
if (Test-Path $statePath) {{
    try {{
        $state = Get-Content $statePath -Raw | ConvertFrom-Json
        # Sunshine stores paired clients under root.named_devices. Reading root.devices -- which does
        # not exist -- yielded $null, and @($null).Count is 1 in PowerShell, so this reported exactly
        # one paired client on a rig that had never been paired.
        $devices = @($state.root.named_devices | Where-Object {{ $_ }}).Count
    }} catch {{ $devices = $null }}
}}
Write-Output "{JSON_MARKER}"
[PSCustomObject]@{{
    serviceStatus = if ($svc) {{ "$($svc.Status)" }} else {{ $null }}
    taskState     = if ($task) {{ "$($task.State)" }} else {{ $null }}
    processes     = $proc
    confPresent   = [bool]$conf
    conf          = $conf
    logIssues     = $issues
    pairedDevices = $devices
}} | ConvertTo-Json -Compress -Depth 5
"""


LIBRARY_PS = f"""
$vhdx = "D:\\nimbus\\steam-library.vhdx"
$e = Get-Volume -DriveLetter E -ErrorAction SilentlyContinue
$d = Get-Volume -DriveLetter D -ErrorAction SilentlyContinue
$lib = "E:\\SteamLibrary"
$common = "E:\\SteamLibrary\\steamapps\\common"
$games = @()
if (Test-Path $common) {{
    $games = @(Get-ChildItem -Path $common -Directory -ErrorAction SilentlyContinue | ForEach-Object {{ $_.Name }})
}}
$out = [PSCustomObject]@{{
    vhdxPresent   = (Test-Path $vhdx)
    vhdxSizeGB    = if (Test-Path $vhdx) {{ [math]::Round((Get-Item $vhdx).Length / 1GB, 2) }} else {{ $null }}
    scratchGB     = if ($d) {{ [math]::Round($d.Size / 1GB, 1) }} else {{ $null }}
    libraryMounted = ($null -ne $e)
    librarySizeGB = if ($e) {{ [math]::Round($e.Size / 1GB, 1) }} else {{ $null }}
    libraryFreeGB = if ($e) {{ [math]::Round($e.SizeRemaining / 1GB, 1) }} else {{ $null }}
    steamLibDir   = (Test-Path $lib)
    games         = $games
}}
Write-Output "{JSON_MARKER}"
$out | ConvertTo-Json -Compress -Depth 4
"""


def diag_library(session, rep):
    """The game library is what makes the rig usable; Sunshine being up is not enough."""
    rep.header("Game Library Diagnostics")

    data, raw, stderr = run_ps_json(session, LIBRARY_PS)
    if data is None:
        rep.record("library.query", FAIL, f"could not query library state: {(stderr or raw)[:200]}")
        return

    if data.get("scratchGB"):
        rep.record("library.scratch", OK, f"local SSD mounted at D: ({data['scratchGB']} GB)")
    else:
        rep.record("library.scratch", FAIL, "D: not mounted -- local SSD never initialised")

    if data.get("vhdxPresent"):
        rep.record("library.vhdx", OK, f"steam-library.vhdx hydrated ({data.get('vhdxSizeGB')} GB)")
    else:
        rep.record("library.vhdx", FAIL, "steam-library.vhdx absent -- hydration did not complete")

    if data.get("libraryMounted"):
        rep.record(
            "library.mounted",
            OK,
            f"E: mounted ({data.get('librarySizeGB')} GB, {data.get('libraryFreeGB')} GB free)",
        )
    else:
        rep.record("library.mounted", FAIL, "E: not mounted -- Steam cannot see any games")

    if not data.get("steamLibDir"):
        rep.record("library.steamdir", WARN, "E:\\SteamLibrary missing")

    games = as_list(data.get("games"))
    if games:
        rep.record("library.games", OK, f"{len(games)} installed: {', '.join(sorted(games)[:6])}")
    else:
        rep.record("library.games", WARN, "no games installed under E:\\SteamLibrary\\steamapps\\common")


def diag_sunshine(session, rep):
    rep.header("Sunshine Streaming Diagnostics")

    data, raw, stderr = run_ps_json(session, SUNSHINE_PS)
    if data is None:
        rep.record("sunshine.query", FAIL, f"could not query Sunshine state: {(stderr or raw)[:200]}")
        return

    processes = as_list(data.get("processes"))
    if processes:
        sessions = ", ".join(f"pid={p['id']} session={p['session']}" for p in processes)
        # Sunshine must run in the interactive session; from Session 0 it cannot
        # capture the desktop or bind the audio endpoint.
        if any(p.get("session") == 0 for p in processes):
            rep.record(
                "sunshine.process",
                FAIL,
                f"running in Session 0 -- cannot capture desktop ({sessions})",
            )
        else:
            rep.record("sunshine.process", OK, sessions)
    else:
        rep.record("sunshine.process", FAIL, "no sunshine.exe process running")

    task_state = data.get("taskState")
    if task_state is None:
        rep.record("sunshine.task", WARN, "SunshineInteractive scheduled task not registered")
    else:
        rep.record("sunshine.task", OK, f"SunshineInteractive state={task_state}")

    if data.get("confPresent"):
        rep.record("sunshine.conf", OK, "sunshine.conf present")
        rep.detail(data.get("conf") or "")
    else:
        rep.record("sunshine.conf", WARN, "sunshine.conf not found")

    paired = data.get("pairedDevices")
    if paired is None:
        rep.record(
            "sunshine.pairing",
            WARN,
            "sunshine_state.json missing or unparseable -- Moonlight will require re-pairing",
        )
    elif paired == 0:
        rep.record("sunshine.pairing", WARN, "no paired Moonlight clients -- one-time pairing required")
    else:
        rep.record("sunshine.pairing", OK, f"{paired} paired Moonlight client(s)")

    issues = as_text_list(data.get("logIssues"))
    if issues:
        rep.detail("\n".join(issues[-20:]))
        rep.record(
            "sunshine.log",
            WARN,
            f"{len(issues)} error/warning line(s) in last 150 log lines",
            {"sample": issues[-5:]},
        )
    else:
        rep.record("sunshine.log", OK, "no errors in last 150 log lines")


# --- Log retrieval ----------------------------------------------------------

LOG_PATHS = {
    "startup": "C:\\nimbus-startup.log",
    "shutdown": "C:\\nimbus-shutdown.log",
    "save-vhdx": "C:\\temp\\save-vhdx.log",
    "sunshine": "C:\\Program Files\\Sunshine\\config\\sunshine.log",
    # Baked into the golden image by the Packer provisioners.
    "install-choco": "C:\\install-choco-packages.log",
    "install-nvidia": "C:\\install-nvidia-grid.log",
    "install-sunshine": "C:\\install-sunshine.log",
    "install-tools-audio": "C:\\install-tools-audio.log",
    "install-vdd": "C:\\install-virtual-display.log",
}

# 'gce' reads the Windows event log; 'serial' goes through gcloud and is the only
# option that works when WinRM itself is down.
LOG_TYPES = list(LOG_PATHS) + ["gce", "serial"]


def retrieve_serial(rep, instance, zone, project, tail_count):
    """Serial console output via gcloud.

    This is the escape hatch: if the startup script fails before creating the
    admin user, WinRM is unreachable and every other log is unreadable.
    """
    rep.header(f"Serial Console Output ({instance})")
    if not zone:
        rep.record("logs.serial", FAIL, "--zone is required for serial console output")
        return
    if shutil.which("gcloud") is None:
        rep.record("logs.serial", FAIL, "gcloud not found on PATH")
        return

    cmd = [
        "gcloud", "compute", "instances", "get-serial-port-output", instance,
        "--zone", zone, "--project", project,
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        rep.record("logs.serial", FAIL, "gcloud timed out after 60s")
        return

    if proc.returncode != 0:
        rep.record("logs.serial", FAIL, f"gcloud failed: {proc.stderr.strip()[:300]}")
        return

    lines = proc.stdout.splitlines()[-tail_count:]
    rep.detail("\n".join(lines))
    rep.record("logs.serial", OK, f"retrieved {len(lines)} line(s)", {"lines": lines} )


def retrieve_logs(session, rep, log_type, tail_count, instance, zone, project):
    if log_type == "serial":
        retrieve_serial(rep, instance, zone, project, tail_count)
        return

    rep.header(f"Remote Log Viewer: {log_type} (tail {tail_count})")

    if log_type == "gce":
        evt_cmd = f"""
        $events = Get-WinEvent -LogName 'Application' -MaxEvents 500 -ErrorAction SilentlyContinue |
            Where-Object {{ $_.Message -like '*metadata*' -or $_.ProviderName -like '*GCE*' }} |
            Select-Object -First {tail_count} |
            Select-Object TimeCreated, ProviderName, Message
        if ($events) {{ $events | Format-List | Out-String }}
        """
        stdout, stderr, _ = run_ps(session, evt_cmd)
        if stdout.strip():
            rep.detail(stdout)
            rep.record("logs.gce", OK, "retrieved GCE/metadata application events")
        else:
            rep.record("logs.gce", WARN, f"no matching events{': ' + stderr.strip()[:200] if stderr.strip() else ''}")
        return

    path = LOG_PATHS[log_type]
    escaped = path.replace("'", "''")
    log_cmd = f"""
    if (Test-Path '{escaped}') {{
        Get-Content -Path '{escaped}' -Tail {tail_count} | Out-String
    }} else {{
        Write-Output '__NIMBUS_MISSING__'
    }}
    """
    stdout, stderr, _ = run_ps(session, log_cmd)
    if "__NIMBUS_MISSING__" in stdout:
        rep.record("logs." + log_type, WARN, f"log file not found at {path}")
    elif stdout.strip():
        rep.detail(stdout)
        rep.record("logs." + log_type, OK, f"retrieved tail of {path}")
    else:
        rep.record("logs." + log_type, WARN, f"{path} is empty{': ' + stderr.strip()[:200] if stderr.strip() else ''}")


# --- CLI --------------------------------------------------------------------

def build_parser():
    parser = argparse.ArgumentParser(
        prog="nimbus-debug",
        description="Project Nimbus ephemeral workstation diagnostic CLI",
        formatter_class=argparse.RawTextHelpFormatter,
    )

    conn = parser.add_argument_group("Connection settings")
    # Not required outright: 'logs serial' goes through gcloud and is the one
    # command that still works when the VM has no reachable WinRM endpoint.
    # WinRM is no longer reachable on the VM's public IP: 5986 is restricted to GCP's IAP range
    # (35.235.240.0/20). nimbus.sh opens an IAP tunnel and points --host/--port at its local end.
    conn.add_argument("--host", help="WinRM endpoint (usually 127.0.0.1 via the IAP tunnel)")
    conn.add_argument("--port", type=int, default=5986, help="WinRM HTTPS port (default: 5986)")
    # The Packer golden image only has Administrator; josh_temple032 is created by
    # nimbus-startup.ps1, so a freshly baked image needs --username Administrator.
    conn.add_argument("--username", default="josh_temple032", help="VM administrator username")
    conn.add_argument(
        "--password",
        help="WinRM password (prefer NIMBUS_PASSWORD env var or a .password file)",
    )
    conn.add_argument("--instance", default="nimbus-spot-rig", help="GCE instance name (serial console)")
    conn.add_argument("--zone", help="GCE zone (serial console)")
    conn.add_argument("--project", default="nimbus-rig", help="GCP project (serial console)")

    parser.add_argument("--json", action="store_true", help="Emit machine-readable JSON results")

    # `debug all --json` is the form the docs use and the one anyone would reach for, but a
    # top-level-only flag has to precede the subcommand. Accept it in both positions via a parent
    # parser. SUPPRESS is load-bearing: with a normal default the subparser would overwrite a
    # leading --json back to False.
    json_parent = argparse.ArgumentParser(add_help=False)
    json_parent.add_argument(
        "--json",
        action="store_true",
        default=argparse.SUPPRESS,
        help="Emit machine-readable JSON results",
    )

    subparsers = parser.add_subparsers(dest="command", required=True, help="Diagnostic subcommand")
    subparsers.add_parser("all", parents=[json_parent], help="Run the full diagnostic suite")
    subparsers.add_parser("status", parents=[json_parent], help="Probe baseline status and connectivity")
    subparsers.add_parser(
        "check-audio", parents=[json_parent], help="Diagnose audio endpoints, services, and WASAPI bindings"
    )
    subparsers.add_parser(
        "check-display",
        parents=[json_parent],
        help="Query display adapters, monitors, and the virtual display driver",
    )
    subparsers.add_parser(
        "check-sunshine", parents=[json_parent], help="Verify Sunshine runtime, pairing state, and log alerts"
    )
    subparsers.add_parser(
        "check-library", parents=[json_parent], help="Verify the game library is hydrated and mounted at E:"
    )

    log_parser = subparsers.add_parser("logs", parents=[json_parent], help="Fetch remote log tails")
    log_parser.add_argument("type", choices=LOG_TYPES, help="Which log to retrieve")
    log_parser.add_argument("--tail", type=int, default=50, help="Trailing lines to show (default: 50)")

    run_parser = subparsers.add_parser("run-cmd", help="Run arbitrary PowerShell in remote Session 0")
    run_parser.add_argument("cmd", help="The PowerShell command string to run")

    write_parser = subparsers.add_parser("write-file", help="Write a local file to a remote path on the VM")
    write_parser.add_argument("local_path", help="Path to the local file to read")
    write_parser.add_argument("remote_path", help="Destination path on the remote VM")

    return parser


def resolve_password(args):
    if args.password:
        return args.password
    if os.environ.get("NIMBUS_PASSWORD"):
        return os.environ["NIMBUS_PASSWORD"]
    here = os.path.dirname(os.path.abspath(__file__))
    for candidate in (
        os.path.join(here, "..", ".password"),
        os.path.join(here, ".password"),
        ".password",
    ):
        if os.path.exists(candidate):
            try:
                with open(candidate) as f:
                    return f.read().strip()
            except OSError:
                pass
    return None


def main():
    parser = build_parser()
    args = parser.parse_args()
    rep = Reporter(as_json=args.json)

    needs_winrm = not (args.command == "logs" and args.type == "serial")

    if not needs_winrm:
        retrieve_logs(None, rep, args.type, args.tail, args.instance, args.zone, args.project)
        return rep.finish()

    if not args.host:
        parser.error("--host is required for every command except 'logs serial'")

    password = resolve_password(args)
    if not password:
        print(
            f"{SYM_ERROR} No WinRM password found. Set NIMBUS_PASSWORD, pass --password, "
            "or create a .password file at the repo root.",
            file=sys.stderr,
        )
        return 1

    try:
        # transport="ntlm", not the pywinrm default of Basic. nimbus-startup.ps1 disables Basic auth
        # and unencrypted transport on boot, so a Basic connection is rejected outright with
        # "the specified credentials were rejected by the server". Negotiate/NTLM stays enabled.
        session = winrm.Session(
            f"https://{args.host}:{args.port}/wsman",
            auth=(args.username, password),
            transport="ntlm",
            server_cert_validation="ignore",
        )
    except Exception as e:
        print(f"{SYM_ERROR} Failed to initialize WinRM session: {e}", file=sys.stderr)
        return 1

    cmd = args.command

    if cmd == "status":
        diag_status(session, rep)

    elif cmd == "check-audio":
        if diag_status(session, rep):
            diag_audio(session, rep)

    elif cmd == "check-display":
        if diag_status(session, rep):
            diag_display(session, rep)
            diag_display_primary(session, rep)

    elif cmd == "check-library":
        if diag_status(session, rep):
            diag_library(session, rep)

    elif cmd == "check-sunshine":
        if diag_status(session, rep):
            diag_sunshine(session, rep)

    elif cmd == "all":
        if diag_status(session, rep):
            diag_library(session, rep)
            diag_audio(session, rep)
            diag_display(session, rep)
            diag_display_primary(session, rep)
            diag_sunshine(session, rep)

    elif cmd == "logs":
        retrieve_logs(session, rep, args.type, args.tail, args.instance, args.zone, args.project)

    elif cmd == "run-cmd":
        rep.header("PowerShell Custom Remote Execution")
        rep.info(f"Executing: {args.cmd}")
        stdout, stderr, code = run_ps(session, args.cmd)
        rep.detail(stdout)
        if stderr.strip():
            rep.detail(f"{C_RED}STDERR:{C_RESET}\n{stderr.strip()}")
        rep.record(
            "run-cmd",
            OK if code == 0 else FAIL,
            f"exit status {code}",
            {"status_code": code, "stdout": stdout, "stderr": stderr},
        )

    elif cmd == "write-file":
        rep.header("Writing Local File to Remote VM")
        try:
            with open(args.local_path, encoding="utf-8") as f:
                content = f.read()
            write_remote_file(session, args.remote_path, content)
        except (OSError, RuntimeError) as e:
            rep.record("write-file", FAIL, f"{args.local_path} -> {args.remote_path}: {e}")
        else:
            rep.record("write-file", OK, f"{args.local_path} -> {args.remote_path}")

    return rep.finish()


if __name__ == "__main__":
    sys.exit(main())
