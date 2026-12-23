output "emergency_group_id" {
  description = "The emergency-access group every policy excludes (read, never managed)."
  value       = local.emergency_id
}

output "policy_ids" {
  # object_id, not id: azuread 3.10.0 sets id to the whole path (/identity/conditionalAccess/policies/<guid>), object_id to the GUID.
  description = "Conditional Access policy object ids (GUIDs, as Graph names them), keyed by template name."
  value       = { for k, p in azuread_conditional_access_policy.this : k => p.object_id }
}

output "policy_states" {
  description = "Each stamped policy's state, keyed by template name (all report-only, or all enabled when var.enforced is true)."
  value       = { for k, p in azuread_conditional_access_policy.this : k => p.state }
}

output "skipped_templates" {
  description = "Templates not stamped because their input is absent (the terms-of-use template without an agreement id)."
  value       = local.skipped
}

output "device_filter_rule" {
  description = "The rendered device-class exclude filter, for the read-back and the tests."
  value       = local.device_rule
}

output "exclude_groups" {
  description = "Excluded groups per policy as the module built them (the emergency group first)."
  value       = local.final_exclude_groups
}
