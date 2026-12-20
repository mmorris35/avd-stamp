output "emergency_group_id" {
  description = "The emergency-access group every policy excludes."
  value       = var.emergency_group_id
}

output "policy_ids" {
  description = "Conditional Access policy ids, keyed by template name (empty until J4)."
  value       = {}
}
