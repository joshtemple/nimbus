#!/bin/zsh

# Project Nimbus Local VM Control Shell Utility
# Facilitates starting, stopping, and tunneling to your stateless gaming workstation.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VM_NAME="nimbus-spot-rig"
PROJECT="nimbus-rig"
DEFAULT_ZONE="us-east4-a"

# Prioritized list of zones to hunt for capacity
CANDIDATE_ZONES=(
    "us-east4-a"
    "us-east4-c"
    "us-east1-c"
    "us-central1-f"
    "us-west1-a"
    "us-east1-b"
    "us-central1-a"
    "us-west1-b"
)

# Print colored messages
print_status() {
    echo -e "\033[1;34m[Nimbus]\033[0m $1"
}

print_success() {
    echo -e "\033[1;32m[Nimbus]\033[0m $1"
}

print_warning() {
    echo -e "\033[1;33m[Nimbus]\033[0m $1"
}

print_error() {
    echo -e "\033[1;31m[Nimbus]\033[0m $1"
}

# Dynamic zone detection: query GCP for the instance zone if it exists, fallback to DEFAULT_ZONE
DETECTED_ZONE=$(gcloud compute instances list --filter="name=$VM_NAME" --format="value(zone)" --project="$PROJECT" 2>/dev/null | head -n 1)

if [[ -n "$DETECTED_ZONE" ]]; then
    ZONE="${DETECTED_ZONE##*/}"
else
    ZONE="$DEFAULT_ZONE"
fi

wait_for_sunshine() {
    local ip="$1"
    local port=47989
    local max_wait=300 # 5 minutes
    local elapsed=0
    local spinner=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
    local spin_idx=1
    
    print_status "Checking if Sunshine streaming service is active on $ip:$port..."
    print_status "This rig hydrates on boot: running RAID config, downloading Steam VHDX,"
    print_status "restoring saves via Ludusavi, configuring displays, and starting services."
    print_status "Press [Space] or 's' to bypass wait and launch Moonlight immediately."
    echo ""
    
    while [ $elapsed -lt $max_wait ]; do
        # Check port quickly (timeout 1s)
        if nc -z -w 1 "$ip" "$port" >/dev/null 2>&1; then
            echo -ne "\r\033[K"
            print_success "Sunshine is active and listening! Ready to stream."
            return 0
        fi
        
        # Display progress status
        local spin_char="${spinner[spin_idx]}"
        echo -ne "\r\033[K\033[1;36m[$spin_char]\033[0m Waiting for streaming rig to hydrate... (${elapsed}s elapsed)"
        
        # Wait 0.5s for keypress or timeout
        if read -t 0.5 -k 1 key; then
            if [[ "$key" == " " || "$key" == "s" || "$key" == "S" || "$key" == $'\n' ]]; then
                echo -ne "\r\033[K"
                print_warning "Wait bypassed by user."
                return 0
            fi
        fi
        
        spin_idx=$(( (spin_idx % 10) + 1 ))
        elapsed=$((elapsed + 1))
    done
    
    echo -ne "\r\033[K"
    print_warning "Timed out waiting for Sunshine to start (300s). Proceeding anyway..."
    return 1
}

