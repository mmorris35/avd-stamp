output "client_id" {
  description = "Client id of the stamp identity, as given."
  value       = var.client_id
}

output "stamp_admin_group_id" {
  description = "Object id of the stamp-admin group, as given (recorded for plan and validate)."
  value       = var.stamp_admin_group_id
}

output "profile" {
  description = "Profile name, as given (recorded for plan and validate)."
  value       = var.profile
}
