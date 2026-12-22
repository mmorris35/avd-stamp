# Inputs of the Conditional Access module. The policies themselves are data (data/ca-templates.json): no condition,
# value or application id is written here. The emergency-group exclusion is NOT an input: the module adds it.

variable "emergency_group_id" {
  description = "Object id of the emergency-access (break-glass) group. Read as a data source; the plan is refused if it is missing or has fewer members than data/ca-templates.json emergency_group.minimum_members."
  type        = string

  validation {
    condition     = length(trimspace(var.emergency_group_id)) > 0
    error_message = "emergency_group_id must not be empty."
  }
}

variable "stamp_admin_group_id" {
  description = "Object id of the stamp operators' group. It is never excluded from any policy; a template that excludes it fails the plan."
  type        = string
}

variable "authentication_strength_policy_id" {
  description = "Graph id of the custom authentication strength (modules/authstrength output policy_id). The grant control of the MFA and admin-portal templates."
  type        = string
}

variable "vm_device_ids" {
  description = "Entra device id(s) of the stamped session host VM, matched by the device-class block-all filter (design v1k section 13). Empty is allowed: the rule is then rendered without the deviceId clause (data device_class.rule_template_no_vm), never with an empty list."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for v in var.vm_device_ids : can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", v))])
    error_message = "every vm_device_ids entry must be a device id GUID."
  }
}

variable "operator_user_object_id" {
  description = "Optional: the operator's user object id, excluded from the two device-class policies only (section 13; listed in EXCEPTIONS). Empty means no operator exception. Any other policy that excludes it fails the plan."
  type        = string
  default     = ""
}

variable "terms_of_use_id" {
  description = "Optional: id of the terms-of-use agreement. Empty skips the terms-of-use template, and the skipped template is named in the module outputs and the read-back."
  type        = string
  default     = ""
}

variable "enforced" {
  description = "Conditional Access state for every policy this module holds: false (default) is report-only, true is enabled (the state name from data/gates.json enforce.ca_enabled_state). Set by the wrapper from the stamp's current record (root ca_enforced); enforce turns it on after the sign-in evidence gates, undo turns it off. Terraform is the only writer of CA state (review B1): no other path changes a policy's state."
  type        = bool
  default     = false
}

variable "policy_prefix" {
  description = "Display-name prefix for the policies this stamp owns."
  type        = string
  default     = "stamp"
}

variable "templates_file" {
  description = "Twin fixtures only: a .json file under tests/fixtures/ca-twins/ whose 'templates' map is merged over data/ca-templates.json. Any other path is refused, so the operator's values can never change a template."
  type        = string
  default     = null

  validation {
    condition     = var.templates_file == null || can(regex("(^|/)tests/fixtures/ca-twins/[^/]+\\.json$", var.templates_file))
    error_message = "templates_file may only name a .json file under tests/fixtures/ca-twins/."
  }
}
