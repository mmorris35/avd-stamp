# Nothing secret: no output references the registration token (azurerm_virtual_desktop_host_pool_registration_info)
# or the admin password (random_password); tests/pester/AvdModule.Tests.ps1 and tests/avd.tftest.hcl check that.

output "host_pool_name" {
  description = "Name of the personal host pool."
  value       = azurerm_virtual_desktop_host_pool.this.name
}

output "host_pool_id" {
  description = "Resource id of the host pool."
  value       = azurerm_virtual_desktop_host_pool.this.id
}

output "desktop_object_id" {
  description = "objectId of the default desktop of the application group: the resourceid of the ms-avd:connect link."
  value       = data.azapi_resource.desktop.output.object_id
}

output "workspace_id" {
  description = "Resource id of the workspace."
  value       = azurerm_virtual_desktop_workspace.this.id
}

output "resource_group_name" {
  description = "Resource group holding the AVD resources."
  value       = local.resource_group_name
}

output "session_host_vm_id" {
  description = "Resource id of the session host VM."
  value       = azurerm_windows_virtual_machine.session_host.id
}

output "session_host_name" {
  description = "Name of the session host VM."
  value       = azurerm_windows_virtual_machine.session_host.name
}

output "entra_join_extension_count" {
  description = "Number of Entra-join (AADLoginForWindows) extensions planned: 1 when entra_join is true, 0 when false."
  value       = length(azurerm_virtual_machine_extension.entra_join)
}

output "log_analytics_workspace_id" {
  description = "Resource id of the Log Analytics workspace."
  value       = azurerm_log_analytics_workspace.this.id
}
