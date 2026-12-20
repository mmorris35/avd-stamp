variable "resource_group_name" {
  description = "Resource group that holds the AVD resources."
  type        = string
}

variable "location" {
  description = "Azure region; must offer AVD."
  type        = string
}

variable "stamp_admin_group_id" {
  description = "Object id of the group assigned to the desktop."
  type        = string
}

variable "host_pool_name" {
  description = "Name of the personal host pool."
  type        = string
  default     = "stamp-hp"
}

variable "vm_size" {
  description = "Session host VM size."
  type        = string
  default     = "Standard_D4as_v5"
}

variable "start_vm_on_connect" {
  description = "Start the session host when a user connects."
  type        = bool
  default     = true
}
