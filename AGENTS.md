# Project Nimbus — agent guide

An ephemeral GPU cloud-gaming rig on GCP. Packer bakes a golden Windows Server 2022 image
(`nimbus-base`) → Terraform provisions a Spot `g2-standard-4` + NVIDIA L4 instance
(`nimbus-spot-rig`) → guest PowerShell hydrates it on boot → `nimbus.sh` is the front door
from your Mac. Nothing persists between sessions except two GCS buckets and the image.

`CLAUDE.md` is a symlink to this file. Edit `AGENTS.md`.

## Layout

```
nimbus.sh                      # local zsh CLI: start / stop / status / tunnel / debug
nimbus.pkr.hcl                 # Packer golden-image build
plans/                         # long-form improvement plan + measured results
terraform/                     # nimbus.tf, variables.tf, providers.tf, outputs.tf, budget.tf
scripts/lifecycle/             # runs ON THE VM, delivered as GCE metadata
  nimbus-specialize.ps1        #   sysprep-specialize pass: creates the user + Autologon
  nimbus-startup.ps1           #   boot: streaming stack first, then hydration
  nimbus-shutdown.ps1          #   saves -> GCS, then Sunshine config -> GCS
  save-vhdx.ps1                #   manual game-library persist
scripts/packer/                # runs during the image bake
scripts/nimbus-debug.py        # WinRM diagnostics, driven by `./nimbus.sh debug`
.agents/skills/                # access-vm + debug-vm skills (.claude/skills symlinks here)
```

## The one concept you must understand: Session 0 vs Session 1

Almost every strange-looking construct in this repo exists to bridge these.

* **Session 0** — where GCE metadata scripts and WinRM commands run. Elevated, headless,
  non-interactive. It **cannot** touch the user's desktop. GUI installers launched here hang
  forever waiting for dialogs nobody can click.
* **Session 1** — the interactive console session where Steam, Sunshine capture, audio
  endpoints, and display topology actually live. Runs unelevated under UAC.

You cannot cross from 0 to 1 directly. The repo bridges it by registering a **scheduled task**
with `-LogonType Interactive` (add `-RunLevel Highest` when the task also needs elevation),
starting it, waiting for it to finish, then cleaning up. `UserVHDXMount`, `SetSessionDefaults`,
and `SunshineInteractive` are all instances of this pattern.

Corollary: Sunshine must **not** run as the `SunshineService` Windows service — that service is
deliberately disabled in the image, because from Session 0 it cannot capture the screen or bind
audio. See also the readiness trap in Rules, item 6.

## Boot sequence (order is load-bearing)

1. **specialize pass** (`nimbus-specialize.ps1`, `sysprep-specialize-script-ps1` metadata) creates
   `josh_temple032` and configures Autologon — *before* winlogon starts, so no reboot is needed.
   `nimbus-startup.ps1` asserts `AutoAdminLogon=1` and throws if it is missing.
2. **invalidate readiness markers** — first action of the startup script.
3. **restore Sunshine pairing state** from GCS. Must precede any Sunshine launch.
4. **streaming stack**: sunshine.conf, audio services, display topology, launch
   `SunshineInteractive`, register `SunshineStateSync`, publish `nimbus/ready`.
5. **hydration**: local SSD init, VHDX download + mount, Steam library config, Ludusavi restore,
   register `NimbusSaveSync` + `NimbusIdleWatchdog`, publish `nimbus/library`.

Steps 4 and 5 are deliberately in that order, but **not so the user can connect early**. Hydration is
~2/3 of the script and nothing in it is a prerequisite for Sunshine, so launching Sunshine first means
a hydration failure still leaves a reachable desktop to debug from instead of an unreachable VM.

**User-facing tooling must treat `nimbus/ready` alone as NOT ready.** A rig you cannot launch a game
on is not a usable deploy. `wait_for_rig` blocks on `nimbus/ready` AND `nimbus/library`; `status`
reports `PREPARING` until both are set. The two markers exist so the wait can show meaningful
progress and so diagnostics can tell the phases apart — never to advertise a half-ready rig.

