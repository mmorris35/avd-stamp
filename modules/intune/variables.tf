variable "assignment_group_id" {
  description = "Object id of the group the policies and the app are assigned to."
  type        = string
}

variable "compliance_policy_name" {
  description = "Display name of the Windows compliance policy."
  type        = string
  default     = "stamp-windows-compliance"
}

variable "installer_sha256" {
  description = "Expected sha256 of the Win32 installer; a mismatch is refused before upload."
  type        = string
  default     = null

  validation {
    condition     = var.installer_sha256 == null || can(regex("^[0-9a-f]{64}$", var.installer_sha256))
    error_message = "installer_sha256 must be 64 lowercase hex characters."
  }
}
