#!/bin/zsh

# Project Nimbus Local VM Control Shell Utility
# Facilitates starting, stopping, and tunneling to your stateless gaming workstation.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_NAME="$(basename "$0")"
VM_NAME="nimbus-spot-rig"
PROJECT="nimbus-rig"
DEFAULT_ZONE="us-east4-a"

# Zones in the same region as the GCS bucket. Reads from gs://nimbus-rig-data are free from here.
# us-east4-b is deliberately absent: it does not offer the g2 machine family at all, so including it
# only burns a provisioning round-trip on a guaranteed 400.
IN_REGION_ZONES=(
    "us-east4-a"
    "us-east4-c"
)

# Zones outside us-east4. Hydration from these crosses regions and bills ~$0.02/GB: roughly $0.37
# per boot at today's 18GB library, but ~$5 per boot at 250GB. Opt in with --any-region.
CROSS_REGION_ZONES=(
    "us-east1-c"
    "us-east1-b"
    "us-central1-f"
    "us-central1-a"
    "us-west1-a"
    "us-west1-b"
)

CANDIDATE_ZONES=("${IN_REGION_ZONES[@]}")

# Print colored messages
print_status() {
    echo -e "\033[1;34m[Nimbus]\033[0m $1"
}

print_success() {
    echo -e "\033[1;32m[Nimbus]\033[0m $1"
}

# Warnings and errors go to stderr so they never corrupt stdout for callers that
# parse it (notably `./nimbus.sh debug --json`).
print_warning() {
    echo -e "\033[1;33m[Nimbus]\033[0m $1" >&2
}

print_error() {
    echo -e "\033[1;31m[Nimbus]\033[0m $1" >&2
}

# Resolve the interactive gaming account password. The macOS keychain is the source of truth;
# the gitignored .password file remains as a fallback so the diagnostic tooling keeps working.
get_nimbus_password() {
    security find-generic-password -s "nimbus-vm" -a "josh_temple032" -w 2>/dev/null \
        || cat "${SCRIPT_DIR}/.password" 2>/dev/null
}

# Terraform requires this variable for destroy as well as apply, so export it unconditionally.
TF_VAR_admin_password="$(get_nimbus_password)"
export TF_VAR_admin_password
if [[ -z "$TF_VAR_admin_password" ]]; then
    print_warning "No password in keychain (nimbus-vm/josh_temple032) or ${SCRIPT_DIR}/.password."
    print_warning "Store one with: security add-generic-password -U -s nimbus-vm -a josh_temple032 -w '<password>'"
fi

# Dynamic zone detection: query GCP for the instance zone if it exists, fallback to DEFAULT_ZONE
DETECTED_ZONE=$(gcloud compute instances list --filter="name=$VM_NAME" --format="value(zone)" --project="$PROJECT" 2>/dev/null | head -n 1)

if [[ -n "$DETECTED_ZONE" ]]; then
    ZONE="${DETECTED_ZONE##*/}"
else
    ZONE="$DEFAULT_ZONE"
fi

# Reads the readiness marker the startup script publishes once Sunshine is confirmed running in an
# interactive session. Deliberately NOT a port check: the SunshineService baked into the image answers
# on 47989 within ~25s of instance start, ~3 minutes before the rig is usable, and that instance runs
# in Session 0 where it cannot capture the desktop.
nimbus_ready_state() {
    gcloud compute instances get-guest-attributes "$VM_NAME" \
        --zone="$ZONE" --project="$PROJECT" \
        --query-path=nimbus/ready --format="value(value)" 2>/dev/null
}

# Set once the game library is mounted at E:\ and saves are restored.
# Sunshine comes up earlier than this, but a rig you cannot launch a game on is not ready, so
# nothing user-facing treats nimbus/ready alone as done. The early Sunshine launch is kept because
# it means a hydration failure still leaves a reachable desktop to debug from.
nimbus_library_state() {
    gcloud compute instances get-guest-attributes "$VM_NAME" \
        --zone="$ZONE" --project="$PROJECT" \
        --query-path=nimbus/library --format="value(value)" 2>/dev/null
}

