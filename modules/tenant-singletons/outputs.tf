output "security_defaults_is_enabled" {
  description = "The isEnabled value held in state (null when the singleton was skipped)."
  value       = local.sd_present ? var.security_defaults_is_enabled : null
}

output "security_defaults_object_id" {
  description = "The record id of the Security Defaults singleton (data/singletons.json), the name the wrapper's prior record and the read-back use."
  value       = local.sd.object_id
}

output "skipped_singletons" {
  description = "Singletons not held because the wrapper did not supply their current value (named, never silent)."
  value       = local.skipped
}
