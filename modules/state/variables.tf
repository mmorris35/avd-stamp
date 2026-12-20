variable "resource_group_name" {
  description = "Resource group that holds the state storage account."
  type        = string
}

variable "location" {
  description = "Azure region of the state storage account."
  type        = string
}

variable "container_name" {
  description = "Blob container that holds the state file."
  type        = string
  default     = "tfstate"
}

variable "state_key" {
  description = "Blob name of the state file."
  type        = string
  default     = "avd-stamp.tfstate"
}
