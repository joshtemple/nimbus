#!/usr/bin/env python3
import sys
import argparse
import time
import base64
import textwrap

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

def print_header(title):
    print(f"\n{C_CYAN}{C_BOLD}=== {title} ==={C_RESET}")

def print_sub_header(subtitle):
    print(f"\n{C_BOLD}--- {subtitle} ---{C_RESET}")

# 1. Self-check for pywinrm dependency
try:
    import winrm
except ImportError:
    print(f"{SYM_ERROR} The 'pywinrm' package is not installed.", file=sys.stderr)
    print(f"Please install it locally using your package manager:", file=sys.stderr)
    print(f"  pip install pywinrm\n", file=sys.stderr)
    sys.exit(1)

# Helper to execute PowerShell commands via WinRM session
def run_ps(session, cmd_string):
    try:
        res = session.run_ps(cmd_string)
        stdout = res.std_out.decode('utf-8', errors='ignore')
        stderr = res.std_err.decode('utf-8', errors='ignore')
        return stdout, stderr, res.status_code
    except Exception as e:
        return "", str(e), -1

# Helper to write a local text block to a remote file in safe, small chunks
def write_remote_file(session, remote_path, content):
    try:
        # Ensure remote directory exists
        run_ps(session, f"New-Item -ItemType Directory -Path (Split-Path '{remote_path}') -Force | Out-Null")
        # Clear or create the file
        run_ps(session, f"Set-Content -Path '{remote_path}' -Value '' -Force")
        
        # Split content into safe lines and append in small base64 batches
        lines = content.splitlines()
        batch = []
        batch_len = 0
        
        for line in lines:
            if batch_len + len(line) > 1000:
                batch_str = "\n".join(batch) + "\n"
                b64_batch = base64.b64encode(batch_str.encode('utf-8')).decode('utf-8')
                cmd = f"""
                $b64 = '{b64_batch}'
                $bytes = [System.Convert]::FromBase64String($b64)
                $text = [System.Text.Encoding]::UTF8.GetString($bytes)
                Add-Content -Path '{remote_path}' -Value $text -NoNewline
                """
                run_ps(session, cmd)
                batch = []
                batch_len = 0
            batch.append(line)
            batch_len += len(line) + 1
            
        if batch:
            batch_str = "\n".join(batch) + "\n"
            b64_batch = base64.b64encode(batch_str.encode('utf-8')).decode('utf-8')
            cmd = f"""
            $b64 = '{b64_batch}'
            $bytes = [System.Convert]::FromBase64String($b64)
            $text = [System.Text.Encoding]::UTF8.GetString($bytes)
            Add-Content -Path '{remote_path}' -Value $text -NoNewline
            """
            run_ps(session, cmd)
    except Exception as e:
        print(f"{SYM_WARNING} Error writing remote file: {e}")

# Diagnose base connectivity and VM status
def diag_status(session, host):
    print_header("VM Connectivity & Baseline Diagnostics")
    
    # 1. Local Network check (Ping)
    print(f"{SYM_INFO} Verifying WinRM responsiveness...")
    start_time = time.time()
    
    # Quick probe command
    stdout, stderr, code = run_ps(session, "Get-Date -Format 'yyyy-MM-dd HH:mm:ss K'")
    latency = (time.time() - start_time) * 1000
    
    if code != 0:
        print(f"{SYM_ERROR} WinRM connection failed.")
        print(f"Details: {stderr or 'Unknown status code'}")
        return False
    
    print(f"{SYM_SUCCESS} WinRM responsive. Latency: {latency:.1f}ms")
    print(f"VM Current Time: {stdout.strip()}")
    
    # 2. GCE Startup Task Details
    print_sub_header("GCE Startup Tasks & Lifecycle Info")
    task_cmd = """
    $task = Get-ScheduledTask -TaskName 'GCEStartup' -ErrorAction SilentlyContinue
    if ($task) {
        $info = Get-ScheduledTaskInfo -TaskName 'GCEStartup'
        [PSCustomObject]@{
            TaskName   = 'GCEStartup'
            State      = $task.State
            LastRun    = $info.LastRunTime.ToString('yyyy-MM-dd HH:mm:ss')
            LastResult = "0x" + $info.LastTaskResult.ToString("X")
        } | Format-List | Out-String
    } else {
        Write-Warning "GCEStartup task not found."
    }
    """
    stdout, stderr, _ = run_ps(session, task_cmd)
    if stdout.strip():
        print(stdout.strip())
    else:
        print(f"{SYM_WARNING} Could not retrieve GCEStartup task status.")
        if stderr.strip():
            print(f"Error: {stderr}")

    # 3. GCEAgent Service and Events
    print_sub_header("GCE Agent Diagnostics")
    gce_cmd = """
    $service = Get-Service -Name GCEAgent -ErrorAction SilentlyContinue
    if ($service) {
        Write-Host "GCEAgent Service Status: $($service.Status) (StartType: $($service.StartType))"
    } else {
        Write-Warning "GCEAgent service not installed."
    }
    
    # Fetch latest GCEAgent event log entry
    $events = Get-WinEvent -ProviderName 'GCEAgent' -MaxEvents 5 -ErrorAction SilentlyContinue | Select-Object TimeCreated, Message
    if ($events) {
        Write-Host "`nRecent GCE Agent Events:"
        $events | Format-Table -AutoSize | Out-String
    } else {
        Write-Host "No recent GCEAgent events found."
    }
    """
    stdout, stderr, _ = run_ps(session, gce_cmd)
    print(stdout.strip())
    return True

