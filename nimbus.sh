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

# Sunshine comes up well before the game library finishes hydrating, so these are separate signals.
# You can connect and use the desktop while nimbus/library is still unset; Steam just won't see
# E:\SteamLibrary yet.
nimbus_library_state() {
    gcloud compute instances get-guest-attributes "$VM_NAME" \
        --zone="$ZONE" --project="$PROJECT" \
        --query-path=nimbus/library --format="value(value)" 2>/dev/null
}

wait_for_sunshine() {
    local max_wait=600
    local start=$SECONDS
    local spinner=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
    local spin_idx=1
    local last_poll=-10
    local state=""

    print_status "Waiting for the rig to report ready..."
    print_status "This rig hydrates on boot: initialising the local SSD, downloading the Steam VHDX,"
    print_status "restoring saves via Ludusavi, configuring displays, and starting Sunshine."
    print_status "Press [Space] or 's' to bypass the wait and launch Moonlight immediately."
    echo ""

    while (( SECONDS - start < max_wait )); do
        local elapsed=$(( SECONDS - start ))

        # The guest-attribute lookup is a real API call, so poll it every 5s rather than every frame.
        if (( elapsed - last_poll >= 5 )); then
            last_poll=$elapsed
            state="$(nimbus_ready_state)"
            if [[ "$state" == "1" ]]; then
                echo -ne "\r\033[K"
                print_success "Rig reported ready. Sunshine is running interactively."
                if [[ "$(nimbus_library_state)" != "1" ]]; then
                    print_warning "Game library is still hydrating -- you can connect now, but Steam"
                    print_warning "will not see E:\\SteamLibrary until it finishes."
                fi
                return 0
            elif [[ "$state" == "0" ]]; then
                echo -ne "\r\033[K"
                print_warning "Rig finished booting but Sunshine is NOT in an interactive session."
                print_warning "Streaming will likely show a black screen. Check: $0 debug logs startup"
                return 1
            fi
        fi

        local spin_char="${spinner[spin_idx]}"
        echo -ne "\r\033[K\033[1;36m[$spin_char]\033[0m Waiting for streaming rig to hydrate... (${elapsed}s elapsed)"

        if read -t 0.5 -k 1 key; then
            if [[ "$key" == " " || "$key" == "s" || "$key" == "S" || "$key" == $'\n' ]]; then
                echo -ne "\r\033[K"
                print_warning "Wait bypassed by user. The rig may not be ready yet."
                return 0
            fi
        fi

        spin_idx=$(( (spin_idx % 10) + 1 ))
    done

    echo -ne "\r\033[K"
    print_warning "Timed out after ${max_wait}s waiting for the rig to report ready. Proceeding anyway..."
    return 1
}

# Provision the VM in the first zone with Spot capacity. Terraform is the only path that creates the
# instance, so both the cold-start and the stockout-migration cases reduce to the same loop -- they
# were previously two near-identical copies.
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

usage() {
    echo "Usage: ${SCRIPT_NAME} {start|stop|status|tunnel|debug}"
    echo "  start [--any-region]"
    echo "          - Boots up the Spot instance and retrieves the Moonlight streaming IP."
    echo "            Hunts us-east4 only by default; --any-region widens the search at the"
    echo "            cost of cross-region GCS egress on every boot."
    echo "  stop    - Stops the instance gracefully (automatically executing GCS save backup)."
    echo "  status  - Displays VM power state, public IP, and active sessions."
    echo "  tunnel  - Initiates the secure SSH tunnel to access Sunshine settings."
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
        echo "--------------------------------------------------------"
        echo "Moonlight Config Instructions:"
        echo "  1. Open Moonlight on your Mac."
        echo "  2. Add host with IP: $PUBLIC_IP"
        echo "  3. Start a secure SSH tunnel in another terminal if pairing is needed:"
        echo "     $0 tunnel"
        echo "--------------------------------------------------------"
        
        # Wait for Sunshine hydration to complete before offering to launch Moonlight
        wait_for_sunshine
        
        # Interactive launcher
        echo -n "Do you want to launch the Moonlight stream automatically? [y/n] "
        read -k 1 choice
        echo ""
        if [[ "$choice" =~ ^[Yy]$ ]]; then
            print_status "Launching Moonlight and connecting to '$PUBLIC_IP'..."
            open -a Moonlight --args stream "$PUBLIC_IP" "Desktop"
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

        # Determine Stream Status
        if [[ "$VM_STATUS" = "RUNNING" ]]; then
            if [[ -n "$PUBLIC_IP" ]]; then
                # Uses the rig's own readiness marker, not a port probe. See wait_for_sunshine.
                case "$(nimbus_ready_state)" in
                    1)
                        if [[ "$(nimbus_library_state)" == "1" ]]; then
                            STREAM_STATUS_FORMATTED="\033[1;32mREADY (Interactive, library mounted)\033[0m"
                        else
                            STREAM_STATUS_FORMATTED="\033[1;32mREADY\033[0m \033[1;36m(library still hydrating)\033[0m"
                        fi
                        ;;
                    0) STREAM_STATUS_FORMATTED="\033[1;31mDEGRADED (Sunshine not interactive)\033[0m" ;;
                    *) STREAM_STATUS_FORMATTED="\033[1;36mPENDING (booting...)\033[0m" ;;
                esac
            else
                STREAM_STATUS_FORMATTED="\033[1;33mPENDING (No Public IP)\033[0m"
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
