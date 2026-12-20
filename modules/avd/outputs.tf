output "host_pool_name" {
  description = "Name of the personal host pool."
  value       = var.host_pool_name
}

output "host_pool_id" {
  description = "Resource id of the host pool (null until J5)."
  value       = null
}
