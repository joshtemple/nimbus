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
    exit 0
  else
    # Check if the failure was a temporary resource stockout or quota block
    if grep -qE "does not have enough resources|STOCKOUT|Quota" "${LOG_FILE}"; then
      echo "⚠️ Zone ${ZONE} is temporarily stocked out or blocked. Cleaning up and moving to next zone..."
      rm -f "${LOG_FILE}"
    else
      echo "❌ Packer build failed in zone ${ZONE} due to a script or configuration error."
      echo "Please inspect ${LOG_FILE} for details."
      exit ${PACKER_STATUS}
    fi
  fi
done

echo ""
echo "❌ ERROR: All G2 GPU candidate zones are currently experiencing capacity stockouts."
echo "Please wait a few minutes and try again."
exit 1
