# Rehearsal inputs. Start-Rehearsal writes them to <state_dir>/rehearsal.tfvars.json from the values file.
# There is deliberately NO variable for entra_join [R3]: main.tf passes the literal false.

locals {
  avd = jsondecode(file("${path.module}/../../data/avd.json"))
}

variable "subscription_id" {
  description = "Azure subscription the rehearsal group lives in (the one az account show returns; typed back by the operator before apply)."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.subscription_id))
    error_message = "subscription_id must be a lowercase GUID."
  }
}

variable "resource_group_name" {
  description = "Dedicated rehearsal resource group. Must start with the rehearsal prefix in data/avd.json (rehearsal.resource_group_prefix), so teardown can only target a rehearsal group."
  type        = string

  validation {
    condition     = startswith(var.resource_group_name, local.avd.rehearsal.resource_group_prefix) && length(var.resource_group_name) > length(local.avd.rehearsal.resource_group_prefix)
    error_message = "resource_group_name must start with the rehearsal prefix '${local.avd.rehearsal.resource_group_prefix}' and carry a suffix."
  }
}

variable "location" {
  description = "Azure region for the rehearsal (checked against the AVD region list by the module)."
  type        = string
  default     = "eastus"
}

variable "vm_size" {
  description = "Session host size for the rehearsal (checked against the allowed-size list by the module; priced in README.md)."
  type        = string
  default     = "Standard_D4as_v5"
}

variable "use_existing_group" {
  description = "Existing-group mode: deploy into a resource group that already exists (for example one made by the fleet-test identity bootstrap) instead of creating it. Stop-Rehearsal then keeps the group and verifies only that nothing tagged is left."
  type        = bool
  default     = false
}