# Diagnose Audio system
def diag_audio(session):
    print_header("Audio Subsystem Diagnostics")
    
    # 1. Services Status
    print_sub_header("Audio Services Status")
    srv_cmd = "Get-Service -Name Audiosrv, AudioEndpointBuilder | Select-Object Name, Status, StartType | Format-Table -AutoSize | Out-String"
    stdout, _, _ = run_ps(session, srv_cmd)
    print(stdout.strip())
    
    # 2. PnP & WMI Devices
    print_sub_header("PnP & WMI Media Devices")
    dev_cmd = """
    $wmi = Get-CimInstance Win32_SoundDevice -ErrorAction SilentlyContinue | Select-Object Name, Status, DeviceID
    if ($wmi) {
        Write-Host "WMI Sound Devices:"
        $wmi | Format-Table -AutoSize | Out-String
    } else {
        Write-Host "No WMI sound devices found."
    }
    
    $pnp = Get-PnpDevice -Class Media -ErrorAction SilentlyContinue | Select-Object FriendlyName, Status, Problem
    if ($pnp) {
        Write-Host "PnP Media Devices:"
        $pnp | Format-Table -AutoSize | Out-String
    } else {
        Write-Host "No PnP media devices found."
    }
    """
    stdout, _, _ = run_ps(session, dev_cmd)
    print(stdout.strip())
    
    # 3. WASAPI Endpoint Enumeration (via C# Add-Type payload)
    print_sub_header("WASAPI Active Endpoints (Direct COM Query)")
    
    wasapi_csharp = textwrap.dedent("""
    $code = @"
    using System;
    using System.Runtime.InteropServices;

    namespace WASAPIDiag {
        [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDeviceEnumerator {
            int EnumAudioEndpoints(int d, int s, out IMMDeviceCollection pp);
            int GetDefaultAudioEndpoint(int d, int r, out IMMDevice pp);
            int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice pp);
        }

        [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDeviceCollection {
            int GetCount(out uint c);
            int Item(uint n, out IMMDevice pp);
        }

        [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDevice {
            int Activate(ref Guid iid, int cls, IntPtr p, out IntPtr ppv);
            int OpenPropertyStore(int stgm, out IntPtr prop);
            int GetId(out IntPtr id);
            int GetState(out uint state);
        }

        [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
        class MMDeviceEnumerator {}

        public class AudioCheck {
            public static void Run() {
                try {
                    var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumerator();
                    IMMDeviceCollection collection;
                    int hr = enumerator.EnumAudioEndpoints(0, 0xF, out collection);
                    if (hr != 0) { Console.WriteLine("EnumAudioEndpoints failed: 0x" + hr.ToString("X")); return; }
                    
                    uint count;
                    collection.GetCount(out count);
                    Console.WriteLine("Total Render Endpoints Found: " + count);
                    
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
                        if (state == 1) stateStr = "Active (Connected)";
                        else if (state == 2) stateStr = "Disabled";
                        else if (state == 4) stateStr = "Not Present";
                        else if (state == 8) stateStr = "Unplugged";
                        
                        Console.WriteLine("  Device [" + i + "]: " + id + " (State: " + stateStr + ")");
                    }
                    
                    IMMDevice defaultDevice;
                    hr = enumerator.GetDefaultAudioEndpoint(0, 0, out defaultDevice);
                    if (hr != 0) {
                        Console.WriteLine("Default Device: None/Failed (0x" + hr.ToString("X") + ")");
                    } else {
                        IntPtr idPtr;
                        defaultDevice.GetId(out idPtr);
                        Console.WriteLine("Default Render Device: " + Marshal.PtrToStringUni(idPtr));
                        Marshal.FreeCoTaskMem(idPtr);
                    }
                } catch (Exception ex) { Console.WriteLine("WASAPI Diagnostics Error: " + ex.Message); }
            }
        }
    }
    "@
    Add-Type -TypeDefinition $code -ErrorAction SilentlyContinue
    [WASAPIDiag.AudioCheck]::Run()
    """).strip()
    
    remote_script = "C:\\temp\\wasapi_diag.ps1"
    write_remote_file(session, remote_script, wasapi_csharp)
    
    stdout, stderr, _ = run_ps(session, f"& '{remote_script}'")
    if stdout.strip():
        print(stdout.strip())
    else:
        print(f"{SYM_WARNING} Failed to enumerate WASAPI endpoints.")
        if stderr.strip():
            print(f"Details: {stderr.strip()}")

