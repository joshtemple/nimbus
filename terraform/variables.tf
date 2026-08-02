variable "project" {
  type        = string
  description = "The GCP project ID to deploy resources into."
  default     = "nimbus-rig"
}

variable "region" {
  type        = string
  description = "The GCP region for regional resources."
  default     = "us-east4"
}

variable "zone" {
  type        = string
  description = "The GCP zone for the compute instance."
  default     = "us-east4-a"
}

variable "bucket_name" {
  type        = string
  description = "The name of the GCS bucket for game state and binaries."
  default     = "nimbus-rig-data"
}

variable "tfstate_bucket_name" {
  type        = string
  description = "The name of the GCS bucket for Terraform remote state."
  default     = "nimbus-rig-tfstate"
}

variable "machine_type" {
  type        = string
  description = "The machine type for the gaming instance (must support G2 GPU instance types)."
  default     = "g2-standard-4"
}

variable "image_family" {
  type        = string
  description = "The family name of the custom machine image baked by Packer."
  default     = "nimbus-base"
}

# Supplied via TF_VAR_admin_password, which nimbus.sh sources from the macOS keychain
# (service "nimbus-vm", account "josh_temple032"). Deliberately has no default: a missing
# password should fail the plan loudly rather than silently create an unusable account.
variable "admin_password" {
  type        = string
  description = "Password for the interactive gaming account, injected into instance metadata."
  sensitive   = true
}

variable "billing_account" {
  type        = string
  description = "Billing account ID used for the budget alert."
  default     = "016F2E-9FC5AA-5A8374"
}

variable "budget_amount_usd" {
  type        = number
  description = "Monthly budget in USD. Alerts only -- GCP budgets notify, they do not cap spend."
  default     = 30
}

variable "budget_alert_email" {
  type        = string
  description = "Email address to notify on budget thresholds."
  default     = "josh.temple032@gmail.com"
}
