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
    condition     = azurerm_virtual_desktop_host_pool.this.custom_rdp_properties == "enablerdsaadauth:i:1;drivestoredirect:s:;redirectclipboard:i:0;redirectprinters:i:0;"
    error_message = "RDP properties must be exactly the data list: SSO on; drive, clipboard and printer redirection off"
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
    condition     = issensitive(azurerm_virtual_desktop_host_pool_registration_info.this.token)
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