# Diagnose Display system
def diag_display(session):
    print_header("Display Subsystem Diagnostics")
    
    # 1. Active Display Controllers
    print_sub_header("Video Controllers (Win32_VideoController)")
    gpu_cmd = "Get-CimInstance Win32_VideoController | Select-Object Name, DeviceID, DriverVersion, Status | Format-Table -AutoSize | Out-String"
    stdout, _, _ = run_ps(session, gpu_cmd)
    print(stdout.strip())
    
    # 2. PnP Display Devices
    print_sub_header("PnP Display Devices")
    pnp_cmd = "Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Select-Object FriendlyName, InstanceId, Status, Problem | Format-Table -AutoSize | Out-String"
    stdout, _, _ = run_ps(session, pnp_cmd)
    print(stdout.strip() if stdout.strip() else "No active plug-and-play displays registered.")
    
    # 3. VDD Monitor settings check
    print_sub_header("Virtual Display Driver (VDD) Settings File")
    vdd_cmd = """
    $xmlPath = "C:\\VirtualDisplayDriver\\vdd_settings.xml"
    if (Test-Path $xmlPath) {
        Write-Host "Settings file found at: $xmlPath"
        $xml = [xml](Get-Content $xmlPath)
        Write-Host "Monitor Count: $($xml.vdd_settings.monitors.count)"
        Write-Host "Global Refresh Rate: $($xml.vdd_settings.global.g_refresh_rate)Hz"
        Write-Host "`nConfigured Resolutions:"
        foreach ($res in $xml.vdd_settings.resolutions.resolution) {
            Write-Host "  - $($res.width)x$($res.height) @ $($res.refresh_rate)Hz"
        }
    } else {
        Write-Warning "vdd_settings.xml not found at $xmlPath."
    }
    """
    stdout, _, _ = run_ps(session, vdd_cmd)
    print(stdout.strip())