## Rules that cost real money to rediscover

1. **Use `gcloud.cmd`, not `gcloud`, in PowerShell.** The bare name resolves to a wrapper that does
   not reliably set `$LASTEXITCODE`, so existence probes silently always-succeed or always-fail.
2. **`2>&1` on a native command breaks the script.** It converts each stderr line into an
   `ErrorRecord`, which the script-wide `$ErrorActionPreference = 'Stop'` treats as *terminating* —
   so gcloud's routine progress chatter aborts the boot. `Invoke-Gcloud` in `nimbus-startup.ps1`
   drops to `Continue` for the duration of the call. This cost one wasted boot cycle.
3. **`gcloud config set` is per-user.** Settings applied by the SYSTEM-context startup script are
   invisible to anything running as the interactive user. Storage tuning is therefore set as
   machine-scope `CLOUDSDK_*` environment variables during the bake, not via `gcloud config`.
4. **Editing a `.ps1` under `scripts/lifecycle/` does nothing on its own.** Those files are inlined
   into instance metadata by `terraform/nimbus.tf`, so a change only takes effect after
   `terraform apply` *and* a fresh VM.
5. **`$ErrorActionPreference = 'Stop'` does not catch native executables.** `gcloud`, `ludusavi`,
   `diskpart`, `icacls`, and `pnputil` failures pass silently unless you check `$LASTEXITCODE`.
