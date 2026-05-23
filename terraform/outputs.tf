output "instance_public_ip" {
  value       = google_compute_instance.gaming_vm.network_interface[0].access_config[0].nat_ip
  description = "The public IP address of the Nimbus Cloud Gaming VM. Use this IP address in Moonlight to connect to your stream."
}

output "service_account_email" {
  value       = google_service_account.gaming_sa.email
  description = "The email of the dedicated service account assigned to the instance."
}

output "gcloud_ssh_command" {
  value       = "gcloud compute ssh ${google_compute_instance.gaming_vm.name} --zone=${google_compute_instance.gaming_vm.zone}"
  description = "gcloud CLI command to connect to the instance via SSH/RDP tunnel for debugging."
}
