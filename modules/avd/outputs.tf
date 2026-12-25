# Nothing secret here: tests/pester/AvdModule.Tests.ps1 and tests/avd.tftest.hcl check that no output touches the
# registration info or the generated password.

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
  description = "Number of Entra-join extensions planned: 1 when entra_join is true, 0 when false."
  value       = length(azurerm_virtual_machine_extension.entra_join)
}

output "log_analytics_workspace_id" {
  description = "Resource id of the Log Analytics workspace."
  value       = azurerm_log_analytics_workspace.this.id
}

output "creates_resource_group" {
  description = "Whether this module creates the resource group (false for the stamp: bootstrap does)."
  value       = var.create_resource_group
}

output "tags" {
  description = "The tags every resource here carries; read-back, enforce and verify-clean list by the stamp's tag key."
  value       = var.tags
}

output "connect_access" {
  description = "Whether this module makes the role assignments and the user assignment a connection needs."
  value       = var.connect_access
}

output "encryption_at_host_enabled" {
  description = "Encryption at host as sent for the session host."
  value       = azurerm_windows_virtual_machine.session_host.encryption_at_host_enabled
}

output "desktop_user_assignment_id" {
  description = "Id of the action that assigned the desktop's user; it changes when the user is assigned again (a rebuilt VM). null when connect_access is false."
  value       = one(azapi_resource_action.assign_desktop_user[*].id)
}

output "agent_run_id" {
  description = "Id of the run command that installed and registered the desktop's agent."
  value       = azurerm_virtual_machine_run_command.register_session_host.id
}

output "agent_run_token_sha256" {
  description = "sha256 of the registration token that run used: it changes only when the agent is set up again. A hash, never the token."
  value       = nonsensitive(sha256([for p in azurerm_virtual_machine_run_command.register_session_host.protected_parameter : p.value][0]))
}

output "session_host_size" {
  description = "Size of the session host VM: what the caller named, else data's standard size."
  value       = local.vm_size
}
