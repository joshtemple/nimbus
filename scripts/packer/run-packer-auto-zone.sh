#!/bin/bash
# run-packer-auto-zone.sh
# Proactively cycles through G2 L4 GPU enabled zones to find active capacity and bypass stockouts.

ZONES=(
  "us-east4-c"
  "us-east1-c"
  "us-central1-f"
  "us-west1-a"
  "us-east4-a"
  "us-east1-b"
  "us-central1-a"
  "us-west1-b"
)

PROJECT="nimbus-rig"

# Packer's winrm_password has no default, so the build fails immediately if this is unset.
if [ -z "${PKR_VAR_winrm_password}" ]; then
  PKR_VAR_winrm_password=$(security find-generic-password -s "nimbus-vm" -a "josh_temple032" -w 2>/dev/null)
  export PKR_VAR_winrm_password
fi

if [ -z "${PKR_VAR_winrm_password}" ]; then
  echo "❌ No bake credential found in the macOS keychain (service nimbus-vm, account josh_temple032)."
  echo "   Store one with: security add-generic-password -U -s nimbus-vm -a josh_temple032 -w '<password>'"
  exit 1
fi

# Packer only removes its temporary instance and disk on a graceful exit. Every stockout abort in the
# loop below leaves a 50GB disk billing indefinitely; eight accumulated this way between May and August
# 2026 at roughly $16/month. Sweep each zone once its build has definitively exited.
#
# Only ever call this for a zone whose packer process has already returned. The disk filter excludes
# attached disks, so an in-flight build is safe, but the instance sweep has no such guard.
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

cleanup_all_zones() {
  for z in "${ZONES[@]}"; do
    cleanup_zone "${z}"
  done
}

# Ctrl-C is a common source of leaked resources. Give Packer a few seconds to run its own cleanup first.
trap 'echo ""; echo "⚠️  Interrupted. Sweeping Packer temp resources across all candidate zones..."; sleep 5; cleanup_all_zones; exit 130' INT TERM

echo "=== Nimbus Multi-Zone Capacity Hunter ==="
echo "Candidate zones: ${ZONES[*]}"
echo "========================================="

for ZONE in "${ZONES[@]}"; do
  echo ""
  echo "--------------------------------------------------"
  echo "🚀 Attempting Packer build in zone: $ZONE"
  echo "--------------------------------------------------"
  
  LOG_FILE="packer_build_${ZONE}.log"
  
  # Run Packer and write output to both the console and the log file
  packer build -var="zone=${ZONE}" nimbus.pkr.hcl 2>&1 | tee "${LOG_FILE}"
  PACKER_STATUS=${PIPESTATUS[0]}
  
  if [ ${PACKER_STATUS} -eq 0 ]; then
    echo "🎉 Packer build successfully completed in zone: ${ZONE}!"
    rm -f "${LOG_FILE}"
    cleanup_zone "${ZONE}"
    exit 0
  else
    # Check if the failure was a temporary resource stockout or quota block
    if grep -qE "does not have enough resources|STOCKOUT|Quota" "${LOG_FILE}"; then
      echo "⚠️ Zone ${ZONE} is temporarily stocked out or blocked. Cleaning up and moving to next zone..."
      rm -f "${LOG_FILE}"
      cleanup_zone "${ZONE}"
    else
      echo "❌ Packer build failed in zone ${ZONE} due to a script or configuration error."
      echo "Please inspect ${LOG_FILE} for details."
      cleanup_zone "${ZONE}"
      exit ${PACKER_STATUS}
    fi
  fi
done

echo ""
echo "❌ ERROR: All G2 GPU candidate zones are currently experiencing capacity stockouts."
echo "Please wait a few minutes and try again."
cleanup_all_zones
exit 1
