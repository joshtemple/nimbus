# Project Nimbus — Improvement Plan

**Status (2026-08-02):**

| Phase | State | Notes |
|---|---|---|
| 1 — Stop the bleeding | ✅ done | 8 orphan disks deleted (~$16/mo); `cleanup_zone` sweep added and **observed working** during the Phase 6 bake |
| 2 — Security lockdown | ✅ done | Password rotated to keychain; all literals removed; admin ports IAP-only. **Two unmanaged 0.0.0.0/0 rules found and deleted — see §2.1a** |
| 3 — Boot time | ✅ done, verified | Autologon reboot eliminated (~140 s); Sunshine now live **127 s before** the library finishes; guest-attribute readiness marker replaces the lying port probe |
| 4 — Cost controls | ✅ done, verified | Idle watchdog (logic tested), $30 budget live, cross-region opt-in |
| 5 — Correctness | ✅ done | RAID dead code removed, 5-min save sync, `save-vhdx.ps1` fixed, shutdown reordered. **Shutdown ordering not yet observed — see §5.1a** |
| 6 — Rebake | 🔄 in progress | Steam pre-warm (fixes F2), WinRM hardening, pinned deps, preemptible builder, static work baked out of the boot path |
| 7 — Docs & tidy | ✅ done | README cost section, SPEC corrections, dead files removed, zone-hunt deduplicated |

**Open items requiring a human:** F4 (pair Moonlight once to prove pairing persistence), §5.1a verification
(needs a game with a save), D2 (network-tier latency A/B).
**Authored:** 2026-08-02, from a full audit of the repository and the live `nimbus-rig` GCP project.
**Revised:** 2026-08-02 — reconciled with the Sunshine pairing-persistence work landed by another agent
(see §0.3), and added file-ownership rules for concurrent agents (§0.7).
**Baseline commit:** `4b2292c` (plus uncommitted working-tree changes — see §0.3).

This document is written to be executed by someone (or some agent) with **no prior context**. Read §0 in
full before touching any phase. Each phase is self-contained after that.

---

## Table of contents

