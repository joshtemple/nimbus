# Project Nimbus

A cloud gaming rig that only exists while you're playing it. A Windows VM with an NVIDIA L4 boots on
demand in Google Cloud, streams 120Hz AV1 to your Mac over Moonlight, and is destroyed when you stop.
Between sessions you pay for storage only — under $1.50/month.

This page is a tutorial: follow it top to bottom and you'll be streaming. It does not explain how any
of it works; see [Where to go next](#where-to-go-next).

---

## First-time setup

You need these installed locally: `gcloud`, `terraform`, `packer`, `uv`, and
[Moonlight](https://moonlight-stream.org/).

**1. Create the two GCS buckets.** Terraform does not manage these.

```bash
gcloud storage buckets create gs://nimbus-rig-tfstate --project=nimbus-rig --location=us-east4
gcloud storage buckets update  gs://nimbus-rig-tfstate --versioning
gcloud storage buckets create gs://nimbus-rig-data    --project=nimbus-rig --location=us-east4
```

You also need billing enabled and an L4 GPU quota of at least 1 in `us-east4`.

**2. Store the VM password in your keychain.** Everything reads it from here.

```bash
security add-generic-password -U -s nimbus-vm -a josh_temple032 -w 'your-password-here'
```

**3. Bake the golden image.** Takes ~20 minutes. Bakes fail on transient tunnel errors roughly half
the time — just run it again.

```bash
export PKR_VAR_winrm_password=$(security find-generic-password -s nimbus-vm -a josh_temple032 -w)
packer init nimbus.pkr.hcl
./scripts/packer/run-packer-auto-zone.sh
```

---

## Your first stream

### Step 1 — Start the rig

```bash
./nimbus.sh start
```

It hunts for Spot capacity, boots the VM, downloads your game library, and waits until the rig is
actually playable. **This takes about 5 minutes** — you'll see live progress:

```
[⠹] Booting Windows and configuring the session... (95s)
[⠼] Streaming ready, downloading your game library... (188s)
[Nimbus] Rig is ready to play. (5m 1s)
```

Then it prints the host IP. **Write it down** — it's different every session.

Say **no** to the "Launch Moonlight now?" prompt this first time. You haven't paired yet.

### Step 2 — Open the Sunshine console

In a second terminal:

```bash
./nimbus.sh tunnel
```

Open **https://127.0.0.1:47990** and accept the certificate warning. Sunshine will ask you to create
a username and password for its web console — do that now.

### Step 3 — Pair Moonlight

1. In Moonlight, click **Add Host** and enter the IP from Step 1.
2. Moonlight shows a **four-digit PIN**.
3. Back in the Sunshine console, go to **PIN**, type the PIN, and click Send.

Moonlight's tile for the host stops showing a padlock.

### Step 4 — Play

Click the host, then **Desktop**. You're streaming.

Steam needs a login the first time. Your games are already mounted on `E:\` — `start` doesn't return
until they are.

### Step 5 — Stop the rig

**Do this every time.** A session costs about **$1.53/hour**, which is most of a month's budget in a
single forgotten evening.

```bash
./nimbus.sh stop
```

This backs up your saves to GCS and destroys the VM.

> There's a safety net — the rig shuts itself down after ~20 minutes with no Moonlight client
> connected — but don't rely on it.

### Step 6 — Confirm your pairing was saved

Only needed after your first pairing. Wait a minute after pairing before you stop, then:

```bash
gcloud storage cp gs://nimbus-rig-data/sunshine-config.zip /tmp/sc.zip && unzip -l /tmp/sc.zip
```

If `sunshine_state.json` is listed, the rig remembered you and your next session won't ask for a PIN.
If it isn't, pairing didn't persist and you'll pair again next time.

---

## Every session after this

```bash
./nimbus.sh start     # ~5 min, then answer 'y' to launch Moonlight
./nimbus.sh stop      # when you're done
```

The IP changes each session, so add a new host in Moonlight each time and delete the stale one.

If you ever want to get in before the library finishes, press **Space** during the wait — but Steam
won't see your games until hydration completes.

---

## When something breaks

```bash
./nimbus.sh status                        # OFFLINE / PREPARING / READY TO PLAY
./nimbus.sh debug all                     # connectivity, library, audio, display, Sunshine
./nimbus.sh debug check-library            # games missing from Steam?
./nimbus.sh debug logs startup --tail 100 # what happened during boot
./nimbus.sh debug logs serial             # works even when the VM is unreachable
```

Start with `logs serial` if the rig never becomes reachable — every other log needs WinRM, and WinRM
needs an account the boot script creates.

---

## Where to go next

| | |
|---|---|
| [AGENTS.md](AGENTS.md) | How it works, the rules that cost money to rediscover, the cost model, and what's still unverified |
| [SPEC.md](SPEC.md) | Original architecture specification |
| [plans/](plans/) | Measured results, failures, and open items |
