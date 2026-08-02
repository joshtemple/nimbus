output "instance_public_ip" {
  value       = google_compute_instance.gaming_vm.network_interface[0].access_config[0].nat_ip
  description = "The public IP address of the Nimbus Cloud Gaming VM. Use this IP address in Moonlight to connect to your stream."
}

output "service_account_email" {
  value       = google_service_account.gaming_sa.email
  description = "The email of the dedicated service account assigned to the instance."
}

# This is a Windows image with no SSH server; the previous `gcloud compute ssh` output could never
# have worked. Administrative access is IAP-only (see the allow-nimbus-iap-admin firewall rule).
output "iap_rdp_command" {
  value       = "gcloud compute start-iap-tunnel ${google_compute_instance.gaming_vm.name} 3389 --local-host-port=localhost:3389 --zone=${google_compute_instance.gaming_vm.zone} --project=${var.project}"
  description = "Opens an IAP tunnel for RDP. Connect your RDP client to localhost:3389."
}
