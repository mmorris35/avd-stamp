# Offline plan of the AVD module (job J5, checks 1 to 3 and 6) with every provider mocked: no Azure call.
# The desktop objectId is read by an azapi data source after apply, so it is overridden here.

# The apply run feeds each resource's id into the next (subnet into NIC, NIC into VM, VM into the extension and run
# command, host pool into the app group), and azurerm parses those ids, so the mocks return well-formed ids.
mock_provider "azurerm" {
  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test" }
  }
  mock_resource "azurerm_virtual_network" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test/providers/Microsoft.Network/virtualNetworks/stamp-hp-vnet" }
  }
  mock_resource "azurerm_subnet" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test/providers/Microsoft.Network/virtualNetworks/stamp-hp-vnet/subnets/session-hosts" }
  }
  mock_resource "azurerm_network_security_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test/providers/Microsoft.Network/networkSecurityGroups/stamp-hp-nsg" }
  }
  mock_resource "azurerm_network_interface" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test/providers/Microsoft.Network/networkInterfaces/stamp-sh-0-nic" }
  }
  mock_resource "azurerm_windows_virtual_machine" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test/providers/Microsoft.Compute/virtualMachines/stamp-sh-0" }
  }
  mock_resource "azurerm_log_analytics_workspace" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test/providers/Microsoft.OperationalInsights/workspaces/stamp-law" }
  }
  mock_resource "azurerm_virtual_desktop_host_pool" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test/providers/Microsoft.DesktopVirtualization/hostPools/stamp-hp" }
  }
  mock_resource "azurerm_virtual_desktop_application_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test/providers/Microsoft.DesktopVirtualization/applicationGroups/stamp-dag" }
  }
  mock_resource "azurerm_virtual_desktop_workspace" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test/providers/Microsoft.DesktopVirtualization/workspaces/stamp-ws" }
  }
}
mock_provider "azapi" {}
# random is real: it is offline anyway, and azurerm validates the generated password's complexity at apply.

override_data {
  target = data.azapi_resource.desktop
  values = {
    output = { object_id = "33333333-3333-3333-3333-333333333333" }
  }
}

variables {
  resource_group_name = "rg-stamp-test"
  location            = "eastus"
  vm_name             = "stamp-sh-0" # the module has no default any more: the root passes data/avd.json session_host.vm_name

  # Connect access and encryption at host (the root passes them; the module has no default for the last).
  subscription_id                 = "00000000-0000-0000-0000-000000000000"
  desktop_user_object_id          = "77777777-7777-7777-7777-777777777777"
  desktop_user_upn                = "operator@example.onmicrosoft.com"
  avd_service_principal_object_id = "99999999-9999-9999-9999-999999999999"
  encryption_at_host_enabled      = true
  agent_registration_needed       = true
}