usage() {
    echo "Usage: $0 {start|stop|status|tunnel|debug}"
    echo "  start   - Boots up the Spot instance and retrieves the Moonlight streaming IP."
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
        # Prioritize primary zone or candidate zones
        # If the VM does not exist, run the hunter-provisioner to find capacity and create it
        if [[ -z "$DETECTED_ZONE" ]]; then
            print_status "VM '$VM_NAME' does not exist in any zone. Initiating Hunter-Provisioner..."
            success=false
            for candidate_zone in "${CANDIDATE_ZONES[@]}"; do
                cand_region="${candidate_zone%-*}"
                if [[ "$cand_region" != "us-east4" ]]; then
                    print_warning "Warning: Zone $candidate_zone is in region $cand_region (GCS bucket is in us-east4)."
                    print_warning "Running the VM here will incur cross-region GCS egress charges on boot."
                fi
                
                print_status "Attempting to provision VM in zone $candidate_zone..."
                (cd "${SCRIPT_DIR}/terraform" && terraform apply -var="zone=$candidate_zone" -var="region=$cand_region" -auto-approve)
                
                if [[ $? -eq 0 ]]; then
                    print_success "VM successfully provisioned and started in zone $candidate_zone."
                    ZONE="$candidate_zone"
                    success=true
                    break
                else
                    print_warning "Failed to provision VM in zone $candidate_zone. Checking next zone..."
                fi
            done
            
            if [[ "$success" = "false" ]]; then
                print_error "Failed to provision VM in any candidate zone. Ensure quotas are active and Spot capacity is available."
                exit 1
            fi
        else
            # Try to start it in its current zone
            print_status "Starting ephemeral Spot VM: $VM_NAME in zone $ZONE..."
            temp_err=$(mktemp)
            gcloud compute instances start "$VM_NAME" --zone="$ZONE" --project="$PROJECT" 2>"$temp_err"
            start_status=$?
            
            # Print stderr
            cat "$temp_err" >&2
            
            if [[ $start_status -eq 0 ]]; then
                print_success "VM started successfully."
                rm -f "$temp_err"
            else
                err_msg=$(cat "$temp_err")
                rm -f "$temp_err"
                
                if echo "$err_msg" | grep -qE "does not have enough resources|STOCKOUT|ZONE_RESOURCE_POOL_EXHAUSTED|Quota"; then
                    print_warning "Zone $ZONE is experiencing a Spot stockout."
                    print_status "Initiating Multi-Zone Capacity Hunter..."
                    
                    hunt_zones=()
                    for z in "${CANDIDATE_ZONES[@]}"; do
                        if [[ "$z" != "$ZONE" ]]; then
                            hunt_zones+=("$z")
                        fi
                    done
                    
                    success=false
                    for candidate_zone in "${hunt_zones[@]}"; do
                        cand_region="${candidate_zone%-*}"
                        if [[ "$cand_region" != "us-east4" ]]; then
                            print_warning "Warning: Zone $candidate_zone is in region $cand_region (GCS bucket is in us-east4)."
                            print_warning "Running the VM here will incur cross-region GCS egress charges on boot."
                        fi
                        
                        print_status "Migrating VM: Re-provisioning in zone $candidate_zone..."
                        (cd "${SCRIPT_DIR}/terraform" && terraform apply -var="zone=$candidate_zone" -var="region=$cand_region" -auto-approve)
                        
                        if [[ $? -eq 0 ]]; then
                            print_success "VM successfully migrated and started in zone $candidate_zone."
                            ZONE="$candidate_zone"
                            success=true
                            break
                        else
                            print_warning "Failed to provision VM in zone $candidate_zone. Checking next zone..."
                        fi
                    done
                    
                    if [[ "$success" = "false" ]]; then
                        print_error "Failed to start or migrate VM in any candidate zone."
                        exit 1
                    fi
                else
                    print_error "Failed to start VM due to an unexpected error (non-stockout)."
                    exit 1
                fi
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
        wait_for_sunshine "$PUBLIC_IP"
        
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
        print_status "Gracefully stopping VM: $VM_NAME..."
        print_warning "This automatically triggers the Windows shutdown sequence, backing up saves to GCS..."
        gcloud compute instances stop "$VM_NAME" --zone="$ZONE" --project="$PROJECT" --discard-local-ssd=true
        
        if [[ $? -eq 0 ]]; then
            print_success "VM stopped. Your stateless workspace has been fully persisted to GCS."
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
                if nc -z -w 1 "$PUBLIC_IP" 47989 >/dev/null 2>&1; then
                    STREAM_STATUS_FORMATTED="\033[1;32mREADY (Active)\033[0m"
                else
                    STREAM_STATUS_FORMATTED="\033[1;36mPENDING (Hydrating...)\033[0m"
                fi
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
        SCRIPT_DIR=$(dirname "$0")
        
        # Get active IP
        PUBLIC_IP=$(gcloud compute instances describe "$VM_NAME" \
            --zone="$ZONE" \
            --project="$PROJECT" \
            --format="get(networkInterfaces[0].accessConfigs[0].natIP)" 2>/dev/null)
            
        if [[ -z "$PUBLIC_IP" ]]; then
            print_error "VM is not running or does not have a public IP active. Please start it first using: $0 start"
            exit 1
        fi
        
        # Read password
        PASSWORD_FILE="$SCRIPT_DIR/.password"
        if [[ -f "$PASSWORD_FILE" ]]; then
            PASSWORD=$(cat "$PASSWORD_FILE")
        else
            print_error "Password file not found at $PASSWORD_FILE"
            exit 1
        fi
        
        # Run diagnostic tool
        uv run python3 "$SCRIPT_DIR/scripts/nimbus-debug.py" --host "$PUBLIC_IP" --password "$PASSWORD" "$@"
        ;;

    *)
        usage
        ;;
esac