- [§0 Orientation](#0-orientation)
  - [0.1 What this project is](#01-what-this-project-is)
  - [0.2 Repository layout](#02-repository-layout)
  - [0.3 Git state at time of writing](#03-git-state-at-time-of-writing)
  - [0.4 Measured ground truth](#04-measured-ground-truth)
  - [0.5 Working conventions and constraints](#05-working-conventions-and-constraints)
  - [0.6 Open decisions that need the owner](#06-open-decisions-that-need-the-owner)
  - [0.7 Concurrent work — file ownership](#07-concurrent-work--file-ownership)
- [§1 Phase 1 — Stop the bleeding](#1-phase-1--stop-the-bleeding)
- [§2 Phase 2 — Security lockdown](#2-phase-2--security-lockdown)
- [§3 Phase 3 — Boot time, no rebake](#3-phase-3--boot-time-no-rebake)
- [§4 Phase 4 — Cost controls](#4-phase-4--cost-controls)
- [§5 Phase 5 — Correctness and robustness](#5-phase-5--correctness-and-robustness)
- [§6 Phase 6 — The rebake](#6-phase-6--the-rebake)
- [§7 Phase 7 — Docs and tidy](#7-phase-7--docs-and-tidy)
- [§8 Appendix: finding-ID cross-reference](#8-appendix-finding-id-cross-reference)

---

## §0 Orientation

### 0.1 What this project is

Nimbus is an **ephemeral cloud gaming rig**: a Windows Server 2022 VM on GCP with an NVIDIA L4 GPU that
streams games to a Mac via Sunshine (host) → Moonlight (client). It is used roughly 1–3 times a month.

The design goal is *near-zero resting cost*. To achieve that, the VM is created on demand and destroyed
afterwards; all persistent state lives in a GCS bucket:

| State | Where it lives | When it moves |
|---|---|---|
| Game binaries | `gs://nimbus-rig-data/steam-library.vhdx` (a virtual disk image) | Downloaded on boot; uploaded only via the manual `save-vhdx.ps1` helper |
| Game saves | `gs://nimbus-rig-data/saves.zip` (produced by Ludusavi) | Restored on boot, backed up on shutdown |
| Sunshine pairing certs/config | `gs://nimbus-rig-data/sunshine-config.zip` | Restored on boot, backed up on shutdown |
| OS + installed software | GCE custom image family `nimbus-base`, built by Packer | Rebuilt only when the bake is re-run |

**Lifecycle.** `./nimbus.sh start` runs `terraform apply` (hunting across candidate zones for Spot
capacity), waits for Sunshine's port to open, and offers to launch Moonlight. `./nimbus.sh stop` stops the
instance (triggering the Windows shutdown script, which uploads saves) and then runs `terraform destroy`.

**The consequence that drives most of this plan:** because `stop` destroys the VM, **every session boots a
brand-new machine from the golden image**. Anything slow in the boot path is paid every single session, and
anything static in the boot path is wasted work that belongs in the image instead.

### 0.2 Repository layout

```
nimbus/
├── nimbus.sh                          # zsh CLI: start | stop | status | tunnel | debug
├── nimbus.pkr.hcl                     # Packer golden-image definition
├── plans/                             # ← this document
├── terraform/
│   ├── nimbus.tf                      # SA, 2 firewall rules, the VM instance
│   ├── variables.tf                   # project/region/zone/bucket/machine_type/image_family
│   ├── providers.tf                   # google provider + GCS remote state backend
│   └── outputs.tf
├── scripts/
│   ├── nimbus-debug.py                # WinRM diagnostic CLI (pywinrm, run via `uv run`)
│   ├── lifecycle/                     # scripts injected into the VM via instance metadata
│   │   ├── nimbus-startup.ps1         # windows-startup-script-ps1  ← runs every boot
│   │   ├── nimbus-shutdown.ps1        # windows-shutdown-script-ps1
│   │   └── save-vhdx.ps1              # manual helper, pulled from metadata to C:\save-vhdx.ps1
│   └── packer/                        # provisioners executed during the bake
│       ├── install-virtual-display.ps1
│       ├── install-nvidia-grid.ps1
│       ├── install-choco-packages.ps1 # Chocolatey + Steam + Ludusavi
│       ├── install-sunshine.ps1
│       ├── install-tools-audio.ps1    # NirCmd, MultiMonitorTool, audio services
│       └── run-packer-auto-zone.sh    # bakes, cycling zones to dodge L4 stockouts
├── .agents/skills/{access-vm,debug-vm}/SKILL.md
├── README.md, SPEC.md, FUTURE_IMPROVEMENTS.md, TODO.md
└── .password                          # gitignored; 27 bytes; WinRM password for nimbus-debug.py
```

Key GCP identifiers: project `nimbus-rig`, region `us-east4`, buckets `nimbus-rig-data` (game state) and
`nimbus-rig-tfstate` (Terraform remote state), instance name `nimbus-spot-rig`, image family `nimbus-base`,
service account `nimbus-gaming-sa`, network tag `nimbus-stream`.

**How the lifecycle scripts reach the VM:** `terraform/nimbus.tf` reads them off disk with `file()` and
injects them as instance metadata. Editing a `.ps1` under `scripts/lifecycle/` therefore requires a
`terraform apply` to take effect — and because metadata changes force instance replacement, in practice you
get the new script on the next `./nimbus.sh start`.

**The interactive-session problem (important context for Phase 3).** GCE startup scripts run as SYSTEM in
Session 0. Sunshine must capture the *interactive* desktop (Session 1), and Steam must run unelevated. The
current design bridges this with Windows Autologon plus scheduled tasks that run as `josh_temple032` with
`-LogonType Interactive`. `.agents/skills/access-vm/SKILL.md` explains this in more depth; read it before
restructuring anything in `nimbus-startup.ps1`.

### 0.3 Git state at time of writing

Baseline commit `4b2292c`. **There are four uncommitted modifications in the working tree** that are part of
the intended design and must not be reverted:

| File | Uncommitted change |
|---|---|
| `nimbus.sh` | `stop` now guards against a nonexistent VM, and runs `terraform destroy -auto-approve` after stopping |
| `scripts/lifecycle/nimbus-startup.ps1` | Autologon block (lines 16–45); three `gcloud` → `gcloud.cmd` fixes; wait loop after `SetSessionDefaults`; **plus the Sunshine pairing-persistence work described below** |
| `scripts/lifecycle/nimbus-shutdown.ps1` | **Substantially restructured for Sunshine pairing persistence** — see below |
| `terraform/variables.tf` | `machine_type` reverted `g2-standard-8` → `g2-standard-4` |

The `machine_type` revert is a real saving and should be committed: the **Windows Server license is billed
per vCPU ($0.04/vCPU-hour) and receives no Spot discount**, so 8→4 vCPUs saves $0.16/hour on licensing alone.

#### Sunshine pairing-persistence work (landed 2026-08-02, after the original audit)

A separate agent implemented Moonlight-pairing durability. This **partially overlaps Phase 3 (S2) and Phase 5
(E2)** and those sections have been revised accordingly. What now exists:

- **`nimbus-startup.ps1` §2.1 (lines 65–120)** — restores `sunshine-config.zip` from GCS *early*, before the
  VHDX download. It first quiesces every Sunshine instance (service + `SunshineInteractive` task + process),
  then extracts, then parses `sunshine_state.json` to log the server `uniqueid` and paired-device count. The
  `SunshineService` disable moved here from its old position further down.
- **`nimbus-startup.ps1` (lines 469–513)** — generates `C:\nimbus\sync-sunshine-state.ps1` and registers a
  **`SunshineStateSync`** scheduled task running as SYSTEM **every 60 seconds**. It SHA256-hashes
  `sunshine_state.json` against a marker file at `C:\nimbus\.sunshine-state-hash` and uploads
  `sunshine-config.zip` to GCS only when the pairing state actually changed.
- **`nimbus-shutdown.ps1` (lines 32–33)** — disables and stops `SunshineStateSync` before the final upload so
  the periodic sync cannot race the authoritative one.
- **`nimbus-shutdown.ps1` §4 (lines 38–76)** — the Sunshine config backup **moved ahead of** the Ludusavi save
  backup, wrapped in try/catch, and now builds its file list by existence-testing each candidate.

**Why this matters:** Sunshine keeps its server `uniqueid` *and* every paired client's certificate in
`sunshine_state.json`. Moonlight keys its host entry on that `uniqueid`, so if Sunshine ever starts before
that file is restored it mints a fresh identity and every client must re-pair. Preserve this invariant in any
restructuring — it is the single most fragile ordering constraint in the boot path.

**One regression this introduced** — see §5.1a. Recommend committing everything as-is before starting further
work, so subsequent phases have a clean diff.

### 0.4 Measured ground truth

Verified against the live project on 2026-08-02. **Several of these contradict `README.md` and `SPEC.md`** —
trust this table, not the docs (fixing the docs is Phase 7).

| Fact | Measured value | What the docs claim |
|---|---|---|
| `steam-library.vhdx` size in GCS | **18.35 GiB** | "250GB" (`SPEC.md:171`) |
| Local SSDs attached to the VM | **1** (`local-ssd-0`) | "2x 375GB striped RAID 0" (`README.md:39`, `SPEC.md:40`) |
| Custom images in the project | 1 (`nimbus-base-v1-1779631048`, 2026-05-24) — clean, no accumulation | — |
| Orphaned Packer disks | **8 × 50 GB `pd-standard`**, all unattached, created 2026-05-23 | — |
| Actual resting cost | **~$19/mo** (~$16 orphan disks + <$1 image + $0.37 GCS) | "~$5/month" (`README.md:3`) |

Two consequences worth internalising:

1. **The library is small (18 GiB), so hydration is *not* the boot bottleneck today.** The dominant boot
   cost is the mandatory reboot (Phase 3, S1). Do not invest in exotic hydration schemes yet.
2. **`g2-standard-4` supports only one local SSD.** The RAID-0 branch in `nimbus-startup.ps1:73` can never
   execute; every boot silently falls through to the single-disk fallback at line 87. See Phase 5, E1.

### 0.5 Working conventions and constraints

- **Destructive `gcloud` commands may be blocked.** The Claude Code permission classifier blocks destructive
  cloud operations (confirmed: `gcloud compute disks delete` was denied during Phase 1). Do not attempt to
  work around this. Print the exact command and have the repository owner run it, e.g. by prefixing with
  `!` in the Claude Code prompt.
- **Read-only `gcloud` calls work fine** and should be used liberally to verify state before and after.
- **Do not trigger a Packer bake casually.** A bake takes 30–60 minutes, requires scarce L4 GPU capacity
  (the same stockouts `run-packer-auto-zone.sh` exists to dodge), and currently runs on an *on-demand*
  GPU VM. All image changes are batched into Phase 6 for exactly this reason.
- **Phase ordering is deliberate.** Phases 1–5 and 7 need no bake. Phase 6 is the single bake. If you are
  tempted to "just also fix this in the image" during Phase 3, don't — add it to the Phase 6 checklist.
- **Test cycle.** The end-to-end test for any boot-path change is: `./nimbus.sh start` → observe time until
  Sunshine's port opens → connect Moonlight → verify Steam sees `E:\SteamLibrary` → `./nimbus.sh stop`.
  Budget ~15 minutes and a few dollars per full cycle.
- **Reading VM logs.** `./nimbus.sh debug logs startup --tail 200` (and `shutdown`, `sunshine`, `gce`).
  The startup transcript on the VM is `C:\nimbus-startup.log`. Arbitrary remote PowerShell is available via
  `./nimbus.sh debug run-cmd '<powershell>'`.
- **PowerShell style.** `nimbus-startup.ps1` sets `$ErrorActionPreference = 'Stop'` globally at line 1.
  Be aware that any terminating error aborts the remainder of the script (Phase 3, E5 addresses this).
- Per the repo's global instructions: **do not leave comments marking that code was removed** — just remove it.

### 0.6 Open decisions that need the owner

Do not guess on these; ask before implementing the affected step.

| # | Decision | Affects | Options |
|---|---|---|---|
| D1 | Rewrite git history to purge leaked passwords? | Phase 2 | Rewriting with `git-filter-repo` invalidates existing clones. Alternative: rotate the credential and leave history, accepting that the old (now-dead) password stays visible. |
| D2 | `network_tier = "STANDARD"` for streaming egress? | Phase 4 | ~30% cheaper egress ($0.085 vs $0.12/GB) but routes over public internet earlier — may add latency to a latency-critical stream. Needs a measured A/B. |
| D3 | Keep one local SSD, or move to `g2-standard-24` for a real 2-disk RAID 0? | Phase 5 | `g2-standard-24` is ~6× the price. Recommendation: keep one disk, delete the dead RAID code, fix the docs. |
| D4 | Billing account ID for the budget resource | Phase 4 | Needed to create `google_billing_budget`; also requires enabling `billingbudgets.googleapis.com`. |
| D5 | Idle-watchdog timeout and grace period | Phase 4 | Suggested: shut down after 20 min with no Moonlight client connected, with a 25-minute grace period from boot. |

### 0.7 Concurrent work — file ownership

**More than one agent is working in this repository.** Before editing, check whether a file is owned by
another workstream. As of 2026-08-02:

| Path | Owner | Rule |
|---|---|---|
| `.agents/skills/**` | another agent (skills + debugging tooling) | **Do not edit.** Coordinate instead. |
| `scripts/nimbus-debug.py` | another agent (skills + debugging tooling) | **Do not edit.** Coordinate instead. |
| `scripts/lifecycle/nimbus-startup.ps1` | shared — pairing work landed 2026-08-02 | Re-read before editing; do not revert §2.1 or `SunshineStateSync` |
| `scripts/lifecycle/nimbus-shutdown.ps1` | shared — pairing work landed 2026-08-02 | Re-read before editing |
| everything else | this plan | — |

Two plan items are affected by this and must be **coordinated rather than executed unilaterally**:

- **§2.3** (retarget `nimbus-debug.py` through an IAP tunnel) — the firewall change in §2.2 *breaks* the
  debugger, so this cannot simply be skipped. Hand the requirement to the tooling owner, or agree an
  explicit handoff, before applying §2.2.
- **§7.8** (`nimbus-debug.py` code cleanups) — drop from this plan unless the tooling owner asks for it.

**Line numbers in this document drift.** Every file reference below is given with a greppable anchor as well;
prefer the anchor when they disagree, and re-verify with `grep -n` before editing.

---

## §1 Phase 1 — Stop the bleeding

**Goal:** recover ~$16/month of orphaned storage and stop the leak that created it.
**Requires:** no rebake, no `terraform apply`. Owner must run one destructive command.
**Findings addressed:** C1.

### 1.1 Why

Packer's `googlecompute` builder deletes its temporary disk only on a *graceful* exit. When a build dies
mid-provision — which is exactly what `run-packer-auto-zone.sh` causes on every stockout, by design — the
50 GB temp disk survives. Eight have accumulated since 2026-05-23 and have been billing for ~71 days at
roughly $0.04/GB-month: **~$16/month, ~$38 already spent.** This is ~85% of the project's entire resting cost.

### 1.2 Step 1 — delete the existing orphans ✅ DONE 2026-08-02

Completed. `gcloud compute disks list --project=nimbus-rig` now returns only `nimbus-spot-rig`. Roughly
$16/month recovered. The command and rationale are retained below for reference and for the sweep in §1.3.

<details>
<summary>Original instructions (owner had to run these — the permission classifier blocks destructive
<code>gcloud</code>)</summary>

The selection was verified safe: it matches exactly the 8 unattached `packer-*` disks and excludes
`nimbus-spot-rig` (the live boot disk, `ATTACHED=1`). GCE custom images are independent copies and do not
reference their source disk, so `nimbus-base-v1-1779631048` has no dependency on these.

```bash
gcloud compute disks list --project=nimbus-rig \
  --filter="name~^packer- AND -users:*" --format="value(name,zone.basename())" \
| while IFS=$'\t' read -r n z; do
    gcloud compute disks delete "$n" --zone="$z" --project=nimbus-rig --quiet
  done
```

**Dry run first** (safe, read-only) — should list 8 names and nothing else:

```bash
gcloud compute disks list --project=nimbus-rig --filter="name~^packer- AND -users:*" --format="value(name)"
```

The 8 expected names, for verification:

```
packer-6a12053c-71dd-74ce-a55f-e7a3c4679db3  (us-east1-b)
packer-6a11e769-5862-fae8-bbc5-e1d9f099b523  (us-east4-a)
packer-6a11ee61-8a17-2679-5792-f40f7f3981ce  (us-east4-a)
packer-6a11ef44-6ade-1e50-4ed1-72fb8498d9b6  (us-east4-a)
packer-6a11f3ff-3786-9162-ba8a-11005d02842c  (us-east4-a)
packer-6a11f63c-f0ce-f501-fe45-6d58670cb40c  (us-east4-a)
packer-6a11f8f7-4a8f-fef8-77ec-ba6af1693a65  (us-east4-a)
packer-6a11fc8b-b9e7-c1a1-4489-cfa3b79b6f00  (us-east4-a)
```

</details>

### 1.3 Step 2 — stop the leak in `run-packer-auto-zone.sh` ✅ DONE 2026-08-02

Implemented. `scripts/packer/run-packer-auto-zone.sh` now defines `PROJECT`, a `cleanup_zone()` and
`cleanup_all_zones()`, calls `cleanup_zone` on all three build-loop exit paths (success, stockout, hard
failure), calls `cleanup_all_zones` on the exhausted-all-zones path, and traps `INT`/`TERM` to sweep after a
Ctrl-C (with a 5-second delay so Packer's own cleanup runs first). Verified with `bash -n` and by running the
filters against the live project.

<details>
<summary>Implementation reference</summary>

Add near the top, after the `ZONES` array:

```bash
PROJECT="nimbus-rig"

# Packer only removes its temp resources on a graceful exit. A stockout abort leaves a 50GB
# disk (and occasionally a GPU instance) billing indefinitely. Sweep the zone we just left.
cleanup_zone() {
  local zone="$1"

  local insts
  insts=$(gcloud compute instances list --project="${PROJECT}" \
            --filter="name~^packer- AND zone:${zone}" --format="value(name)" 2>/dev/null)
  for i in ${insts}; do
    echo "🧹 Deleting leftover Packer instance ${i} in ${zone}..."
    gcloud compute instances delete "${i}" --zone="${zone}" --project="${PROJECT}" --quiet >/dev/null 2>&1
  done

  local disks
  disks=$(gcloud compute disks list --project="${PROJECT}" \
            --filter="name~^packer- AND zone:${zone} AND -users:*" --format="value(name)" 2>/dev/null)
  for d in ${disks}; do
    echo "🧹 Deleting orphaned Packer disk ${d} in ${zone}..."
    gcloud compute disks delete "${d}" --zone="${zone}" --project="${PROJECT}" --quiet >/dev/null 2>&1
  done
}
```

Then call `cleanup_zone "${ZONE}"` on **every** exit path from the build loop — after a successful build,
after a stockout, and after a hard failure — plus once for the final "all zones exhausted" path.

**Safety notes for the implementer:**
- The disk filter includes `-users:*` (unattached only), so a build that is *currently running* is never
  swept: its disk is attached.
- The instance sweep has no such guard, so `cleanup_zone` must only ever be called for a zone whose Packer
  process has already exited. The script is strictly serial, so calling it immediately after the `packer
  build` command returns is safe. **Do not** call it from a background job or a parallel loop.
- Consider also adding an `EXIT` trap that sweeps every candidate zone, to catch the Ctrl-C case (a common
  source of these leaks). Add a short settle delay first so Packer's own cleanup gets a chance to run.

</details>

### 1.4 Verification

```bash
# Should print nothing:
gcloud compute disks list --project=nimbus-rig --filter="name~^packer- AND -users:*" --format="value(name)"
# Should show only nimbus-spot-rig (if a session is running) or nothing:
gcloud compute disks list --project=nimbus-rig
```

---

## §2 Phase 2 — Security lockdown

**Goal:** close an internet-facing RDP/WinRM surface that is protected by a password published in git.
**Requires:** `terraform apply`. No rebake (the `AllowUnencrypted` revert is deferred to Phase 6).
**Findings addressed:** X1, X2.

### 2.1 Why

`terraform/nimbus.tf:15-35` opens TCP **3389 (RDP), 5985 (WinRM cleartext), 5986 (WinRM TLS)** to
`0.0.0.0/0`. Meanwhile:

- the hardcoded build password (now rotated) is committed in `nimbus.pkr.hcl` (lines 23, 34),
  `scripts/lifecycle/nimbus-startup.ps1` (line 22), and `FUTURE_IMPROVEMENTS.md` (line 26), and is present in
  git history (commits `75af734`, `75abd73`).
- `.agents/skills/access-vm/SKILL.md` — **a tracked file** — contains a different plaintext password
  (a second, different plaintext password) and a VM IP in a copy-pasteable code block. Note this does *not* match the current
  `.password` file, so it may already be stale; it is published regardless.
- The Packer metadata at `nimbus.pkr.hcl:34` sets `AllowUnencrypted="true"` and Basic auth, and those
  settings are baked into the image and inherited by every gaming VM.

An internet-facing Windows box with RDP and a published password is found by scanners within hours.

### 2.1a Two unmanaged firewall rules defeat the Terraform fix ⚠️ CRITICAL

**Found 2026-08-02 while verifying the §2.2 apply. This was missed by the original audit, which read the
Terraform files without listing live firewall state.** Fixing `nimbus.tf` alone accomplishes nothing here.

Two rules exist in the project that are **not managed by Terraform** and have **no target tags**, so they
apply to *every* instance in the `default` network and silently re-open the ports §2.2 closes:

| Rule | Ports | Source | Origin |
|---|---|---|---|
| `allow-winrm-ssl-packer` | 5985, 5986 | `0.0.0.0/0` | created manually so Packer could bootstrap WinRM |
| `default-allow-rdp` | 3389 | `0.0.0.0/0` | GCP default VPC rule |

**Both must be deleted** — this is the step that actually closes the hole:

```bash
gcloud compute firewall-rules delete allow-winrm-ssl-packer default-allow-rdp --project=nimbus-rig --quiet
```

Safe because `allow-nimbus-iap-admin` (created in §2.2) already grants 3389 and 5986 from the IAP range
`35.235.240.0/20`. Reach RDP with `gcloud compute start-iap-tunnel nimbus-spot-rig 3389 --local-host-port=localhost:3389`.

**Deleting `allow-winrm-ssl-packer` would break the Packer bake**, which is why `nimbus.pkr.hcl` was changed
at the same time to add `use_iap = true` and `tags = ["nimbus-stream"]`. The tag is required so
`allow-nimbus-iap-admin` matches the temporary build instance. **Phase 6 must verify this works on the first
bake** — if IAP tunneling fails, recreate a *tagged, temporary* rule for the build rather than restoring an
untagged `0.0.0.0/0` one.

`default-allow-ssh` (tcp:22, `0.0.0.0/0`) also exists. Left in place: this is a Windows image with no SSH
server, so it is not an exposure. Delete it too if you want the tidier posture.

**Lesson for later phases: verify against live cloud state, not just the `.tf` files.**

### 2.2 Step 1 — firewall

The correct pattern already exists in the file: `google_compute_firewall.iap_sunshine_firewall`
(`nimbus.tf:38-50`) restricts port 47990 to `35.235.240.0/20`, GCP's IAP range.

1. In `google_compute_firewall.sunshine_firewall`, **remove `"3389"`, `"5985"`, `"5986"`** from the TCP
   ports list. Leave `47984`, `47989`, `48010` and the whole UDP block — those must face the internet for
   Moonlight to connect.
2. In `iap_sunshine_firewall`, **add `"3389"` and `"5986"`**. Rename the resource and its `name` to
   something like `allow-nimbus-iap-admin` since it is no longer Sunshine-specific.
3. **Drop 5985 entirely.** It is cleartext WinRM; `nimbus-debug.py` uses 5986 (see its `winrm.Session` URL).

Optionally, tighten the remaining public Sunshine ports to the owner's home IP via a `source_ranges`
variable — but note a residential IP changes, and a wrong value means a dead stream with a confusing symptom.

### 2.3 Step 2 — fix `nimbus.sh debug`, which this change breaks

**This is a hard dependency, not an optional nicety.** `nimbus.sh` `debug` (lines ~314–340) resolves the
VM's *public* IP and passes it to `nimbus-debug.py`, which connects to `https://<host>:5986/wsman`. Once
5986 is IAP-only, that connection fails.

Fix: open an IAP tunnel and point the debugger at localhost. Sketch:

```bash
gcloud compute start-iap-tunnel "$VM_NAME" 5986 \
    --local-host-port=localhost:5986 --zone="$ZONE" --project="$PROJECT" &
TUNNEL_PID=$!
trap 'kill $TUNNEL_PID 2>/dev/null' EXIT
# wait for the local port to accept connections before proceeding
uv run python3 "$SCRIPT_DIR/scripts/nimbus-debug.py" --host 127.0.0.1 --password "$PASSWORD" "$@"
```

`nimbus-debug.py` already passes `server_cert_validation='ignore'`, so the hostname mismatch against the
VM's self-signed cert is not a problem.

### 2.4 Step 3 — credentials

1. **Scrub `.agents/skills/access-vm/SKILL.md`**: replace the password literal and the hardcoded IP in the
   Python boilerplate with a read from the gitignored `.password` file and a note to get the IP from
   `./nimbus.sh status`.
2. **Delete `FUTURE_IMPROVEMENTS.md`** — it documents Autologon as future work, but Autologon is already
   implemented in `nimbus-startup.ps1:16-45`. It is stale *and* it leaks the password. (Also listed in Phase 7;
   do it here, since it is a credential leak.)
3. **Rotate the password** and stop hardcoding it. Recommended approach:
   - Add a `random_password` resource in Terraform, store it in Secret Manager, and grant
     `nimbus-gaming-sa` `roles/secretmanager.secretAccessor` on it.
   - Have the specialize/startup script fetch it at boot instead of holding a literal.
   - Simpler fallback if Secret Manager feels heavy for this threat model: pass the password in as a
     Terraform variable sourced from the gitignored `.password` file and inject via instance metadata.
     Metadata is readable by anyone with project read access — acceptable for a single-owner project, but
     worse than Secret Manager.
   - Packer's `winrm_password` also needs updating; a bake-time-only credential can be a `packer` variable
     fed from the environment rather than a literal in the HCL.
4. **Git history** — see decision **D1** in §0.6. Ask before rewriting.

### 2.5 Verification

```bash
# 3389/5985/5986 should NOT appear in the public rule:
gcloud compute firewall-rules describe allow-nimbus-gaming-stream --project=nimbus-rig \
  --format="value(allowed[].ports,sourceRanges)"
# The IAP rule should show 3389, 5986, 47990 from 35.235.240.0/20:
gcloud compute firewall-rules describe allow-nimbus-iap-admin --project=nimbus-rig \
  --format="value(allowed[].ports,sourceRanges)"
# Should find nothing:
# substitute the actual old credential strings when running this check
grep -rn "<old-password-1>\|<old-password-2>" --exclude-dir=.git --exclude-dir=.venv .
```
Then confirm from a machine on the internet that 3389 is closed, and that `./nimbus.sh debug status` still
works through the tunnel.

---

## §3 Phase 3 — Boot time, no rebake

**Goal:** cut ~2–3 minutes off every session. This is the phase the owner will actually feel.
**Requires:** edits to `scripts/lifecycle/*.ps1` + `terraform/nimbus.tf`, then `terraform apply` and one boot.
**Findings addressed:** S1, S2, S3, S5, E5.

### 3.0 Step 0 — measure the baseline first

Do not optimise blind. Before changing anything, run one `./nimbus.sh start` and capture timings:

```bash
./nimbus.sh debug logs startup --tail 400
```

The transcript at `C:\nimbus-startup.log` already carries a start timestamp. Add per-section stopwatch
logging (a `$sw = [Diagnostics.Stopwatch]::StartNew()` and a `Write-Host "[TIMING] <section>: $($sw.Elapsed)"`
per numbered section) so the effect of each change below is measurable. Record the baseline in this file
under §3.6 before proceeding.

Expected rough baseline: ~4–6 minutes total, of which the reboot in S1 is ~90–120 seconds.

### 3.1 S1 — eliminate the per-session reboot (biggest single win)

**The problem.** `nimbus-startup.ps1:16-45` (anchor: `# 1.1. Configure Windows Autologon`) checks whether
`AutoAdminLogon` is set; on a fresh VM it isn't,
so the script creates the user, writes the Winlogon registry keys, calls `Restart-Computer -Force`, and
exits. Windows then boots a second time and the entire startup script runs again from the top. Because
`./nimbus.sh stop` destroys the VM, **every session is a fresh VM, so every session pays this reboot.**

**The fix.** GCE supports a `sysprep-specialize-script-ps1` metadata key, which runs during the Windows
*specialize* pass on first boot — **before winlogon starts**. Setting the Autologon keys there means they are
already in place for the very first interactive logon, so no reboot is needed.

The specialize pass runs only on the first boot after sysprep. That is exactly right here: the VM is
recreated from the sysprepped image every session, so every boot is a first boot.

1. Create `scripts/lifecycle/nimbus-specialize.ps1` containing the user creation + Winlogon registry block
   currently at `nimbus-startup.ps1:16-45` — **without** the `Restart-Computer` and `exit 0`.
2. Delete that block from `nimbus-startup.ps1`.
3. Register it in `terraform/nimbus.tf`'s `metadata` map:

```hcl
metadata = {
  bucket-name                   = var.bucket_name
  sysprep-specialize-script-ps1 = file("${path.module}/../scripts/lifecycle/nimbus-specialize.ps1")
  windows-startup-script-ps1    = file("${path.module}/../scripts/lifecycle/nimbus-startup.ps1")
  windows-shutdown-script-ps1   = file("${path.module}/../scripts/lifecycle/nimbus-shutdown.ps1")
  save-vhdx-script              = file("${path.module}/../scripts/lifecycle/save-vhdx.ps1")
}
```

**Gotchas:**
- Specialize does *not* re-run if the VM is merely stopped and started rather than destroyed and recreated.
  That is fine — the registry keys persist on the boot disk. But it means you cannot test this by
  stop/starting an existing VM; you must destroy and recreate.
- The GCE agent manages the built-in `Administrator` account during specialize. `josh_temple032` is a
  separate local account, so there is no conflict, but do not move the Autologon user to `Administrator`.
- Keep the block idempotent (the existing `if (!(Get-LocalUser ...))` guard), and keep logging — specialize
  output lands in the GCE serial console, retrievable via
  `gcloud compute instances get-serial-port-output nimbus-spot-rig --zone=<zone> --project=nimbus-rig`.
- If specialize fails, the VM may come up without an interactive session and Sunshine will never bind.
  Verify on the very first test boot before assuming success.

### 3.2 S2 — start Sunshine before hydrating the library

**The problem.** `nimbus-startup.ps1` is strictly serial: RAID init → VHDX download → icacls → Steam VDF →
recycle-bin purge → saves restore → Sunshine config → firewall → audio → drivers → *then* Sunshine starts
(line ~446). Nothing before section 6 is a prerequisite for Sunshine accepting a Moonlight connection.

**Partially done already.** The pairing work described in §0.3 moved step 2 below into position — the
Sunshine config restore now runs at `nimbus-startup.ps1` §2.1 (anchor: `# 2.1. Restore Sunshine identity`),
ahead of the VHDX download. **Do not undo this.** What remains is moving the *launch* forward to join it.

**The fix.** Reorder into a short critical path plus a background job:

*Critical path (must finish before Sunshine starts):*
1. Bucket name from metadata.
2. Sunshine config restore from GCS (`sunshine-config.zip` — carries the server `uniqueid` and the **pairing
   certificates**; must land before Sunshine launches or every client re-pairs). — **already done, §2.1**
3. Display/audio session defaults (`SetSessionDefaults` task).
4. Launch the `SunshineInteractive` task. — **still at the end of the script; this is the work**

*Background job (`Start-Job`):*
5. Disk init + VHDX download + mount + drive-letter assignment.
6. Steam library VDF setup.
7. Ludusavi save restore.

**Extra constraint from the pairing work:** `SunshineStateSync` (registered near the end of the script) must
be registered *after* Sunshine launches, and its 60-second timer means a pairing performed in the first
minute of a session is not yet durable. Consider firing one sync immediately after the first successful
Moonlight pairing rather than waiting for the timer.

**Gotchas:**
- Steam must not be launched until `E:\` is mounted, or it will mark the library missing and may reset
  `libraryfolders.vdf`. Confirm how Steam is currently started (autologon Run key vs. scheduled task) and
  gate it on the background job completing.
- The VHDX mount currently runs via a scheduled task under the interactive user (`nimbus-startup.ps1:139-165`)
  to dodge UAC loopback isolation — see `.agents/skills/access-vm/SKILL.md` §2–3. That constraint survives
  the reorder; the task still needs an interactive session to exist, which after S1 it will, earlier.
- Because the library is only 18 GiB today, expect a modest win now — but this is what keeps boot time flat
  as the library grows.

### 3.3 S3 — stop re-ACLing the entire game library every boot

`nimbus-startup.ps1:203-205` (anchor: `icacls.exe E:`) runs:

```powershell
icacls.exe E:\ /grant "josh_temple032:(OI)(CI)F" /T /Q
icacls.exe E:\SteamLibrary /grant "josh_temple032:(OI)(CI)F" /T /Q
icacls.exe E:\SteamLibrary /grant "*S-1-5-32-545:(OI)(CI)F" /T /Q
```

`/T` recurses every file in the mounted VHDX. These ACLs are stored *inside* the VHDX and persist across
mounts, so this is redundant work that scales with library size — minutes per boot on a large library.

**Fix:** run the recursive pass **once, manually**, then remove `/T` from the boot path, keeping only the
root grants with `(OI)(CI)` inheritance so newly created files inherit correctly.

One-time pass via `./nimbus.sh debug run-cmd 'icacls.exe E:\SteamLibrary /grant "josh_temple032:(OI)(CI)F" /T /Q'`.

Note the same section also purges `$RECYCLE.BIN` recursively on D: and E: (lines 229-237); that is minor but
can be folded into the background job.

### 3.4 S5 — remove fixed sleep/poll latency

Roughly 35 seconds of the boot is pure waiting (anchor: `Start-Sleep -Seconds 1`):
- `nimbus-startup.ps1:~214-218` — 30s poll loop on the `UserVHDXMount` task, 1-second granularity.
- `nimbus-startup.ps1:~443-447` — 30s poll loop on `SetSessionDefaults`, 1-second granularity.
- `nimbus-startup.ps1:449` — an unconditional `Start-Sleep -Seconds 3`.

A further `Start-Sleep -Seconds 2` was added in §2.1 by the pairing work, to let Sunshine fully exit before
the state restore. That one is load-bearing; leave it.

Change both poll loops to 250 ms granularity (keeping the same total timeout), and replace the blind 3-second
sleep with an actual check that the primary display changed — e.g. poll `MultiMonitorTool /scomma` output, or
check the primary monitor via WMI, with a short timeout fallback.

### 3.5 E5 — make Sunshine launch unconditionally

`nimbus-startup.ps1:1` sets `$ErrorActionPreference = 'Stop'` globally. Any terminating error anywhere —
a transient GCS blip, a missing driver INF, a disk that enumerates slowly — aborts the script before Sunshine
ever launches. The symptom the owner sees is just "port 47989 never opened," with no obvious cause.

**Fix:** wrap each numbered section in `try { ... } catch { Write-Warning "Section N failed: $_" }` so a
failure degrades rather than aborts, and ensure the Sunshine launch is the last thing in the script — or
better, in a `finally` block. A rig that boots without its game library is recoverable; a rig that boots
without Sunshine is a dead session.

### 3.5a "Sunshine port is open" is not a valid readiness signal ⚠️

**Found 2026-08-02 during the Phase 3 verification boot.** Both `wait_for_sunshine` (`nimbus.sh`) and the
`status` command's `READY (Active)` indicator test whether TCP 47989 accepts a connection. That test fired
**25 seconds after instance start**, while the GCE guest agent was still bootstrapping and before the startup
script had run at all. The endpoint answered `HTTP 200`.

**Mechanism confirmed 2026-08-02** on a second boot, with controls. At 16 s after instance creation, port
47989 was already `OPEN` while `nimbus/ready` correctly returned HTTP 404. Control probes ruled out a
false positive from `nc`: ports 47990 (IAP-only) and 22 (allowed by `default-allow-ssh`, nothing listening)
both correctly reported `closed`. The serial console then showed the first
`Initializing Google Guest Agent` at 18:52:56Z — **3 seconds before** the successful probe, and a full boot
cycle *before* the startup script runs.

The cause: `SunshineService` is installed in the golden image and starts automatically during Windows boot
— on the very first boot, before GCE's specialize reboot and long before `nimbus-startup.ps1` executes. So port 47989 belongs to a **Session 0 / SYSTEM** Sunshine that
*cannot capture the interactive desktop*. The startup script then deliberately kills it
(`Stop-Service SunshineService`, §2.1) and later relaunches Sunshine as the interactive `SunshineInteractive`
scheduled task.

**Consequences:**
- `./nimbus.sh start` can announce "Sunshine is active and listening! Ready to stream." while the rig is
  minutes away from being usable, then invite the user to launch Moonlight into a black screen or a
  connection that drops the moment the script quiesces the service.
- `./nimbus.sh status` can report `READY (Active)` for the same wrong reason.
- **Any before/after boot-time measurement based on this signal is meaningless.** Phase 3's timing table must
  not use it.

**Fix — publish an explicit readiness marker via GCE guest attributes:**

1. Add `enable-guest-attributes = "TRUE"` to the instance metadata in `terraform/nimbus.tf`.
2. At the very end of `nimbus-startup.ps1`, after `SunshineInteractive` has been started, PUT a marker:
   ```powershell
   Invoke-RestMethod -Method PUT -Uri "http://metadata.google.internal/computeMetadata/v1/instance/guest-attributes/nimbus/ready" `
       -Headers @{"Metadata-Flavor" = "Google"} -Body "1"
   ```
3. Have `wait_for_sunshine` poll it instead of the raw port:
   ```bash
   gcloud compute instances get-guest-attributes "$VM_NAME" --zone="$ZONE" --project="$PROJECT" \
       --query-path=nimbus/ready --format="value(value)" 2>/dev/null
   ```
4. Keep the port probe as a *secondary* condition, not the primary one.

Better still, combine with a check that Sunshine is running in a non-zero session, which is the property
that actually matters:
```powershell
(Get-Process sunshine -ErrorAction SilentlyContinue).SessionId -gt 0
```

**This should land before S2** (§3.2), because S2 moves the Sunshine launch earlier and would otherwise make
the false-ready window wider, not narrower.

#### ✅ IMPLEMENTED AND VERIFIED 2026-08-02

- `terraform/nimbus.tf`: added `enable-guest-attributes = "TRUE"`.
- `nimbus-startup.ps1`: after launching `SunshineInteractive`, polls up to 30 s for a `sunshine` process with
  `SessionId -gt 0`, then PUTs `nimbus/ready` (`1` or `0`) and `nimbus/boot-seconds`.
- `nimbus.sh`: new `nimbus_ready_state()`; `wait_for_sunshine` now polls the guest attribute every 5 s
  instead of probing the port, and distinguishes ready / degraded / pending. This also fixed **E6** — the
  loop now uses `$SECONDS` wall-clock rather than the old fictional counter.
- `status` reports `READY (Interactive)` / `DEGRADED (Sunshine not interactive)` / `PENDING (Hydrating...)`.

Verified on a live boot: `nimbus/ready = 1`, `nimbus/boot-seconds = 166`, and `./nimbus.sh status` printed
`READY (Interactive)`. Because `ready=1` is only written when a `sunshine` process is found with
`SessionId ≥ 1`, that value is positive proof Sunshine is capturing the interactive desktop — which the old
port probe never established.

### 3.6 Verification and results

**Measured 2026-08-02** on a real boot (instance `nimbus-spot-rig`, us-east4-c, image
`nimbus-base-v1-1779631048`):

| Metric | Value |
|---|---|
| Instance start → OS boot | 117 s |
| OS boot → startup script start | 44 s |
| Startup script wall time | **196.1 s** |
| **Total: instance start → script complete** | **356 s (5 m 56 s)** |
| `Nimbus Startup Script Initiated` occurrences | **1** |
| Autologon reboots | **0** ✅ |

**S1 confirmed.** The script ran exactly once, logged `Autologon confirmed active for josh_temple032`, and
never triggered the Autologon reboot. The specialize-pass approach works.

**Correction (measured on the second verification boot):** the OS still boots **twice**, and that is normal —
it is GCE's own sysprep/specialize reboot, which happens on every fresh instance regardless of this change.
Serial console shows two `Initializing Google Guest Agent` events (e.g. 18:52:56Z and 18:54:21Z, ~85 s apart).
What S1 removed is the **third** boot, the one the Autologon block used to force.

So the sequence is now:

| | Before | After |
|---|---|---|
| Boot 1 | specialize, then GCE reboots | specialize **configures Autologon**, then GCE reboots |
| Boot 2 | startup script runs, sets Autologon, **forces reboot 3** | startup script runs **to completion** |
| Boot 3 | startup script re-runs from the top | — |

Revised saving ≈ **140 s (~2.3 min)**: one OS boot cycle (~85 s) + the script-start delay (~44 s) + the ~13 s
of pre-reboot work that had to be redone. Slightly less than the first estimate of 175 s, which was derived
from a misreading of `LastBootUpTime` as the first boot when it was actually the post-specialize boot.

Per-section breakdown:

```
[TIMING] Autologon check + gcloud cfg     +  13.2s  (total   13.2s)
[TIMING] Metadata + helper script         +   0.9s  (total   14.0s)
[TIMING] Sunshine pairing restore         +  21.1s  (total   35.2s)
[TIMING] Local SSD init                   +  12.1s  (total   47.3s)
[TIMING] VHDX hydrate + mount             + 129.8s  (total  177.1s)   <-- 66% of total
[TIMING] Steam library config             +   0.0s  (total  177.1s)
[TIMING] Recycle bin purge                +   0.0s  (total  177.1s)
[TIMING] Ludusavi save restore            +   5.1s  (total  182.2s)
[TIMING] Sunshine config                  +   0.0s  (total  182.2s)
[TIMING] Firewall/audio/display/Sunshine  +  13.9s  (total  196.1s)
```

#### Follow-ups this measurement exposed

**F1 — VHDX hydration runs at ~145 MB/s, not the ~700 MB/s claimed in `SPEC.md:7`.** ⚠️ PARTIALLY ADDRESSED
18.35 GiB in 129.8 s. This is now 66% of startup-script time and will dominate completely as the library grows.

**Attempted fix (2026-08-02):** hypothesis was that ~145 MB/s ≈ gcloud's default 4 sliced-download components
× ~36 MB/s each. Set `storage/sliced_object_download_max_components 16` and
`storage/sliced_object_download_threshold 50MiB` in `nimbus-startup.ps1`.

**Result: real but modest — 129.8 s → 105.9 s (−18%), i.e. 145 MB/s → 178 MB/s.** Worth keeping, but the
hypothesis was mostly wrong: component count was not the dominant limiter. **Do not assume this is solved.**
Remaining suspects, in rough order of likelihood:
- NTFS write throughput to the single local SSD with a 64 KB allocation unit
- gcloud/Python per-chunk overhead (a `python` process is not a fast byte pump)
- The 50 GB `pd-balanced` boot disk, if any staging touches it
- Single-threaded write-side assembly regardless of how many download streams there are

#### F1 experiment result — 2026-08-02 — VERDICT: stop micro-tuning, the ceiling is only ~2× away

Measured on a live rig (`us-east1-c`), sequential 1 MB-buffered writes:

| Target | Throughput |
|---|---|
| `D:\` — local NVMe SSD, 64 KB allocation unit | **345.4 MB/s** (4096 MB in 11.9 s) |
| `C:\` — 50 GB `pd-balanced` boot disk | **150.5 MB/s** (2048 MB in 13.6 s) |
| Observed hydration (in-region, 16 components) | 178 MB/s |
| Observed hydration (in-region, default) | 145 MB/s |
| Observed hydration (cross-region, 16 components) | 165 MB/s |

**Conclusion: the local SSD is not the hard cap, but the headroom is bounded.** Hydration runs at ~52% of
what the disk can absorb. Even a perfect copy pipeline saturating the disk would finish 18.35 GiB in ~54 s
versus today's ~106 s — a further **~50 s**, on a ~190 s startup script. Worth having, not worth a long hunt.

**Recommendation:** keep the 16-component setting (a measured, free 18%). Do **not** invest further in copy
tuning. If hydration ever needs to be genuinely fast, the answer is **S8** — a snapshot-backed PD hydrated
lazily in the background — which removes hydration from the critical path entirely rather than making it
54 s instead of 106 s.

**Suggestive but unproven:** `C:\` writes at 150.5 MB/s and the *untuned* hydration rate was 145 MB/s. If
gcloud stages sliced-download components through `%TEMP%` (which lives on `C:`), that would explain the
original ceiling exactly. The test intended to prove this did not run — see below.

#### Flaws in the F1 test design, for whoever repeats it

Three sub-tests failed for reasons that were my error, not the system's. Do not read them as findings:

1. **`gcloud storage cp <obj> NUL` fails (exit 1).** `NUL` is not a valid gcloud destination — it tries to
   create a file. There is no trivial network-only measurement this way; use a range read or a throwaway
   subdirectory instead.
2. **Downloads to `D:\__dl.vhdx` failed with
   `Could not create directory [D:\]: Permission denied`.** Writing to the *root* of `D:` is not permitted
   for `josh_temple032`; the real startup script writes to `D:\nimbus\` (created and ACL'd as SYSTEM), which
   is why production hydration works. **Always target a subdirectory in tests.**
3. **`gcloud config get storage/sliced_object_download_max_components` returned `(unset)`.** This is *not*
   evidence the setting failed to apply. **gcloud config is per-user**: the startup script sets it as SYSTEM,
   while `nimbus.sh debug` runs as `josh_temple032` and therefore reads a different config. The setting was
   live during hydration.

   **However this is a real latent fragility worth fixing:** any gcloud invoked outside the SYSTEM context —
   `save-vhdx.ps1` when run interactively, for instance — silently gets *different* storage settings. Either
   set these machine-wide via `CLOUDSDK_*` environment variables at the machine scope during the Phase 6
   bake, or set them explicitly in every script that calls gcloud. Filed as a Phase 6 item.

4. Also observed: the `E:` volume (the VHDX) is formatted with a **4096-byte** allocation unit, not the
   64 KB that `D:` uses and that `README.md:39` advertises for Steam I/O. The 64 KB applies only to the
   host volume; the VHDX's internal filesystem was created by the `diskpart` bootstrap with defaults. Worth
   correcting when E1 is addressed — a fresh VHDX should be formatted `fs=ntfs unit=65536`.

**F2 — the Steam Streaming audio drivers are absent from the golden image.**
```
WARNING: Steam Streaming Speakers driver inf not found at C:\Program Files (x86)\Common Files\Steam\drivers\...
WARNING: Steam Streaming Microphone driver inf not found at ...
```
Cause: `install-choco-packages.ps1` installs Steam but never *runs* it, so Steam never unpacks its streaming
drivers. Streaming audio is therefore probably broken. **This is fixed by S7 (pre-warm Steam) in Phase 6** —
which was filed as a boot-time optimisation but is really a correctness fix. Raise its priority.

**F3 — `Found  raw NVMe disks.` prints an empty count.**
`$PhysicalDisks.Count` is empty rather than `0` when the pipeline returns nothing. Cosmetic, but it confirms
E1: the RAID-0 branch is dead code on a single-local-SSD machine. Wrap in `@(...)` when fixing E1.

**Still outstanding in Phase 3:** S2 (§3.2) and the readiness marker (§3.5a). Do §3.5a first — S2 widens the
false-ready window that §3.5a exists to close.

**F4 — the pairing-persistence chain is still UNVERIFIED end-to-end.**
The expectation was that a graceful shutdown would upload a `sunshine_state.json` and close the loop. It did
not. The archive uploaded at 18:48:29Z contains only:

```
credentials\cacert.pem
credentials\cakey.pem
apps.json
sunshine.conf
```

The shutdown script behaved correctly — it existence-tests each candidate and `sunshine_state.json` was
genuinely absent. The reason is that **no Moonlight client paired during the test**: Sunshine ran headless
for ~90 s and appears to write that file on pairing, not merely on startup.

So the server CA identity (`cacert.pem`/`cakey.pem`) persists, but the **paired-client list does not yet**,
because there has never been one to persist. This is not evidence the mechanism is broken — it is evidence
it is untested.

**To verify (needs a human at a Moonlight client):** start the rig, pair Moonlight, confirm
`sunshine_state.json` appears in `C:\Program Files\Sunshine\config`, wait ~60 s for `SunshineStateSync` to
fire, `./nimbus.sh stop`, then re-download `gs://nimbus-rig-data/sunshine-config.zip` and confirm the file is
inside. Then start again and confirm Moonlight connects **without** a re-pair prompt.

Note `sunshine-config.zip.pre-fix.bak` (18:11:59Z) also exists in the bucket from the other agent's testing.

---

## §4 Phase 4 — Cost controls

**Goal:** put a ceiling on the two costs that can run away — forgotten VMs and streaming egress.
**Requires:** `terraform apply`; one new scheduled task on the VM (deliverable via the startup script).
**Findings addressed:** C2, C3, C4.

### 4.1 C4 — idle watchdog (highest expected value in this phase)

Nothing currently stops the VM if the owner walks away. At roughly $0.45/hour of compute plus egress, a VM
left running overnight costs ~$5 and over a weekend ~$25 — more than a year of post-Phase-1 resting cost.

**Implementation sketch.** A scheduled task on the VM, running every 2 minutes, that checks for an active
Moonlight connection and shuts down after N consecutive idle checks:

```powershell
# Moonlight holds a TCP control connection to Sunshine on 47984/47989 for the session duration.
$active = Get-NetTCPConnection -LocalPort 47984,47989 -State Established -ErrorAction SilentlyContinue
```

- Persist the consecutive-idle count in a file (e.g. `C:\temp\idle-count.txt`) since the task is stateless
  between runs.
- **Grace period is essential**: the VM is idle by definition during boot and before the owner connects.
  Suppress the watchdog for the first ~25 minutes of uptime (compare against
  `(Get-CimInstance Win32_OperatingSystem).LastBootUpTime`).
- On trigger, call `gcloud compute instances stop` — or simply `Stop-Computer`, which fires the Windows
  shutdown script (saves backup) and leaves the instance TERMINATED. Prefer the latter: it exercises the
  existing save-backup path. The owner then runs `./nimbus.sh stop` to complete the `terraform destroy`.
  Consider having the watchdog note this in a file the CLI can surface on next `status`.
- See decision **D5** for the timeout values.

**Test it deliberately** before trusting it: verify it does *not* fire during a normal session with a paused
game, and *does* fire after disconnecting Moonlight.

### 4.2 C4b — billing budget

Add a `google_billing_budget` resource with an email notification threshold (suggest $30/month, alerting at
50%/90%/100%). Requires the billing account ID (**decision D4**) and the `billingbudgets.googleapis.com` API
enabled. This is a backstop, not a control — it notifies, it does not cap.

### 4.3 C2 — streaming egress

`SPEC.md:166` claims "egress costs are functionally zero." That is true for GCS→VM reads within a region, but
ignores the actual product: **Moonlight video leaving GCP is internet egress**, billed around $0.12/GB
(Premium tier, North America, first 10 TiB).

| Moonlight bitrate | Egress/hr | Approx cost/hr |
|---|---|---|
| 20 Mbps | 9 GB | $1.08 |
| 30 Mbps | 13.5 GB | $1.62 |
| 50 Mbps | 22.5 GB | $2.70 |

Against ~$0.45/hour of compute (Spot `g2-standard-4` + Windows license), **egress is the dominant running
cost** — roughly 6× compute at 50 Mbps.

Actions:
1. **Document a recommended Moonlight bitrate** (~20–25 Mbps; AV1 on an L4 looks excellent there at
   1440p120). Going 50→25 Mbps roughly halves the bill. This is a client-side setting, so it belongs in
   `README.md`, not in code.
2. **Evaluate `network_tier = "STANDARD"`** on the instance's `access_config` — decision **D2**. Measure
   latency both ways before committing.
3. **Correct the cost section of `SPEC.md`** to include egress (overlaps Phase 7).

All per-GB figures above are list prices — validate against the actual billing export before acting.

### 4.4 C3 — make cross-region zones opt-in

`nimbus.sh` (lines ~114–120 and ~167–173) warns when a candidate zone is outside `us-east4` and then proceeds
anyway. Cross-region GCS reads bill ~$0.02/GB: trivial at today's 18 GiB (~$0.37/boot), but **$5 per boot** at
a 250 GB library.

Fix: restrict `CANDIDATE_ZONES` to `us-east4` by default and require an explicit flag
(`./nimbus.sh start --any-region`) to widen the hunt. Alternatively move the bucket to dual-region so more
zones read free — but that raises storage cost, so weigh it against how often stockouts actually occur.

---

## §5 Phase 5 — Correctness and robustness

**Goal:** fix latent bugs, including one that can lose game saves.
**Requires:** `terraform apply`; no rebake.
**Findings addressed:** E1, E2, E3, E4, E6.

### 5.1 E2 — Spot preemption will probably lose game saves (most important item here)

`SPEC.md:162` states Ludusavi exists precisely because "Spot instances can be preempted with a 30-second
warning." But within those 30 seconds `nimbus-shutdown.ps1` must: kill processes, sleep 5 seconds, back up
and upload the Sunshine config, then run a full Ludusavi backup, `Compress-Archive`, and upload. **That will
not complete in 30 seconds.** The stated protection does not hold on the path it was designed for.

**Half of this is now solved — for Sunshine only.** The pairing work in §0.3 added `SunshineStateSync`, a
60-second hash-gated sync of `sunshine_state.json` to GCS. Pairing state now survives preemption.
**Game saves still do not.**

**Fix: replicate the `SunshineStateSync` pattern for Ludusavi.** The implementation already exists and is
proven — copy its shape rather than inventing a new one:

- Generate a sync script the same way (`C:\nimbus\sync-sunshine-state.ps1` is the model).
- Register a SYSTEM scheduled task on a repeating trigger. Use **5 minutes**, not 60 seconds: a Ludusavi
  backup scans the filesystem and is far heavier than hashing one JSON file.
- Hash-gate the upload against a marker file so unchanged saves cost nothing.
- Have `nimbus-shutdown.ps1` disable and stop it before the final upload, exactly as it does for
  `SunshineStateSync` (lines 32–33).

Preemption then costs at most ~5 minutes of progress instead of the entire session.

### 5.1a Shutdown ordering regression introduced by the pairing work

**New finding, 2026-08-02.** The pairing work moved the Sunshine config backup **ahead of** the Ludusavi save
backup in `nimbus-shutdown.ps1` (§4 at line 38, §5 at line 78), reasoning that the small upload "must never be
starved by the multi-GB save upload."

That reasoning is now inverted by `SunshineStateSync`. On the preemption path, pairing state was already
synced within the last 60 seconds, so the shutdown script's Sunshine upload is **redundant** — while the game
saves, which have *no* periodic sync, are the only thing genuinely at risk. The current order spends several
seconds of a ~30-second budget re-uploading something already safe, ahead of the one thing that is not.

**Fix:** move the Sunshine config backup back *after* the Ludusavi save backup. Nothing is lost: the periodic
sync covers the preemption path, and on a graceful shutdown there is ample time for both. Also drop or shorten
the unconditional `Start-Sleep -Seconds 5`, which is pure cost on a truncated shutdown.

Once §5.1 lands and saves have their own periodic sync, this ordering matters much less — but until then it
is a live exposure, and it is cheap to fix.

**Implemented 2026-08-02** — saves now upload first, the flat `Start-Sleep -Seconds 5` is replaced with a
bounded wait on the killed processes actually exiting, and both `SunshineStateSync` and `NimbusSaveSync` are
quiesced before the authoritative upload.

⚠️ **STILL NOT VERIFIED AT RUNTIME.** Two approaches were tried and both dead-ended:

1. `./nimbus.sh stop` stops *and destroys*; the serial buffer dies with the instance.
2. Stopping *without* destroying does not help either — **GCE clears the serial console buffer when an
   instance reaches TERMINATED**, so `get-serial-port-output` returned nothing.

The remaining route is the on-disk transcript `C:\nimbus-shutdown.log`, which lives on the boot disk and
survives a stop/start. Attempting it failed on a persistent Spot stockout in `us-east4-c`, and migrating
zones would have replaced the instance and destroyed the very disk holding the log.

**To verify when capacity allows:**
```bash
gcloud compute instances stop nimbus-spot-rig --zone=<zone> --project=nimbus-rig --discard-local-ssd=true
gcloud compute instances start nimbus-spot-rig --zone=<zone> --project=nimbus-rig   # same zone: keeps the disk
./nimbus.sh debug logs shutdown --tail 120    # confirm the saves upload precedes the sunshine-config upload
```

With no games installed Ludusavi finds nothing and `saves.zip` is never written, so a meaningful test needs
at least one game with a save present. The reordering itself is a straightforward source change and has been
reviewed, but it has not been observed executing.

#### Related bug found and fixed while attempting this

The failed stop/start exposed that **guest attributes survive a stop/start**, so `nimbus/ready=1` from the
previous boot was still being served — `./nimbus.sh start` would have reported the rig ready seconds after a
restart, before the startup script had done anything. The normal destroy/recreate path is unaffected (a new
instance has no attributes), but the preemption-recovery path was. `nimbus-startup.ps1` now PUTs
`ready=0`/`library=0` as its very first action.

### 5.2 E1 — reconcile the storage story

Three sources disagree, and the code contains a branch that can never run:

- `terraform/nimbus.tf:83-85` declares **one** `scratch_disk`. `g2-standard-4` supports one local SSD.
- `nimbus-startup.ps1:73` gates RAID-0 creation on `$PhysicalDisks.Count -ge 2` — **never true**. Every boot
  silently takes the warning fallback at line 87.
- `README.md:39` and `SPEC.md:40` describe "2x 375GB striped RAID 0"; `SPEC.md`'s reference HCL has two
  `scratch_disk` blocks.
- `nimbus-startup.ps1:124` bootstraps a fresh VHDX with `maximum=700000` (700 GB) **on a 375 GB volume**.
  It works until actually filled, then fails confusingly.

**Recommended resolution** (decision **D3**): keep one local SSD, delete the dead RAID-0 branch and promote
the single-disk path to the primary path, change the VHDX maximum to ~340000 MB (375 GB local SSD, minus
filesystem overhead), and fix the docs in Phase 7.

### 5.3 E3 — `save-vhdx.ps1` targets a service that does not exist

`scripts/lifecycle/save-vhdx.ps1:33` and `:75` call `Stop-Service -Name "sunshine"` and
`Start-Service -Name "sunshine"`. But `nimbus-startup.ps1:376-377` explicitly disables `SunshineService` and
runs Sunshine as the **`SunshineInteractive` scheduled task** instead. Both calls carry
`-ErrorAction SilentlyContinue`, so they silently no-op — Sunshine is never actually stopped before the
dismount, and never restarted after.

**Fix:** use `Stop-ScheduledTask -TaskName "SunshineInteractive"` and
`Start-ScheduledTask -TaskName "SunshineInteractive"`, matching what `nimbus-shutdown.ps1:28` already does
correctly.

### 5.4 E4 — `terraform destroy` tears down more than the instance

`nimbus.sh:241` runs a bare `terraform destroy -auto-approve`, which also deletes the service account and both
firewall rules. GCP soft-deletes service accounts for 30 days; recreating the same `account_id` on the next
`start` is at best pointless churn and at worst a hard failure. Only the instance and its boot disk cost money
at rest.

```bash
(cd "${SCRIPT_DIR}/terraform" && terraform destroy -target=google_compute_instance.gaming_vm -auto-approve)
```

While here: consider whether `instance_termination_action = "STOP"` (`nimbus.tf:64`) is right. On preemption
it leaves the instance and its 50 GB `pd-balanced` boot disk billing (~$5/month) until someone notices. A
reconcile step on the next `start` would catch it.

### 5.5 E6 — `wait_for_sunshine` has a fictional timer

`nimbus.sh:63-86` increments `elapsed` by 1 per loop iteration, but each iteration takes 0.5 s (fast fail) to
1.5 s (`nc -w 1` against a filtered port, plus `read -t 0.5`). The "(${elapsed}s elapsed)" display is wrong and
`max_wait=300` is really anywhere from 2.5 to 7.5 real minutes.

**Fix:** use the shell clock.

```zsh
local start=$SECONDS
while (( SECONDS - start < max_wait )); do
    ...
    echo -ne "\r\033[K\033[1;36m[$spin_char]\033[0m Waiting... ($((SECONDS - start))s elapsed)"
done
```

---

## §6 Phase 6 — The rebake

**Goal:** move all static boot work into the golden image, pin every dependency, and close the WinRM hardening
gap — in **one** Packer build.
**Requires:** a full bake (30–60 min, needs L4 capacity). Run via `scripts/packer/run-packer-auto-zone.sh`,
which must already carry the Phase 1 cleanup fix.
**Findings addressed:** S4, S6, S7, E7, E8, X2b.

### 6.1 S6 — move static work out of the boot path

Everything below is boot-invariant and is currently re-done on every single session. Move it into the Packer
provisioners and delete it from `nimbus-startup.ps1`:

Line numbers are as of 2026-08-02 and **will drift** — grep the anchor.

| What | Line | Anchor to grep |
|---|---|---|
| `EnableLinkedConnections` registry policy | 11 | `EnableLinkedConnections` |
| `gcloud config set storage/*` (2 calls) | 49–50 | `parallel_composite_upload_compatibility_check` |
| All 12 `New-NetFirewallRule` calls (**this is S4**) | 347–362 | `$tcpPorts = @(` |
| Audio service startup types | 367–369 | `Set-Service -Name AudioEndpointBuilder` |
| Steam Streaming speaker/mic driver staging | 374–396 | `$speakersInf = ` |
| `libraryfolders.vdf` (static content, hardcoded `contentid`/`totalsize`) | 226–283 | `"libraryfolders"` |
| Scheduled task *definitions* (register at bake; only `Start-ScheduledTask` at boot) | 211, 439, 464, 512 | `Register-ScheduledTask -TaskName` |

**Note:** the `SunshineService` disable is no longer in this list — the pairing work moved it to §2.1
(lines 75–76), where it is now load-bearing: Sunshine must be quiesced *before* the pairing state is restored.
Bake the `StartupType Disabled` into the image, but **leave the runtime `Stop-Service`/`Stop-Process` quiesce
in §2.1 alone.**

The 12 sequential `New-NetFirewallRule` calls alone cost ~15–25 s per boot. Baking them removes that
entirely — which is why S4 was deferred here rather than "optimised" into two calls in Phase 3.

What must remain in the boot script: bucket-name lookup, disk init, VHDX hydrate/mount, saves restore,
Sunshine config restore, and the `Start-ScheduledTask` calls.

### 6.2 S7 — pre-warm Steam

`install-choco-packages.ps1` installs Steam but never runs it, so Steam self-updates on first launch **every
session** (30–60 s). Launch Steam once during the bake, let it update, and shut it down cleanly before
sysprep so the image ships current.

### 6.3 E8 — pin every dependency

The bake is not reproducible today; two builds a week apart produce different images.

| Component | Current | Action |
|---|---|---|
| NVIDIA GRID installer | `install-nvidia-grid.ps1:7` pulls from the `main` branch | Pin to a commit SHA or a released tag |
| Sunshine | `install-sunshine.ps1` resolves "latest stable" at bake time | Pin to an explicit release tag |
| Steam, Ludusavi | `choco install steam ludusavi` unversioned | Pin with `--version` |
| Virtual Display Driver | `25.5.2` — **already pinned** | Leave |
| nefcon | `v1.17.40` — **already pinned** | Leave |

Record the chosen versions in this plan file when the bake is run, so the image is reproducible later.

### 6.3b ⚠️ `use_iap = true` makes the bake flaky — budget for retries

The IAP tunnel Packer opens (`https://localhost:8880/wsman`) does not reliably survive a 20+ minute
build. Observed across attempts:

| Attempt | Outcome |
|---|---|
| 1 | reached WinRM hardening, died there (see §6.3a) |
| 2 | reached WinRM hardening, died there again |
| 3 | died uploading `install-nimbus-base-config.ps1` — `connection reset by peer` on localhost:8880 |

Attempt 3 failed at a script that had executed successfully in attempt 2, and every provisioner
boundary is a fresh upload, i.e. another chance to hit a dropped tunnel. Treat bake failures with
`connection reset by peer` or `Couldn't create shell: unknown error` as **transient and retryable**;
they are not code defects.

`use_iap` is still the right call — it is what allowed the `0.0.0.0/0` WinRM rule to be deleted (§2.1a).
If retries become intolerable, the alternative is a **temporary firewall rule scoped to the operator's
current public IP**, created before the bake and deleted after — never an untagged `0.0.0.0/0` rule.

### 6.3a ⚠️ Hardening and sysprep MUST be a single provisioner

**Learned the hard way, 2026-08-02.** The first attempt ran `harden-winrm.ps1` as its own provisioner with
`GCESysprep` following in a second one. The build died at the last step:

```
Error uploading script: Error uploading file to $env:TEMP\winrmcp-....tmp:
Couldn't create shell: http response error: 401 - invalid content type
```

**Packer uploads a temp script file over WinRM for every provisioner.** Disabling Basic auth severs the
connection Packer needs for the *next* upload — so hardening can never be followed by another provisioner.
The fix is to have `harden-winrm.ps1` run `GCESysprep` itself, so the single upload happens while WinRM
still accepts it and nothing needs uploading afterwards.

The comment in the original script asserted "Packer's communicator is finished with the box by now". It was
not. Do not re-split these.

**Silver lining:** the failure exercised the Phase 1 `cleanup_zone` sweep on a genuine non-stockout error,
and it correctly removed the temporary instance and disk — verified with `gcloud compute disks list`
returning nothing.

### 6.4 X2b — revert the WinRM hardening hole before sysprep

`nimbus.pkr.hcl:34` sets `AllowUnencrypted="true"` and Basic auth to let Packer bootstrap. Those settings are
**baked into the image** and inherited by every gaming VM. Add a final provisioner, immediately before
`GCESysprep`, that re-disables unencrypted WinRM and Basic auth. The Packer communicator has finished with the
box by then, so this is safe.

### 6.5 E7 — deduplicate the PowerShell preamble

The PATH-append + `gcloud config set` + metadata-fetch preamble is copy-pasted verbatim across
`nimbus-startup.ps1`, `nimbus-shutdown.ps1`, and `save-vhdx.ps1`. Extract `nimbus-common.ps1`, bake it into
the image, and dot-source it from all three.

### 6.5a Image size — measured, and mostly not worth chasing

**Measured 2026-08-02:** `nimbus-base-v1-1785704918` has `archiveSizeBytes` = 15,681,021,376 → **14.6 GiB**,
billed at ~$0.05/GB-month → **~$0.75/month**. That is ~15% of a $5/month target, which sounds significant
until compared against the alternatives.

**Correction to an earlier suggestion:** shrinking `disk_size` from 50 GB would achieve *nothing*. The
archive is 14.6 GiB against a 50 GB disk, i.e. empty space already compresses away. The levers are content
and zeroing, not capacity.

**Do not use Google's public images as a size floor.** `windows-server-2022-dc-v20260717` reports
`archiveSizeBytes` of 548 GB against a 50 GB disk — that number clearly includes multi-region replication
and is not comparable to a single-location custom image.

What the bake actually leaves behind (audited from the provisioner scripts, not from a booted VM):

| Leftover | Source | Rough size |
|---|---|---|
| NVIDIA GRID driver payload | `install-nvidia-grid.ps1` — Google's installer downloads it and never cleans up | ~0.6–1 GB |
| Chocolatey package cache | `install-choco-packages.ps1` | ~100–200 MB |
| Steam self-update payload | the S7 pre-warm | ~100–300 MB |
| `C:\temp\driver.zip`, `nefcon.zip`, `nefcon_ext` | `install-virtual-display.ps1` | ~15 MB |

Realistic recovery: **~$0.10–0.25/month.**

**Ranked against the alternatives, this is the weakest lever available:**

| Action | Saving |
|---|---|
| Moonlight 30 → 20 Mbps | $0.54/hour → **~$1.62/mo at 3 hrs** |
| Standard network tier (D2) | ~$0.31/hour → **~$0.93/mo at 3 hrs** |
| Perfect image optimisation | **~$0.20/mo** |

**Recommendation: never trigger a rebake for this.** `scripts/packer/shrink-image.ps1` is wired into the
Packer build so it rides along with the next bake that happens for a real reason. It deletes the leftovers
above, runs a DISM component cleanup, and — the step that actually matters — zero-fills free space so
deleted blocks compress out of the archive.

Re-measure after the next bake with:
```bash
gcloud compute images describe <image> --project=nimbus-rig --format="value(archiveSizeBytes)"
```

### 6.6 Also worth doing in this bake

- Set `preemptible = true` on the `googlecompute` source in `nimbus.pkr.hcl` — bakes currently run on an
  **on-demand** GPU VM. Cuts bake cost ~60–70%, and `run-packer-auto-zone.sh` already handles capacity failures.
- After a successful bake, **delete the superseded image** (`nimbus-base-v1-1779631048`) or keep exactly one
  previous. Image storage bills on compressed size (currently well under $1/month), but it accumulates
  silently — the project is clean today and should stay that way.

### 6.7 Verification

After baking: run a full `./nimbus.sh start` cycle and confirm the shortened startup script still produces a
working rig — Sunshine binds, Moonlight connects without re-pairing, Steam sees `E:\SteamLibrary`, audio works,
and the virtual display is primary at 120 Hz. Re-run the §3.6 timing table; this phase should show the second
large drop.

---

## §7 Phase 7 — Docs and tidy

**Goal:** make the repository describe the system that actually exists.
**Requires:** nothing. Can be done at any time, but is most accurate *after* Phases 3–6 land.
**Findings addressed:** E7, E8, E9.

1. **`README.md`** — the directory tree at lines 11–27 is stale: `.tf` files are in `terraform/`, lifecycle
   scripts in `scripts/lifecycle/`, and it omits `install-sunshine.ps1` and `install-tools-audio.ps1`. The
   "~$5/month" claim (line 3) and the RAID-0 description (line 39) are both wrong — see §0.4. Add the
   Moonlight bitrate recommendation from §4.3.
2. **`SPEC.md`** — §7 "Cost Profile" omits streaming egress, the dominant running cost; §3 describes 2 local
   SSDs. Correct both.
3. **Delete `TODO.md`** — 0 bytes.
4. **Delete `FUTURE_IMPROVEMENTS.md`** — describes already-implemented Autologon and leaks a password
   (should already be gone via Phase 2).
5. **`terraform/outputs.tf:11`** — emits a `gcloud compute ssh` command for a Windows box with no SSH server.
   Replace with the IAP tunnel command that actually works.
6. **`.gitignore`** — remove `.terraform.lock.hcl`. Lock files exist to be committed; ignoring one defeats
   its purpose. (`terraform/.terraform.lock.hcl` exists on disk and should be added.)
7. **`nimbus.sh`** — the zone-hunt loop appears **three times**: twice in `nimbus.sh` (create path
   ~lines 111–136 and migrate path ~lines 158–190, nearly identical) and once in `run-packer-auto-zone.sh`.
   Extract a `hunt_zones()` function.
8. **`scripts/nimbus-debug.py`** — `diag_status(session, host)` never uses `host`; `import os` is buried inside
   `main()` (line 476); `write_remote_file` performs one WinRM round-trip per 1000 characters, which is very
   slow for anything non-trivial (send one base64 blob instead).

---

## §8 Appendix: finding-ID cross-reference

IDs match the original audit, for traceability.

| ID | Finding | Phase |
|---|---|---|
| C1 | 8 orphaned Packer disks, ~$16/mo | 1 |
| C2 | Streaming egress unaccounted; dominant running cost | 4 |
| C3 | Zone hunter can silently incur cross-region egress | 4 |
| C4 | No idle guard; no billing budget | 4 |
| C5 | Windows license per-vCPU; on-demand Packer bakes | 0.3 (done), 6 |
| S1 | Mandatory reboot every session for Autologon | 3 |
| S2 | Sunshine starts last, behind hydration | 3 |
| S3 | `icacls /T` walks the library every boot | 3 |
| S4 | 12 sequential firewall rule creations | 6 |
| S5 | ~35 s of fixed sleep/poll latency | 3 |
| S6 | Static work in the boot path belongs in the image | 6 |
| S7 | Steam self-updates on first launch each session | 6 |
| S8 | Snapshot-backed PD as a future hydration strategy | deferred — not needed at 18 GiB |
| E1 | scratch_disk / RAID-0 / 700 GB VHDX all inconsistent | 5 |
| E2 | Preemption will not complete the save backup in 30 s | 5 |
| E3 | `save-vhdx.ps1` targets a nonexistent service | 5 |
| E4 | `terraform destroy` removes the SA and firewall rules | 5 |
| E5 | Global `ErrorActionPreference='Stop'` can skip the Sunshine launch | 3 |
| E6 | `wait_for_sunshine` timer is not wall-clock | 5 |
| E7 | Triplicated zone-hunt logic; duplicated PS preamble | 6, 7 |
| E8 | Unpinned deps; `.terraform.lock.hcl` gitignored | 6, 7 |
| E9 | Stale README/SPEC, dead files, bad output, debug.py nits | 7 |
| X1 | Plaintext credentials committed (two distinct passwords) | 2 |
| X2 | RDP + WinRM open to `0.0.0.0/0` | 2 |
| X2b | `AllowUnencrypted`/Basic auth baked into the image | 6 |
