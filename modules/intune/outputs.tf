output "compliance_policy_name" {
  description = "Display name of the compliance policy."
  value       = var.compliance_policy_name
}

output "compliance_policy_id" {
  description = "Graph id of the compliance policy (null until J6)."
  value       = null
}
