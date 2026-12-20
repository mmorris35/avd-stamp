output "client_id" {
  description = "Client id of the stamp identity, as given."
  value       = var.client_id
}

output "location_fence_enabled" {
  description = "True when at least one allowed IP range is configured."
  value       = length(var.allowed_ip_ranges) > 0
}
