# Inputs of the tenant-singletons module. The wrapper (stamp.ps1, lib/Singletons.ps1) sets both values from what it read
# and recorded: 'current' is Graph's value at this run, 'is_enabled' is the value to hold. Until enforce they are equal.

variable "security_defaults_current" {
  description = "isEnabled of /policies/identitySecurityDefaultsEnforcementPolicy as the wrapper read it from Graph this run (after the write-once prior record was written and read back). null means the wrapper did not run: the singleton is skipped and named."
  type        = bool
  default     = null
}

variable "security_defaults_is_enabled" {
  description = "The isEnabled value this stamp holds. stamp apply passes the recorded prior value (never a change); enforce (J7) is the only verb allowed to pass a different value, with allow_change."
  type        = bool
  default     = null
}

variable "allow_change" {
  description = "enforce (J7) only: permit is_enabled to differ from current. Off for every other verb, so a stamp plan never changes isEnabled (review B1)."
  type        = bool
  default     = false
}

variable "ca_mfa_policy_id" {
  description = "Graph id of the stamp's Conditional Access MFA policy (root passes module.ca.policy_ids of the data/gates.json enforce.ca_mfa_template). Review N1: when allow_change would turn Security Defaults off, the module reads this policy's live state through Graph and refuses unless it is enabled, so a plain `terraform apply -var allow_change=true` outside enforce cannot leave the tenant without MFA."
  type        = string

  validation {
    condition     = length(trimspace(var.ca_mfa_policy_id)) > 0
    error_message = "ca_mfa_policy_id must not be empty."
  }
}

variable "ca_enforced" {
  description = "The stamp's Conditional Access flag, as the root passes it (var.ca_enforced, from the stamp's current record). Review C1: while it is true and this module holds Security Defaults off, the Conditional Access MFA policy must read enabled live, or the plan is refused by name; a hand-set report-only policy is never silently re-enabled around a tenant without MFA. false with Security Defaults off (an org that ran its own Conditional Access before the stamp, not enforced) is not refused by this rule."
  type        = bool
  default     = false
}