run "avd_plans_with_defaults" {
  command = plan

  module {
    source = "./modules/avd"
  }

  assert {
    condition     = output.host_pool_name == "stamp-hp"
    error_message = "default host pool name should be stamp-hp"
  }

  # Host pool: Personal, Direct, Start VM on Connect, RDP properties from data (SSO on, redirections off).
  assert {
    condition     = azurerm_virtual_desktop_host_pool.this.type == "Personal" && azurerm_virtual_desktop_host_pool.this.personal_desktop_assignment_type == "Direct"
    error_message = "the host pool must be Personal with Direct assignment"
  }

  assert {
    condition     = azurerm_virtual_desktop_host_pool.this.start_vm_on_connect == true
    error_message = "Start VM on Connect must be on"
  }

  assert {
    condition     = azurerm_virtual_desktop_host_pool.this.custom_rdp_properties == "enablerdsaadauth:i:1;audiocapturemode:i:0;audiomode:i:0;camerastoredirect:s:;devicestoredirect:s:;drivestoredirect:s:;redirectclipboard:i:0;redirectcomports:i:0;redirectlocation:i:0;redirectprinters:i:0;redirectsmartcards:i:0;redirectwebauthn:i:1;usbdevicestoredirect:s:;"
    error_message = "RDP properties must be exactly the data list: SSO on; every device redirection Learn gives a value for named, off except security keys (WebAuthn) and sound"
  }

  # NSG: no inbound allow rule (no rule at all).
  assert {
    condition     = length([for r in azurerm_network_security_group.session_hosts.security_rule : r if r.direction == "Inbound" && r.access == "Allow"]) == 0
    error_message = "the NSG must have no inbound allow rule"
  }

  # Trusted Launch: secure boot and vTPM on.
  assert {
    condition     = azurerm_windows_virtual_machine.session_host.secure_boot_enabled == true && azurerm_windows_virtual_machine.session_host.vtpm_enabled == true
    error_message = "the session host must be Trusted Launch (secure boot and vTPM on)"
  }

  # No public IP on the VM's only NIC.
  assert {
    condition     = length(azurerm_network_interface.session_host.ip_configuration) == 1 && azurerm_network_interface.session_host.ip_configuration[0].public_ip_address_id == null
    error_message = "the session host NIC must have no public IP"
  }

  # Image and size from inputs.
  assert {
    condition     = azurerm_windows_virtual_machine.session_host.size == "Standard_D4as_v5" && azurerm_windows_virtual_machine.session_host.source_image_reference[0].sku == "win11-24h2-ent"
    error_message = "size and image must come from the inputs"
  }

  # The registration token is sensitive; the admin password is sensitive.
  assert {
    condition     = issensitive(azurerm_virtual_desktop_host_pool_registration_info.this[0].token)
    error_message = "the registration token must be sensitive"
  }

  assert {
    condition     = issensitive(random_password.admin.result) && issensitive(azurerm_windows_virtual_machine.session_host.admin_password)
    error_message = "the admin password must be sensitive"
  }

  # The product default joins Entra with Intune enrolment.
  assert {
    condition     = length(azurerm_virtual_machine_extension.entra_join) == 1 && azurerm_virtual_machine_extension.entra_join[0].type == "AADLoginForWindows"
    error_message = "entra_join defaults to true and plans the AADLoginForWindows extension"
  }
}

run "avd_entra_join_false_plans_no_entra_extension" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    entra_join = false
  }

  assert {
    condition     = length(azurerm_virtual_machine_extension.entra_join) == 0 && output.entra_join_extension_count == 0
    error_message = "entra_join = false must plan no Entra-join extension"
  }
}

run "avd_applies_and_outputs_the_desktop_object_id" {
  command = apply

  module {
    source = "./modules/avd"
  }

  assert {
    condition     = output.desktop_object_id == "33333333-3333-3333-3333-333333333333"
    error_message = "the desktop object id output must be the desktop's objectId"
  }

  # No output is sensitive-valued (checked after apply, when every output is known).
  assert {
    condition = alltrue([
      !issensitive(output.host_pool_name), !issensitive(output.host_pool_id), !issensitive(output.desktop_object_id),
      !issensitive(output.workspace_id), !issensitive(output.resource_group_name), !issensitive(output.session_host_vm_id),
      !issensitive(output.session_host_name), !issensitive(output.entra_join_extension_count), !issensitive(output.log_analytics_workspace_id)
    ])
    error_message = "no output may carry a sensitive value"
  }

  assert {
    condition     = output.host_pool_id == azurerm_virtual_desktop_host_pool.this.id
    error_message = "host_pool_id must be the host pool's id"
  }
}

run "avd_uses_an_existing_resource_group_when_asked" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    create_resource_group = false
  }

  assert {
    condition     = length(azurerm_resource_group.this) == 0
    error_message = "create_resource_group = false must plan no resource group"
  }
}

run "avd_refuses_a_region_not_on_the_list" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    location = "brazilsouth"
  }

  expect_failures = [var.location]
}

run "avd_refuses_a_size_not_on_the_list" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    vm_size = "Standard_B2s"
  }

  expect_failures = [var.vm_size]
}

run "avd_refuses_an_image_not_on_the_list" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    image = {
      publisher = "MicrosoftWindowsServer"
      offer     = "WindowsServer"
      sku       = "2022-datacenter-g2"
    }
  }

  expect_failures = [var.image]
}