6. **An open port 47989 does NOT mean the rig is ready.** `SunshineService` starts during Windows
   boot and answers HTTP 200 within ~16 s of instance creation — roughly 3 minutes before the rig is
   usable — and that instance runs in Session 0 where it cannot capture the desktop. Use the guest
   attributes: `nimbus/ready` (a `sunshine` process with `SessionId > 0`) and `nimbus/library`
   (games mounted at `E:\`). **Ready to a user means both.**
7. **Guest attributes survive a stop/start.** They live on the instance, so a restarted VM still
   advertises the previous run's `nimbus/ready=1`. The startup script clears them first thing.
   (Destroy/recreate is unaffected — a new instance has none.)
8. **Keep remote PowerShell payloads small.** Large script blocks over WinRM fail with "The command
   line is too long." Write a `.ps1` to the VM and execute the path — that is what
   `debug write-file` is for. Complex quoting also mangles through zsh -> Python -> WinRM; prefer a
   file over a clever one-liner.
9. **The serial console buffer is destroyed when an instance reaches TERMINATED.** You cannot read
   shutdown-script output after stopping. Use the on-disk transcript `C:\nimbus-shutdown.log`
   (survives on the boot disk) by starting the VM again *in the same zone*.
10. **`nimbus/ready=0` does not mean failure.** Because of rule 7 the startup script writes `0` to
    both markers as its very first action, then writes the real verdict ~40 s later. Anything that
    reads `0` as a verdict aborts on *every* boot — `wait_for_rig` and `status` both did. The real
    verdict is `ready=0` **with `nimbus/boot-seconds` set**, which is published immediately after it.
11. **Two render endpoints are both named "Speakers".** The Steam Streaming *Microphone* publishes
    one alongside the Steam Streaming Speakers, so `nircmd setdefaultsounddevice Speakers` was a coin
    flip — and when the microphone won, Sunshine captured it and the stream was silent. Bind the
    endpoint by its parent device (`*(Steam Streaming Speakers)*`) and set it via the PolicyConfig
    COM interface. The endpoint **GUID is generated per install**, so never hardcode one; a
    hardcoded GUID in `nimbus-debug.py` made the audio checks fail on every VM but the one it was
    read off.

## Packer rules

1. **WinRM hardening cannot run inside a Packer build.** `winrm set .../auth @{Basic="false"}`
   severs Packer's own live session the instant it applies — the build dies mid-script with
   `Couldn't create shell: 401 - invalid content type`. Splitting it from sysprep does not help.
   The hardening therefore runs on the *gaming VM* in `nimbus-startup.ps1`. Two bakes were lost
   proving this; do not move it back.
2. **`use_iap = true` makes bakes flaky.** The tunnel does not reliably survive a 20-minute build.
   Failures with `connection reset by peer` or `Couldn't create shell: unknown error` are
   **transient — retry before debugging.** Observed 2 genuine failures in 4 attempts.
   `use_iap` is still correct: it is what allowed the `0.0.0.0/0` WinRM firewall rule to be deleted.
3. **Packer leaks a 50 GB disk on every aborted build.** Eight accumulated to ~$16/month before
   being noticed. `run-packer-auto-zone.sh` now sweeps them via `cleanup_zone`; keep that intact.
4. **Steam must be *run* during the bake, not just installed.** Chocolatey only drops the
   bootstrapper; until Steam executes it never unpacks its streaming audio drivers, and the rig
   streams silently. `install-choco-packages.ps1` pre-warms it and waits for
   `SteamStreamingSpeakers.inf` to appear.

## Cost model — the thing that actually matters

Target is **$5-10/month all-in**. Resting cost is ~$1.25-1.70/month (GCS + the ~14.6 GiB image).
Everything else is per-hour, and **streaming egress dominates compute by 2-7x**:

| Moonlight bitrate | Egress/hr | + compute | Hours on ~$8.30/mo |
|---|---|---|---|
| 20 Mbps | $1.08 | **$1.53/hr** | ~5.4 |
| 30 Mbps | $1.62 | $2.07/hr | ~4.0 |
| 60 Mbps | $3.24 | $3.69/hr | ~2.2 |

**Client bitrate is the single biggest cost lever in the project** — set on the Mac, not in this
repo (`defaults write com.moonlight-stream.Moonlight bitrate -int 20000`). Currently 20 Mbps.

Guardrails already in place: `NimbusIdleWatchdog` (shuts down after ~20 min with no Moonlight TCP
connection on 47984/47989, 25-min grace from boot), a $30/month budget alert, and cross-region
zones being opt-in via `./nimbus.sh start --any-region`.

Do **not** spend effort on: image size (~$0.75/mo, ~$0.20 recoverable — `shrink-image.ps1` rides
along with the next bake), Nearline for the VHDX (break-even at best), or hydration copy tuning
(see below).

## Measured performance facts

* **Zero to playable: ~5 minutes** from `./nimbus.sh start`. Breakdown: ~17 s instance creation,
  ~130 s GCE provisioning + Windows booting twice (its own sysprep/specialize reboot), then a ~161 s
  startup script. Streaming comes up at ~40 s into the script and the library at ~161 s, but only the
  latter is "ready" as far as anything user-facing is concerned.
* The startup script is now only ~22% of time-to-playable. The dominant remaining cost is Windows
  booting twice, which is inherent to a sysprepped image — treat ~5 min as close to the floor.
* VHDX hydration: **~178 MB/s** against a measured **345 MB/s** local-SSD write ceiling. A perfect
  copy pipeline would save only ~50 s — **not worth chasing.** If hydration ever needs to be
  genuinely fast (roughly >60-80 GB of games), the answer is a snapshot-backed PD hydrated lazily,
  which removes hydration from the critical path entirely. `SPEC.md`'s historical "700 MB/s" claim
  was never measured.
* `g2-standard-4` has exactly **one** 375 GB local SSD. Any RAID-0 code is dead code.
* `us-east4-b` does not offer the g2 family at all.

## Safe vs destructive commands

| Command | Effect |
| :--- | :--- |
| `./nimbus.sh status` | Read-only |
| `./nimbus.sh debug ...` | Read-only, **except** `run-cmd` / `write-file` |
| `./nimbus.sh tunnel` | Read-only (IAP tunnel to the Sunshine web UI) |
| `./nimbus.sh start` | Creates infrastructure; hunts us-east4 zones (`--any-region` widens) |
| `./nimbus.sh stop` | **Destructive** — stops the VM, then destroys **only the instance** |
| `debug run-cmd` | Arbitrary remote PowerShell as elevated admin |

The `stop`-then-`destroy` ordering is load-bearing: destroying without stopping first skips the
guest shutdown script, which backs up saves to GCS. The destroy is `-target`ed at the instance so
the service account and firewall rules are not cycled (GCP soft-deletes service accounts for 30
days).

## Debugging

`./nimbus.sh debug` opens an **IAP tunnel** to WinRM 5986 (localhost:15986) and points the
diagnostic tool at it. There is no public route to WinRM — 5986 is restricted to `35.235.240.0/20`
and 5985 is not open at all. The password comes from the macOS keychain (`nimbus-vm` /
`josh_temple032`), falling back to the gitignored `.password`.

`nimbus-debug.py` connects with `transport="ntlm"`, **not** pywinrm's default Basic — the startup
script disables Basic auth, and a Basic connection fails with "the specified credentials were
rejected by the server."

```bash
./nimbus.sh debug all                 # human-readable
./nimbus.sh debug all --json | jq     # machine-readable
./nimbus.sh debug check-library       # D:/vhdx/E: mount chain + installed games
./nimbus.sh debug logs startup --tail 100
./nimbus.sh debug logs serial         # works even when WinRM is dead (no tunnel needed)
```

If the VM boots but never becomes reachable, go straight to `logs serial`. See
`.agents/skills/debug-vm/SKILL.md` for a playbook keyed to each failing check, and
`.agents/skills/access-vm/SKILL.md` for remote scripting patterns.

## Verifying a change without booting a VM

There is no test suite. These run offline in seconds and are the only fast feedback available:

```bash
zsh -n nimbus.sh
bash -n scripts/packer/run-packer-auto-zone.sh
python3 -m py_compile scripts/nimbus-debug.py
(cd terraform && terraform validate)      # needs TF_VAR_admin_password; nimbus.sh exports it
packer validate nimbus.pkr.hcl            # needs PKR_VAR_winrm_password
```

PowerShell has **no** local syntax check unless `pwsh` is installed
(`brew install --cask powershell`). Install it before editing lifecycle scripts. As a stopgap, a
brace/here-string balance check catches most structural damage from scripted edits — but it will
not catch semantic errors like rule 2 above.

**Verify against live cloud state, not just the `.tf` files.** A Terraform-only reading of the
firewall once concluded the admin ports were closed when two *unmanaged*, untagged `0.0.0.0/0`
rules were still open. `gcloud compute firewall-rules list` is the source of truth.

## Things a human must do — stop and ask

* **Moonlight pairing.** Requires typing a PIN into the Sunshine web UI. Pairings live in
  `sunshine_state.json`, synced to GCS every 60 s by `SunshineStateSync` and on shutdown. Sunshine
  appears to write that file only once a client pairs, so a rig that has never been paired has
  nothing to persist.
* **Steam login and 2FA.**
* **Persisting newly installed games** — saves back up automatically every 5 min
  (`NimbusSaveSync`), game binaries do not. Someone must run `C:\save-vhdx.ps1` on the VM.
* **GCP Day-0 setup** — billing, the L4 GPU quota increase, and creating both GCS buckets.
  Terraform does not manage the buckets.
* Anything that needs a UAC prompt or a driver-signing dialog — these hang forever over WinRM.

## Unverified — do not assume these work

* **Pairing persistence end to end.** The mechanism is implemented but has never been exercised by
  an actual Moonlight pairing.
* **Shutdown ordering.** `nimbus-shutdown.ps1` uploads saves before the Sunshine config, but this
  has only been reviewed in source, never observed running (see rule 9 for why it is awkward to
  verify). A meaningful test needs a game with a save present.
* **The idle watchdog firing for real.** Its grace period and counter logic were tested directly;
  it has never actually shut a rig down.
* **The audio-default fix on a cold boot.** `set_default_audio.ps1` was verified end to end on a
  running rig — the endpoint was deliberately bound to the microphone, then the generated script
  rebound it correctly — and both generated files parse. What has *not* run is the full path: the
  startup script emitting it at boot and `SetSessionDefaults` invoking it. Per rule 4 that needs a
  `terraform apply` and a fresh VM.