# The startup script sets nimbus/ready=0 as its FIRST action, to invalidate a previous run's markers
# (they survive a stop/start). It writes the real verdict ~40s later, immediately followed by
# nimbus/boot-seconds. So ready=0 on its own means "still booting", and only ready=0 WITH
# boot-seconds set means Sunshine genuinely failed to reach an interactive session. Treating the
# invalidation write as a verdict aborted every single boot.
nimbus_boot_seconds() {
    gcloud compute instances get-guest-attributes "$VM_NAME" \
        --zone="$ZONE" --project="$PROJECT" \
        --query-path=nimbus/boot-seconds --format="value(value)" 2>/dev/null
}

# Blocks until the rig is actually playable: streaming up AND the game library mounted.
wait_for_rig() {
    local max_wait=900
    local start=$SECONDS
    local spinner=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
    local spin_idx=1
    local last_poll=-10
    local ready="" library="" boot_seconds="" phase="Booting Windows and configuring the session"

    print_status "Preparing your rig. This takes about 5 minutes."
    print_status "Press [Space] to stop waiting and connect early (games may not be mounted yet)."
    echo ""

    while (( SECONDS - start < max_wait )); do
        local elapsed=$(( SECONDS - start ))

        # Each lookup is a real API call, so poll every 5s rather than every animation frame.
        if (( elapsed - last_poll >= 5 )); then
            last_poll=$elapsed
            # Read boot-seconds BEFORE ready, because the guest publishes them in the opposite order
            # (ready first, then boot-seconds) and each lookup is a separate API call a second or two
            # apart. Reading ready first meant catching it at 0 mid-boot, then seeing boot-seconds
            # appear moments later, and declaring a healthy rig failed -- observed on a boot that
            # went on to publish ready=1 at 62s.
            #
            # In this order the pairing is sound: if boot-seconds is already set, the verdict was
            # written before it, so the ready read that follows is the final value.
            boot_seconds="$(nimbus_boot_seconds)"
            ready="$(nimbus_ready_state)"

            if [[ "$ready" == "0" && -n "$boot_seconds" ]]; then
                echo -ne "\r\033[K"
                print_error "Sunshine is not running in an interactive session -- streaming would show"
                print_error "a black screen. Inspect with: ${SCRIPT_NAME} debug logs startup"
                return 1
            fi

            if [[ "$ready" == "1" ]]; then
                phase="Streaming ready, downloading your game library"
                library="$(nimbus_library_state)"
                if [[ "$library" == "1" ]]; then
                    echo -ne "\r\033[K"
                    print_success "Rig is ready to play. ($(( elapsed / 60 ))m $(( elapsed % 60 ))s)"
                    return 0
                fi
            fi
        fi

        local spin_char="${spinner[spin_idx]}"
        echo -ne "\r\033[K\033[1;36m[$spin_char]\033[0m ${phase}... (${elapsed}s)"

        # `read -k` needs a terminal; without one it fails instantly instead of waiting 0.5s, which
        # turns this into a busy loop that pegs a core and floods the log. Only offer the
        # skip-the-wait key when there is a tty to read it from.
        if [[ -t 0 ]]; then
            if read -t 0.5 -k 1 key; then
                if [[ "$key" == " " || "$key" == "s" || "$key" == "S" || "$key" == $'\n' ]]; then
                    echo -ne "\r\033[K"
                    print_warning "Connecting early. Steam may not see E:\\SteamLibrary yet."
                    return 0
                fi
            fi
        else
            sleep 0.5
        fi

        spin_idx=$(( (spin_idx % 10) + 1 ))
    done

    echo -ne "\r\033[K"
    print_warning "Rig did not become playable within $(( max_wait / 60 )) minutes."
    if [[ "$ready" == "1" ]]; then
        print_warning "Streaming is up but the game library never mounted."
        print_warning "Inspect with: ${SCRIPT_NAME} debug logs startup --tail 100"
    fi
    return 1
}

