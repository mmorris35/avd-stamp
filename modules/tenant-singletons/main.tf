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

locals {
  singletons_data = jsondecode(file("${path.module}/../../data/singletons.json"))
  sd              = local.singletons_data.singletons.securityDefaults

  # The wrapper supplies both values; with neither (a plan outside the wrapper) the singleton is skipped and named.
  sd_present = var.security_defaults_current != null && var.security_defaults_is_enabled != null
  skipped    = local.sd_present ? [] : [local.sd.object_id]
}

resource "msgraph_update_resource" "security_defaults" {
  count = local.sd_present ? 1 : 0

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
  }
}
