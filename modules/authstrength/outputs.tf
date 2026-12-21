output "policy_id" {
  description = "Graph id of the custom authentication strength policy."
  value       = msgraph_resource.strength.id
}

output "allowed_combinations" {
  description = "The combinations the stamp requested, from data (the read-back compares Graph against the same data)."
  value       = local.allowed_combinations
}