# Provision the VM in the first zone with Spot capacity. Terraform is the only path that creates the
# instance, so both the cold-start and the stockout-migration cases reduce to the same loop.
# Sets ZONE on success. Returns 1 if every candidate is exhausted.
provision_in_first_available_zone() {
    local zones=("$@")
    local candidate_zone cand_region

    for candidate_zone in "${zones[@]}"; do
        cand_region="${candidate_zone%-*}"
        if [[ "$cand_region" != "us-east4" ]]; then
            print_warning "Zone $candidate_zone is in $cand_region; hydration will bill cross-region GCS egress."
        fi

        print_status "Attempting to provision VM in zone $candidate_zone..."
        if (cd "${SCRIPT_DIR}/terraform" && terraform apply -var="zone=$candidate_zone" -var="region=$cand_region" -auto-approve); then
            print_success "VM provisioned and started in zone $candidate_zone."
            ZONE="$candidate_zone"
            return 0
        fi
        print_warning "No capacity in $candidate_zone. Trying the next zone..."
    done

    return 1
}

# Moonlight's client settings are the single biggest quality-per-dollar lever, and they live on the
# Mac rather than in this repo. Bitrate is fixed, so every extra pixel and every extra frame divides
# the same budget:
#   * 2560x1600 rather than the panel's native 3456x2234 -- 3.7x the pixels of 1080p sharing 20 Mbps
#     is what made the stream look soft, and egress is billed on bitrate so this costs nothing.
#   * 60 fps rather than 120 -- at a fixed bitrate, halving the frame rate doubles the bits per
#     frame. Also free.
# Moonlight rewrites its plist when it quits, so writing these under a running Moonlight would be
# silently discarded. Skip and tell the user instead of lying about having applied them.
MOONLIGHT_DOMAIN="com.moonlight-stream.Moonlight"
MOONLIGHT_WIDTH=2560
MOONLIGHT_HEIGHT=1600
MOONLIGHT_FPS=60
MOONLIGHT_BITRATE=20000

configure_moonlight() {
    if ! defaults read "$MOONLIGHT_DOMAIN" >/dev/null 2>&1; then
        return 0
    fi

    if pgrep -x Moonlight >/dev/null 2>&1; then
        print_warning "Moonlight is running, so its stream settings were left alone (it overwrites"
        print_warning "them on quit). Quit Moonlight and rerun to apply ${MOONLIGHT_WIDTH}x${MOONLIGHT_HEIGHT} @ ${MOONLIGHT_FPS}fps."
        return 0
    fi

    local current_w current_h current_fps
    current_w="$(defaults read "$MOONLIGHT_DOMAIN" width 2>/dev/null)"
    current_h="$(defaults read "$MOONLIGHT_DOMAIN" height 2>/dev/null)"
    current_fps="$(defaults read "$MOONLIGHT_DOMAIN" fps 2>/dev/null)"

    if [[ "$current_w" == "$MOONLIGHT_WIDTH" && "$current_h" == "$MOONLIGHT_HEIGHT" && "$current_fps" == "$MOONLIGHT_FPS" ]]; then
        return 0
    fi

    defaults write "$MOONLIGHT_DOMAIN" width -int "$MOONLIGHT_WIDTH"
    defaults write "$MOONLIGHT_DOMAIN" height -int "$MOONLIGHT_HEIGHT"
    defaults write "$MOONLIGHT_DOMAIN" fps -int "$MOONLIGHT_FPS"
    defaults write "$MOONLIGHT_DOMAIN" bitrate -int "$MOONLIGHT_BITRATE"
    print_status "Moonlight set to ${MOONLIGHT_WIDTH}x${MOONLIGHT_HEIGHT} @ ${MOONLIGHT_FPS}fps, ${MOONLIGHT_BITRATE} kbps (was ${current_w:-?}x${current_h:-?} @ ${current_fps:-?}fps)."
}