# Connect access (A2, A3): the three role assignments by role, principal and scope, and the user's assignment to the
# session host. Applied with mocks, so every id is known.
run "avd_connect_access_roles_and_assignment" {
  command = apply

  module {
    source = "./modules/avd"
  }

  assert {
    condition = (
      azurerm_role_assignment.desktop_user_application_group[0].role_definition_id == "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/1d18fff3-a72a-46b5-b4a9-0b38a3cd7e63" &&
      azurerm_role_assignment.desktop_user_application_group[0].principal_id == "77777777-7777-7777-7777-777777777777" &&
      azurerm_role_assignment.desktop_user_application_group[0].scope == azurerm_virtual_desktop_application_group.desktop.id
    )
    error_message = "Desktop Virtualization User must go to the desktop user on the application group"
  }

  assert {
    condition = (
      azurerm_role_assignment.desktop_user_vm_login[0].role_definition_id == "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/fb879df8-f326-4884-b1cf-06f3ad86be52" &&
      azurerm_role_assignment.desktop_user_vm_login[0].principal_id == "77777777-7777-7777-7777-777777777777" &&
      azurerm_role_assignment.desktop_user_vm_login[0].scope == azurerm_windows_virtual_machine.session_host.id
    )
    error_message = "Virtual Machine User Login must go to the desktop user on the VM"
  }

  assert {
    condition = (
      azurerm_role_assignment.avd_power_on[0].role_definition_id == "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/489581de-a3bd-480d-9518-53dea7416b33" &&
      azurerm_role_assignment.avd_power_on[0].principal_id == "99999999-9999-9999-9999-999999999999" &&
      azurerm_role_assignment.avd_power_on[0].scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test"
    )
    error_message = "Desktop Virtualization Power On Contributor must go to the Azure Virtual Desktop service principal on the resource group"
  }

  # No role above the resource group (twin: a role at subscription scope).
  assert {
    condition = alltrue([
      for s in [azurerm_role_assignment.desktop_user_application_group[0].scope, azurerm_role_assignment.desktop_user_vm_login[0].scope, azurerm_role_assignment.avd_power_on[0].scope] :
      startswith(lower(s), "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/rg-stamp-test")
    ])
    error_message = "every role assignment must be scoped to the resource group or below it, never the subscription"
  }

  assert {
    condition = (
      azapi_resource_action.assign_desktop_user[0].method == "PATCH" &&
      azapi_resource_action.assign_desktop_user[0].type == "Microsoft.DesktopVirtualization/hostPools/sessionHosts@2024-04-03" &&
      azapi_resource_action.assign_desktop_user[0].resource_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-stamp-test/providers/Microsoft.DesktopVirtualization/hostPools/stamp-hp/sessionHosts/stamp-sh-0" &&
      azapi_resource_action.assign_desktop_user[0].body.properties.assignedUser == "operator@example.onmicrosoft.com"
    )
    error_message = "the desktop user must be assigned to the session host by one PATCH of properties.assignedUser"
  }

  assert {
    condition     = azapi_resource_action.assign_desktop_user[0].query_parameters == null
    error_message = "the assignment must send no query parameter unless the desktop changes hands"
  }

  assert {
    condition     = azurerm_windows_virtual_machine.session_host.encryption_at_host_enabled == true
    error_message = "encryption at host must be what the input says (true here)"
  }
}

run "avd_a_desktop_that_changes_hands_sends_force" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    desktop_user_takeover = true
  }

  assert {
    condition     = azapi_resource_action.assign_desktop_user[0].query_parameters["force"] == tolist(["true"])
    error_message = "desktop_user_takeover = true must send force=true: Azure refuses another user without it"
  }
}

run "avd_encryption_at_host_false_is_sent_as_false" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    encryption_at_host_enabled = false
  }

  assert {
    condition     = azurerm_windows_virtual_machine.session_host.encryption_at_host_enabled == false
    error_message = "encryption at host must be what the input says (false here)"
  }
}

# A4: with connect_access false (the rehearsal) there is no role assignment and no user assignment.
run "avd_connect_access_false_makes_no_assignment" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    connect_access                  = false
    desktop_user_object_id          = ""
    desktop_user_upn                = ""
    avd_service_principal_object_id = ""
  }

  assert {
    condition     = length(azurerm_role_assignment.desktop_user_application_group) + length(azurerm_role_assignment.desktop_user_vm_login) + length(azurerm_role_assignment.avd_power_on) + length(azapi_resource_action.assign_desktop_user) == 0
    error_message = "connect_access = false must plan no role assignment and no user assignment"
  }
}

