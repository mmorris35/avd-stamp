# Tenant singletons (design v1m section 3.6; job J6). Settings that exist before the stamp and are never created or
# deleted, only held: Security Defaults (identitySecurityDefaultsEnforcementPolicy) through microsoft/msgraph 0.6.0
# msgraph_update_resource (docs/resources/update_resource.md: url, api_version, body, update_method PATCH by default;
# "When msgraph_update_resource is deleted, no operation will be performed, and these properties will stay unchanged").
#
# Because destroy is a state-only drop, restore is an explicit wrapper step: undo PATCHes the recorded prior value back,
# reads it back, and only then runs terraform destroy (restore-before-destroy, lib/Singletons.ps1). The write-once prior
# record lives in the private state storage account (design section 5), written by the wrapper before any change (W3).
#
# J6 never changes isEnabled: the precondition below refuses a plan whose held value differs from the current one unless
# enforce (J7) says allow_change. Every Conditional Access policy is report-only until enforce, so turning Security
# Defaults off here would leave the tenant with no MFA (review B1).
#
# J7 review N1: allow_change alone is not enough to turn Security Defaults off. The module reads the stamp's Conditional
# Access MFA policy (id from the CA module output) through a Graph data source (microsoft/msgraph 0.6.0
# docs/data-sources/resource.md: url, response_export_values as JMESPath, output) and refuses the switch unless that policy
# reads back enabled. The wrapper enables and reads back the policy first (lib/gates/Enforce.ps1); this is the rule in
# Terraform, so the wrapper is not the only guard.
#
# J7 review C1: N1 fires only on the switch. After enforce, Security Defaults is already off, so a plain apply never read the
# MFA policy, and a policy someone had set back to report-only by hand was silently re-enabled by the CA stage. Now, while
# the root's ca_enforced flag is true AND this module holds Security Defaults off, the MFA policy must read enabled live,
# or the plan is refused by name. The rule is NOT keyed on Security Defaults off alone: a tenant that had it off before the
# stamp (an org running its own Conditional Access), not enforced, still applies. The wrapper mirrors the rule before any
# apply (Assert-ApplyKeepsCaState), because its staged apply runs the CA stage before this module's read.

locals {
  singletons_data = jsondecode(file("${path.module}/../../data/singletons.json"))
  sd              = local.singletons_data.singletons.securityDefaults
  gates_data      = jsondecode(file("${path.module}/../../data/gates.json"))
  ca_enabled      = local.gates_data.enforce.ca_enabled_state

  # N1: the switch off is the case allow_change exists for; it needs the MFA policy enabled, read live.
  turning_off    = var.allow_change && var.security_defaults_is_enabled == false && var.security_defaults_current == true
  ca_mfa_state   = try(data.msgraph_resource.ca_mfa_policy.output.state, "unread")
  ca_mfa_enabled = local.ca_mfa_state == local.ca_enabled

  # C1: holding Security Defaults off while the stamp says enforced needs the MFA policy enabled, read live, on EVERY plan.
  holding_off_enforced = var.ca_enforced && var.security_defaults_is_enabled == false

  # The wrapper supplies both values; with neither (a plan outside the wrapper) the singleton is skipped and named.
  sd_present = var.security_defaults_current != null && var.security_defaults_is_enabled != null
  skipped    = local.sd_present ? [] : [local.sd.object_id]

  # Graph refuses to turn Security Defaults on while any Conditional Access policy exists, in any state (Learn, "Set up
  # multifactor authentication": "in any state (Off, On, or Report only)"), and by this stage the stamp's own exist. So a
  # value that already reads on is held without a write; every other case still goes through the resource and its rules.
  sd_write = local.sd_present && !(var.security_defaults_current == true && var.security_defaults_is_enabled == true)
}

# The live state of the stamp's MFA policy (GET /identity/conditionalAccess/policies/{id}, application Policy.Read.All).
data "msgraph_resource" "ca_mfa_policy" {
  url         = "/identity/conditionalAccess/policies/${var.ca_mfa_policy_id}"
  api_version = "v1.0"

  response_export_values = {
    state = "state"
  }
}

resource "msgraph_update_resource" "security_defaults" {
  count = local.sd_write ? 1 : 0

  url         = local.sd.graph_url
  api_version = local.sd.api_version

  body = {
    (local.sd.property) = var.security_defaults_is_enabled
  }

  response_export_values = {
    is_enabled = local.sd.property
  }

  lifecycle {
    precondition {
      condition     = var.allow_change || var.security_defaults_is_enabled == var.security_defaults_current
      error_message = "singleton ${local.sd.object_id}: a stamp plan never changes ${local.sd.property} (current ${var.security_defaults_current}, requested ${var.security_defaults_is_enabled}); the switch belongs to enforce (data/singletons.json change_owner)."
    }
    # Review N1: Security Defaults goes off only while the Conditional Access MFA policy is enabled (read live), whoever set allow_change.
    precondition {
      condition     = !local.turning_off || local.ca_mfa_enabled
      error_message = "singleton ${local.sd.object_id}: allow_change would turn ${local.sd.property} off, but the Conditional Access MFA policy ${var.ca_mfa_policy_id} reads state '${local.ca_mfa_state}', not '${local.ca_enabled}'; the tenant would be left without MFA. enforce enables the policy and reads it back first (review N1)."
    }
    # Review C1: while the stamp says enforced and Security Defaults is held off, the MFA policy must read enabled live; a
    # policy set back to report-only by hand is refused by name, never silently re-enabled. Not keyed on Security Defaults
    # off alone: not enforced with it off (an org's own Conditional Access, from before the stamp) still applies.
    precondition {
      condition     = !local.holding_off_enforced || local.ca_mfa_enabled
      error_message = "singleton ${local.sd.object_id}: the stamp says enforced (ca_enforced) and holds ${local.sd.property} off, but the Conditional Access MFA policy ${var.ca_mfa_policy_id} reads state '${local.ca_mfa_state}', not '${local.ca_enabled}'; the tenant is without MFA and applying would silently re-enable a policy someone changed by hand. Run stamp readback, then decide: undo, or enable the policy and read it back (review C1)."
    }
  }
}
