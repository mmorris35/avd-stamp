output "resource_group_name" {
  description = "The rehearsal resource group."
  value       = module.avd.resource_group_name
}

output "host_pool_name" {
  description = "Host pool name, used by Start-Rehearsal to read the session host status back."
  value       = module.avd.host_pool_name
}

output "host_pool_id" {
  description = "Host pool resource id."
  value       = module.avd.host_pool_id
}

output "desktop_object_id" {
  description = "Desktop object id (the ms-avd:connect resourceid)."
  value       = module.avd.desktop_object_id
}

output "session_host_name" {
  description = "Session host VM name."
  value       = module.avd.session_host_name
}

output "entra_join_extension_count" {
  description = "Must be 0: the rehearsal plans no Entra-join extension."
  value       = module.avd.entra_join_extension_count
}
