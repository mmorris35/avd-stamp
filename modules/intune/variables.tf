# Inputs of the Intune module. The policies themselves are data (data/intune.json): no setting name, value, CSP path
# or Graph type is written here.

variable "assignment_group_id" {
  description = "Object id of the stamp's device group, the ONLY assignment target. Nothing is assigned by stamp apply (Intune has no report-only state); enforce posts the assignment bodies this module outputs."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.assignment_group_id))
    error_message = "assignment_group_id must be a lowercase GUID: a group object id, never 'All' or an empty value."
  }
}

variable "compliance_values" {
  description = "Optional overrides of the compliance settings, keyed by the Graph property name (data/intune.json compliance.settings). Every setting has its default in data; a key that is not a data setting fails the plan by name. Typed any (an object): a map(any) would unify a number and a string override into strings."
  type        = any
  default     = {}

  validation {
    condition     = can(keys(var.compliance_values))
    error_message = "compliance_values must be an object keyed by Graph property name."
  }
}

variable "profile" {
  description = "The profile being stamped. data/intune.json compliance.left_out.profiles names, per profile, the compliance settings that are left out of the policy. null (the default) leaves nothing out."
  type        = string
  default     = null
}

variable "policy_prefix" {
  description = "Display-name prefix for the policies this stamp owns."
  type        = string
  default     = "stamp"
}

variable "installer_sha256" {
  description = "Expected sha256 of the Win32 installer; a mismatch is refused before upload (the app object itself is a later job)."
  type        = string
  default     = null

  validation {
    condition     = var.installer_sha256 == null || can(regex("^[0-9a-f]{64}$", var.installer_sha256))
    error_message = "installer_sha256 must be 64 lowercase hex characters."
  }
}

variable "twins_file" {
  description = "Twin fixtures only: a .json file under tests/fixtures/intune-twins/ whose top-level keys are merged over data/intune.json. Any other path is refused, so the operator's values can never change a policy."
  type        = string
  default     = null

  validation {
    condition     = var.twins_file == null || can(regex("(^|/)tests/fixtures/intune-twins/[^/]+\\.json$", var.twins_file))
    error_message = "twins_file may only name a .json file under tests/fixtures/intune-twins/."
  }
}