# Diagnose Sunshine streaming server
def diag_sunshine(session):
    print_header("Sunshine Streaming Diagnostics")
    
    # 1. Process & Services check
    print_sub_header("Sunshine Service & Processes")
    sun_cmd = """
    $service = Get-Service -Name SunshineService -ErrorAction SilentlyContinue
    if ($service) {
        Write-Host "SunshineService Status: $($service.Status) (StartType: $($service.StartType))"
    } else {
        Write-Warning "SunshineService not registered as a Windows Service."
    }
    
    $proc = Get-Process -Name sunshine -ErrorAction SilentlyContinue | Select-Object Name, Id, Path, SessionId
    if ($proc) {
        Write-Host "`nActive Sunshine Processes:"
        $proc | Format-Table -AutoSize | Out-String
    } else {
        Write-Warning "No active sunshine.exe processes found."
    }
    """
    stdout, _, _ = run_ps(session, sun_cmd)
    print(stdout.strip())
    
    # 2. sunshine.conf configurations
    print_sub_header("Sunshine configuration (sunshine.conf)")
    conf_cmd = """
    $confPath = "C:\\Program Files\\Sunshine\\config\\sunshine.conf"
    if (Test-Path $confPath) {
        Get-Content $confPath | Out-String
    } else {
        Write-Warning "sunshine.conf file not found at $confPath"
    }
    """
    stdout, _, _ = run_ps(session, conf_cmd)
    print(stdout.strip())
    
    # 3. Parse sunshine.log for common issues
    print_sub_header("Sunshine Bindings & Log Alerts (Errors / Warnings)")
    log_cmd = """
    $logPath = "C:\\Program Files\\Sunshine\\config\\sunshine.log"
    if (Test-Path $logPath) {
        $log = Get-Content -Path $logPath -Tail 150
        $issues = $log | Where-Object { $_ -match 'error|warning|fail|cannot|exception' }
        if ($issues) {
            Write-Host "Found the following warning/error entries in the last 150 log lines:"
            $issues | Out-String
        } else {
            Write-Host "No warnings or errors detected in the last 150 lines of sunshine.log."
        }
    } else {
        Write-Warning "sunshine.log not found."
    }
    """
    stdout, _, _ = run_ps(session, log_cmd)
    print(stdout.strip())

# Diagnostic log retriever
def retrieve_logs(session, log_type, tail_count):
    print_header(f"Remote Log Viewer: {log_type} (Tail: {tail_count})")
    
    paths = {
        "startup": "C:\\nimbus-startup.log",
        "shutdown": "C:\\nimbus-shutdown.log",
        "sunshine": "C:\\Program Files\\Sunshine\\config\\sunshine.log"
    }
    
    if log_type == "gce":
        print(f"{SYM_INFO} Retrieving latest {tail_count} Windows Application event logs matching 'metadata' or 'GCE'...")
        evt_cmd = f"""
        $events = Get-WinEvent -LogName 'Application' -MaxEvents 500 -ErrorAction SilentlyContinue | 
            Where-Object {{ $_.Message -like '*metadata*' -or $_.ProviderName -like '*GCE*' }} |
            Select-Object -First {tail_count} | 
            Select-Object TimeCreated, ProviderName, Message
        if ($events) {{
            $events | Format-List | Out-String
        }} else {{
            Write-Host "No GCE or metadata application events found."
        }}
        """
        stdout, stderr, _ = run_ps(session, evt_cmd)
        if stdout.strip():
            print(stdout.strip())
        else:
            print(f"{SYM_WARNING} No events matching criteria returned.")
            if stderr.strip():
                print(f"Error: {stderr}")
        return
        
    path = paths.get(log_type)
    if not path:
        print(f"{SYM_ERROR} Unknown log type: {log_type}")
        return
        
    print(f"{SYM_INFO} Querying {path}...")
    log_cmd = f"""
    if (Test-Path "{path}") {{
        Get-Content -Path "{path}" -Tail {tail_count} | Out-String
    }} else {{
        Write-Warning "Log file not found at {path}"
    }}
    """
    stdout, stderr, _ = run_ps(session, log_cmd)
    if stdout.strip():
        print(stdout.strip())
    else:
        print(f"{SYM_WARNING} Empty output or file missing.")
        if stderr.strip():
            print(f"Error: {stderr}")