run "avd_refuses_a_guest_as_the_desktop_user" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    desktop_user_upn = "someone_example.org#EXT#@example.onmicrosoft.com"
  }

  expect_failures = [var.desktop_user_upn]
}

run "avd_refuses_connect_access_without_a_user" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    desktop_user_object_id = ""
  }

  expect_failures = [var.desktop_user_object_id]
}

# N2: a VM rebuilt under the same name keeps its ARM id and gets a new unique id (virtual_machine_id). The user's
# assignment is tied to the unique id, so it runs again; tied to the ARM id it would not. This run follows the apply
# above in the same state and replaces the VM: the mock gives it the same ARM id (same name) and a new unique id.
run "avd_a_vm_rebuilt_under_the_same_name_gets_its_user_again" {
  command = apply

  module {
    source = "./modules/avd"
  }

  plan_options {
    replace = [azurerm_windows_virtual_machine.session_host]
  }

  assert {
    condition     = azurerm_windows_virtual_machine.session_host.id == run.avd_connect_access_roles_and_assignment.session_host_vm_id
    error_message = "the rebuilt VM must have the same ARM id (same name) for this run to prove anything"
  }

  assert {
    condition     = output.desktop_user_assignment_id != run.avd_connect_access_roles_and_assignment.desktop_user_assignment_id
    error_message = "a VM rebuilt under the same name must get its user assigned again (the action is tied to the VM's unique id)"
  }
}

# And with nothing rebuilt, the user is not assigned again: the action runs once.
run "avd_the_user_assignment_runs_once" {
  command = apply

  module {
    source = "./modules/avd"
  }

  assert {
    condition     = output.desktop_user_assignment_id == run.avd_a_vm_rebuilt_under_the_same_name_gets_its_user_again.desktop_user_assignment_id
    error_message = "an apply with nothing changed must not assign the user again"
  }
}

# The agent is set up once per virtual machine. The desktop of the runs above is there: a plan that needs no token removes
# the one that was made and leaves the run command alone, with the token it ran with.
run "avd_a_desktop_that_is_there_gets_no_new_token_and_no_agent_run" {
  command = apply

  module {
    source = "./modules/avd"
  }

  variables {
    agent_registration_needed = false
  }

  assert {
    condition     = length(azurerm_virtual_desktop_host_pool_registration_info.this) == 0
    error_message = "no registration token may exist once the desktop has registered"
  }

  assert {
    condition     = output.agent_run_id == run.avd_the_user_assignment_runs_once.agent_run_id && output.agent_run_token_sha256 == run.avd_the_user_assignment_runs_once.agent_run_token_sha256
    error_message = "the agent's run command must not be sent a changed token (it would install the agent again)"
  }
}

# A new token by itself (a plan asked for one) does not run the agent again either.
run "avd_a_new_token_alone_does_not_run_the_agent_again" {
  command = apply

  module {
    source = "./modules/avd"
  }

  assert {
    condition     = length(azurerm_virtual_desktop_host_pool_registration_info.this) == 1
    error_message = "the token was asked for"
  }

  assert {
    condition     = output.agent_run_token_sha256 == run.avd_the_user_assignment_runs_once.agent_run_token_sha256
    error_message = "a new token must not reach the run command of a desktop that is there"
  }
}

# A virtual machine that is rebuilt gets a new run, with the new token.
run "avd_a_rebuilt_vm_runs_the_agent_with_the_new_token" {
  command = apply

  module {
    source = "./modules/avd"
  }

  plan_options {
    replace = [azurerm_windows_virtual_machine.session_host]
  }

  assert {
    condition     = output.agent_run_id != run.avd_the_user_assignment_runs_once.agent_run_id
    error_message = "a rebuilt virtual machine must run the agent's setup"
  }

  assert {
    condition     = output.agent_run_token_sha256 == sha256(azurerm_virtual_desktop_host_pool_registration_info.this[0].token)
    error_message = "the new run must use the token of this plan"
  }
}
