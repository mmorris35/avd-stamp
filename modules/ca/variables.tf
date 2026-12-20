variable "emergency_group_id" {
  description = "Object id of the emergency-access group excluded from every policy."
  type        = string

  validation {
    condition     = length(trimspace(var.emergency_group_id)) > 0
    error_message = "emergency_group_id must not be empty."
  }
}

variable "stamp_admin_group_id" {
  description = "Object id of the stamp operators' group."
  type        = string
}

variable "report_only" {
  description = "When true every policy is created as enabledForReportingButNotEnforced. Enforce is a separate step."
  type        = bool
  default     = true
}

variable "policy_prefix" {
  description = "Display-name prefix for the policies this stamp owns."
  type        = string
  default     = "stamp"
}