def main():
    parser = argparse.ArgumentParser(
        description="Project Nimbus Ephemeral Workstation Diagnostic CLI",
        formatter_class=argparse.RawTextHelpFormatter
    )
    
    # Connection Arguments
    conn_group = parser.add_argument_group("Connection settings")
    conn_group.add_argument("--host", required=True, help="IP address of the remote cloud gaming VM")
    conn_group.add_argument("--username", default="josh_temple032", help="Active VM administrator username")
    conn_group.add_argument("--password", required=False, help="Administrator WinRM password")
    
    # Subcommands parser
    subparsers = parser.add_subparsers(dest="command", required=True, help="Diagnostic subcommand to execute")
    
    # 'all' subcommand
    subparsers.add_parser("all", help="Run the full diagnostic suite (all checks)")
    
    # 'status' subcommand
    subparsers.add_parser("status", help="Probe remote VM baseline status and connectivity")
    
    # 'check-audio' subcommand
    subparsers.add_parser("check-audio", help="Diagnose active audio endpoints, media services, and WASAPI binding states")
    
    # 'check-display' subcommand
    subparsers.add_parser("check-display", help="Query display adapters, monitor topologies, and virtual display drivers")
    
    # 'check-sunshine' subcommand
    subparsers.add_parser("check-sunshine", help="Verify Sunshine service runtime and bind alerts")
    
    # 'logs' subcommand
    log_parser = subparsers.add_parser("logs", help="Fetch and view specific remote VM log files")
    log_parser.add_argument("type", choices=["startup", "shutdown", "sunshine", "gce"], help="Which log file/stream to retrieve")
    log_parser.add_argument("--tail", type=int, default=50, help="Number of trailing lines to show (default: 50)")
    
    # 'run-cmd' subcommand
    run_parser = subparsers.add_parser("run-cmd", help="Run an arbitrary PowerShell command in remote Session 0 context")
    run_parser.add_argument("cmd", help="The powershell command string to run")
    
    # 'write-file' subcommand
    write_parser = subparsers.add_parser("write-file", help="Write a local file to a remote path on the VM")
    write_parser.add_argument("local_path", help="Path to the local file to read")
    write_parser.add_argument("remote_path", help="Destination path on the remote VM")
    
    args = parser.parse_args()
    
    # Resolve password safely
    import os
    password = args.password
    if not password:
        for p_file in [".password", "../.password", "scripts/.password"]:
            if os.path.exists(p_file):
                try:
                    with open(p_file, "r") as f:
                        password = f.read().strip()
                        break
                except Exception:
                    pass
    if not password:
        print(f"{SYM_ERROR} Administrator WinRM password is required. Specify it via --password or place it in a '.password' file.")
        sys.exit(1)
    
    # Attempt WinRM connection setup
    try:
        session = winrm.Session(
            f'https://{args.host}:5986/wsman',
            auth=(args.username, password),
            server_cert_validation='ignore'
        )
    except Exception as e:
        print(f"{SYM_ERROR} Failed to initialize WinRM Session object: {e}")
        sys.exit(1)
        
    # Execute commands
    if args.command == "status":
        diag_status(session, args.host)
        
    elif args.command == "check-audio":
        # Make sure connectivity is up first
        if diag_status(session, args.host):
            diag_audio(session)
            
    elif args.command == "check-display":
        if diag_status(session, args.host):
            diag_display(session)
            
    elif args.command == "check-sunshine":
        if diag_status(session, args.host):
            diag_sunshine(session)
            
    elif args.command == "logs":
        retrieve_logs(session, args.type, args.tail)
        
    elif args.command == "run-cmd":
        print_header("PowerShell Custom Remote Execution")
        print(f"{SYM_INFO} Executing: {args.cmd}")
        stdout, stderr, code = run_ps(session, args.cmd)
        print(f"Status Code: {code}")
        if stdout.strip():
            print(f"\n{C_GREEN}STDOUT:{C_RESET}\n{stdout.strip()}")
        if stderr.strip():
            print(f"\n{C_RED}STDERR:{C_RESET}\n{stderr.strip()}")
            
    elif args.command == "write-file":
        print_header("Writing Local File to Remote VM")
        print(f"{SYM_INFO} Source: {args.local_path}")
        print(f"{SYM_INFO} Destination: {args.remote_path}")
        try:
            with open(args.local_path, "r", encoding="utf-8") as f:
                content = f.read()
            write_remote_file(session, args.remote_path, content)
            print(f"{SYM_SUCCESS} File written successfully.")
        except Exception as e:
            print(f"{SYM_ERROR} Failed to write file: {e}")
            
    elif args.command == "all":
        print(f"{C_CYAN}==================================================={C_RESET}")
        print(f"{C_CYAN}{C_BOLD}     STARTING PROJECT NIMBUS DIAGNOSTIC CHECK     {C_RESET}")
        print(f"{C_CYAN}==================================================={C_RESET}")
        
        ok = diag_status(session, args.host)
        if ok:
            diag_audio(session)
            diag_display(session)
            diag_sunshine(session)
            
        print(f"\n{C_CYAN}==================================================={C_RESET}")
        print(f"{C_CYAN}{C_BOLD}            NIMBUS DIAGNOSTICS COMPLETE            {C_RESET}")
        print(f"{C_CYAN}==================================================={C_RESET}")

if __name__ == "__main__":
    main()
