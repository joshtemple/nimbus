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
  default     = "g2-standard-8"
}

variable "image_family" {
  type        = string
  description = "The family name of the custom machine image baked by Packer."
  default     = "nimbus-base"
}