usage() {
    echo "Usage: ${SCRIPT_NAME} {start|stop|status|tunnel|debug}"
    echo "  start [--any-region]"
    echo "          - Brings the rig up and waits until it is ready to play (~5 min),"
    echo "            then prints the Moonlight host IP. Hunts us-east4 only by default;"
    echo "            --any-region widens the search but bills cross-region egress."
    echo "  stop    - Backs up saves to GCS and destroys the rig. Run this when you finish."
    echo "  status  - Shows whether the rig is OFFLINE, PREPARING, or READY TO PLAY."
    echo "  tunnel  - Opens an IAP tunnel to the Sunshine console (https://127.0.0.1:47990)."
    echo "  debug   - Launches the diagnostic suite (run with --help for options)."
    exit 1
}

if [[ $# -lt 1 ]]; then
    usage
fi

case "$1" in
    start)
        # Cross-region zones are opt-in: hydrating the library from another region bills egress on
        # every boot, and the old behaviour was to warn and then do it anyway.
        if [[ "$2" == "--any-region" ]]; then
            CANDIDATE_ZONES=("${IN_REGION_ZONES[@]}" "${CROSS_REGION_ZONES[@]}")
            print_warning "Cross-region zones enabled. Hydration from outside us-east4 bills GCS egress."
        fi

        # Prioritize primary zone or candidate zones
        # If the VM does not exist, run the hunter-provisioner to find capacity and create it
        if [[ -z "$DETECTED_ZONE" ]]; then
            print_status "VM '$VM_NAME' does not exist in any zone. Initiating Hunter-Provisioner..."
            if ! provision_in_first_available_zone "${CANDIDATE_ZONES[@]}"; then
                print_error "Failed to provision VM in any candidate zone."
                print_error "Check GPU quota and Spot capacity, or widen the search with --any-region."
                exit 1
            fi
        else
            # A pre-existing instance means a previous stop did not destroy it (e.g. preemption with
            # instance_termination_action = STOP). Try to resume it in place before re-provisioning.
            print_status "Starting existing Spot VM: $VM_NAME in zone $ZONE..."
            temp_err=$(mktemp)
            gcloud compute instances start "$VM_NAME" --zone="$ZONE" --project="$PROJECT" 2>"$temp_err"
            start_status=$?
            cat "$temp_err" >&2
            err_msg=$(cat "$temp_err")
            rm -f "$temp_err"

            if [[ $start_status -eq 0 ]]; then
                print_success "VM started successfully."
            elif echo "$err_msg" | grep -qE "does not have enough resources|STOCKOUT|ZONE_RESOURCE_POOL_EXHAUSTED|Quota"; then
                print_warning "Zone $ZONE is experiencing a Spot stockout. Migrating..."
                hunt_zones=()
                for z in "${CANDIDATE_ZONES[@]}"; do
                    [[ "$z" != "$ZONE" ]] && hunt_zones+=("$z")
                done
                if ! provision_in_first_available_zone "${hunt_zones[@]}"; then
                    print_error "Failed to start or migrate VM in any candidate zone."
                    exit 1
                fi
            else
                print_error "Failed to start VM due to an unexpected (non-stockout) error."
                exit 1
            fi
        fi

        print_status "Retrieving ephemeral public IP address..."
        
        # Retrieve NAT IP
        PUBLIC_IP=$(gcloud compute instances describe "$VM_NAME" \
            --zone="$ZONE" \
            --project="$PROJECT" \
            --format="get(networkInterfaces[0].accessConfigs[0].natIP)")
        
        print_success "Public IP: $PUBLIC_IP"
        echo ""

        # Blocks until the rig is genuinely playable, not merely streamable.
        if wait_for_rig; then
            echo "--------------------------------------------------------"
            echo "  Moonlight host IP:  $PUBLIC_IP"
            echo "  (the IP is new every session -- add it as a fresh host)"
            echo "  Pairing needed?     ${SCRIPT_NAME} tunnel  ->  https://127.0.0.1:47990"
            echo "--------------------------------------------------------"

            echo -n "Launch Moonlight now? [y/n] "
            read -k 1 choice
            echo ""
            if [[ "$choice" =~ ^[Yy]$ ]]; then
                configure_moonlight
                print_status "Launching Moonlight and connecting to '$PUBLIC_IP'..."
                open -a Moonlight --args stream "$PUBLIC_IP" "Desktop"
            fi
        else
            print_error "The rig is not ready to play. It is still running and still billing --"
            print_error "run '${SCRIPT_NAME} stop' if you are not going to use it."
            exit 1
        fi
        ;;

    stop)
        if [[ -z "$DETECTED_ZONE" ]]; then
            print_warning "VM '$VM_NAME' does not exist in any zone (it may have already been destroyed). Nothing to stop."
            exit 0
        fi

        print_status "Gracefully stopping VM: $VM_NAME..."
        print_warning "This automatically triggers the Windows shutdown sequence, backing up saves to GCS..."
        gcloud compute instances stop "$VM_NAME" --zone="$ZONE" --project="$PROJECT" --discard-local-ssd=true
        
        if [[ $? -eq 0 ]]; then
            print_success "VM stopped. Your stateless workspace has been fully persisted to GCS."
            print_status "Tearing down the VM to eliminate resting boot disk storage costs..."
            # Target the instance only. The service account and firewall rules cost nothing at rest, and
            # GCP soft-deletes service accounts for 30 days, so cycling them every session is needless churn.
            (cd "${SCRIPT_DIR}/terraform" && terraform destroy -target=google_compute_instance.gaming_vm -auto-approve)
            if [[ $? -eq 0 ]]; then
                print_success "VM and boot disk successfully destroyed. Resting storage costs reduced to GCS bucket + Golden Image."
            else
                print_error "Failed to destroy VM infrastructure."
            fi
        else
            print_error "Failed to stop VM."
        fi
        ;;

    status)
        print_status "Retrieving instance details..."
        
        # Retrieve VM state
        read -r VM_STATUS PUBLIC_IP <<< $(gcloud compute instances describe "$VM_NAME" \
            --zone="$ZONE" \
            --project="$PROJECT" \
            --format="value(status, networkInterfaces[0].accessConfigs[0].natIP)" 2>/dev/null)

        if [[ -z "$VM_STATUS" ]]; then
            print_error "VM '$VM_NAME' not found or could not be described."
            exit 1
        fi

        # Format power state with color
        case "$VM_STATUS" in
            RUNNING)
                POWER_STATE_FORMATTED="\033[1;32mRUNNING\033[0m"
                ;;
            TERMINATED)
                POWER_STATE_FORMATTED="\033[1;33mTERMINATED\033[0m"
                ;;
            *)
                POWER_STATE_FORMATTED="\033[1;30m$VM_STATUS\033[0m"
                ;;
        esac

        # READY means playable. Streaming coming up before the library is an implementation detail,
        # not a state worth reporting as ready -- a rig you cannot launch a game on is still PREPARING.
        if [[ "$VM_STATUS" = "RUNNING" ]]; then
            if [[ -n "$PUBLIC_IP" ]]; then
                case "$(nimbus_ready_state)" in
                    1)
                        if [[ "$(nimbus_library_state)" == "1" ]]; then
                            STREAM_STATUS_FORMATTED="\033[1;32mREADY TO PLAY\033[0m"
                        else
                            STREAM_STATUS_FORMATTED="\033[1;36mPREPARING (downloading game library)\033[0m"
                        fi
                        ;;
                    0)
                        if [[ -n "$(nimbus_boot_seconds)" ]]; then
                            STREAM_STATUS_FORMATTED="\033[1;31mFAILED (Sunshine not interactive)\033[0m"
                        else
                            STREAM_STATUS_FORMATTED="\033[1;36mPREPARING (booting)\033[0m"
                        fi
                        ;;
                    *) STREAM_STATUS_FORMATTED="\033[1;36mPREPARING (booting)\033[0m" ;;
                esac
            else
                STREAM_STATUS_FORMATTED="\033[1;36mPREPARING (no public IP yet)\033[0m"
            fi
        else
            STREAM_STATUS_FORMATTED="\033[1;30mOFFLINE\033[0m"
        fi

        echo -e "\033[1;34m[Nimbus]\033[0m VM Status Details:"
        echo "--------------------------------------------------------"
        echo -e "  VM Name:        $VM_NAME"
        echo -e "  Zone:           $ZONE"
        echo -e "  Power State:    $POWER_STATE_FORMATTED"
        echo -e "  Public IP:      ${PUBLIC_IP:-N/A}"
        echo -e "  Stream Status:  $STREAM_STATUS_FORMATTED"
        echo "--------------------------------------------------------"
        ;;

    tunnel)
        print_status "Establishing secure IAP tunnel to Sunshine configuration interface..."
        print_status "Once running, open your browser to: https://127.0.0.1:47990"
        print_status "Press Ctrl+C to terminate the tunnel when finished."
        gcloud compute start-iap-tunnel "$VM_NAME" 47990 \
            --local-host-port=localhost:47990 \
            --zone="$ZONE" \
            --project="$PROJECT"
        ;;

    debug)
        shift

        # WinRM 5986 is restricted to GCP's IAP range, so there is no route to the VM's public IP.
        # Tunnel through IAP and point the diagnostic tool at the local end. 'debug logs serial'
        # goes through gcloud instead, and is the only diagnostic that works when the VM never came
        # up far enough to answer WinRM at all -- so a failed tunnel must not be fatal.
        WANTS_SERIAL=false
        if [[ "$1" == "logs" && "$2" == "serial" ]]; then
            WANTS_SERIAL=true
        fi

        TUNNEL_PID=""
        LOCAL_WINRM_PORT=15986

        cleanup_tunnel() {
            if [[ -n "$TUNNEL_PID" ]]; then
                kill "$TUNNEL_PID" 2>/dev/null
                wait "$TUNNEL_PID" 2>/dev/null
            fi
        }
        trap cleanup_tunnel EXIT INT TERM

        if [[ "$WANTS_SERIAL" == "false" ]]; then
            print_status "Opening IAP tunnel to WinRM (localhost:${LOCAL_WINRM_PORT} -> ${VM_NAME}:5986)..."
            gcloud compute start-iap-tunnel "$VM_NAME" 5986 \
                --local-host-port="localhost:${LOCAL_WINRM_PORT}" \
                --zone="$ZONE" --project="$PROJECT" >/dev/null 2>&1 &
            TUNNEL_PID=$!

            tunnel_ready=false
            for _ in {1..30}; do
                if nc -z -w 1 127.0.0.1 "$LOCAL_WINRM_PORT" >/dev/null 2>&1; then
                    tunnel_ready=true
                    break
                fi
                # Bail out early if gcloud died rather than waiting out the full timeout.
                if ! kill -0 "$TUNNEL_PID" 2>/dev/null; then
                    break
                fi
                sleep 1
            done

            if [[ "$tunnel_ready" == "true" ]]; then
                print_success "IAP tunnel established."
            else
                print_error "Could not establish the IAP tunnel. Is the VM running?"
                print_error "Serial console still works: $0 debug logs serial"
                exit 1
            fi
        fi

        # Pass the password by environment rather than argv so it stays out of the
        # process table. Resolved through the same keychain-first helper the rest of
        # the script uses.
        NIMBUS_PASSWORD="$(get_nimbus_password)"
        export NIMBUS_PASSWORD
        if [[ -z "$NIMBUS_PASSWORD" ]]; then
            print_warning "No VM password available; WinRM checks will fail (serial logs still work)."
        fi

        debug_args=(--instance "$VM_NAME" --zone "$ZONE" --project "$PROJECT")
        if [[ "$WANTS_SERIAL" == "false" ]]; then
            debug_args+=(--host 127.0.0.1 --port "$LOCAL_WINRM_PORT")
        fi

        # `uv run` resolves the project from the current directory, so run from the
        # repo root regardless of where the caller invoked this script.
        (cd "$SCRIPT_DIR" && uv run python3 "$SCRIPT_DIR/scripts/nimbus-debug.py" "${debug_args[@]}" "$@")
        ;;

    *)
        usage
        ;;
esac
