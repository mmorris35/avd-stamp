# Azure Virtual Desktop module (design v1k sections 1 and 5): one personal host pool with Direct assignment and
# Start VM on Connect, a desktop application group and workspace, one Trusted Launch session host with no
# public IP behind an NSG with no inbound allow rule, the AVD agent registered by run command, and a minimal
# Log Analytics workspace. Entra join plus Intune enrolment sit behind var.entra_join.
#
# Provider pages read on 2026-12-20 (hashicorp/azurerm 5.16.0 website/docs/r/*.html.markdown):
# resource_group, virtual_network, subnet, network_security_group, subnet_network_security_group_association,
# network_interface, windows_virtual_machine (secure_boot_enabled, vtpm_enabled, license_type, identity),
# virtual_machine_extension, virtual_machine_run_command (source.script, parameter, protected_parameter),
# virtual_desktop_host_pool (type, personal_desktop_assignment_type, load_balancer_type, start_vm_on_connect,
# custom_rdp_properties), virtual_desktop_host_pool_registration_info (token is sensitive),
# virtual_desktop_application_group, virtual_desktop_workspace, virtual_desktop_workspace_application_group_association,
# log_analytics_workspace. azure/azapi 2.14.0 docs/data-sources/resource.md (response_export_values, output).
# hashicorp/random 3.9.1 random_password (result is sensitive).

locals {
  avd   = jsondecode(file("${path.module}/../../data/avd.json"))
  built = local.avd.built

  # What a caller may name itself; not named, it is the value in data.
  vm_size = coalesce(var.vm_size, local.built.vm.size)
  image   = var.image == null ? local.built.vm.image : var.image

  resource_group_name = var.create_resource_group ? azurerm_resource_group.this[0].name : data.azurerm_resource_group.existing[0].name
  location            = var.location

  # Connect access (role assignments and the desktop's user). The three role ids come from the one list the stamp
  # identity's role-assignment condition allows (data/identity-permissions.json constrained_roles), by name.
  constrained_roles = { for r in jsondecode(file("${path.module}/../../data/identity-permissions.json")).constrained_roles : r.name => r.id }
  # A role definition id as Azure returns it: under the subscription.
  role_definition_prefix = "/subscriptions/${var.subscription_id}/providers/Microsoft.Authorization/roleDefinitions"

  # The host pool RDP properties string: the data list, then every device redirection data says to send (name:type:value),
  # joined with ";" and terminated by ";", never literals here. An entry with send false is one Learn gives no value for.
  custom_rdp_properties = "${join(";", concat(local.avd.rdp_properties.values, [for p in local.avd.rdp_properties.device_redirection : "${p.name}:${p.type}:${p.value}" if p.send]))};"
}

resource "azurerm_resource_group" "this" {
  count = var.create_resource_group ? 1 : 0

  name     = var.resource_group_name
  location = local.location
  tags     = var.tags
}

data "azurerm_resource_group" "existing" {
  count = var.create_resource_group ? 0 : 1

  name = var.resource_group_name
}

# Network: one vnet, one subnet, an NSG with NO inbound allow rule. AVD uses a reverse connection over
# outbound 443, so nothing listens for inbound traffic and the VM has no public IP.
resource "azurerm_virtual_network" "this" {
  name                = "${var.host_pool_name}-vnet"
  location            = local.location
  resource_group_name = local.resource_group_name
  address_space       = local.built.network.address_space
  tags                = var.tags
}

resource "azurerm_subnet" "session_hosts" {
  name                 = "session-hosts"
  resource_group_name  = local.resource_group_name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = [local.built.network.subnet_prefix]
  # Always sent, never left to the provider or the API version: see data/avd.json built.network.
  default_outbound_access_enabled = local.built.network.default_outbound_access
}

resource "azurerm_network_security_group" "session_hosts" {
  name                = "${var.host_pool_name}-nsg"
  location            = local.location
  resource_group_name = local.resource_group_name
  security_rule       = local.built.network.inbound_rules # empty: no inbound allow rule
  tags                = var.tags
}

resource "azurerm_subnet_network_security_group_association" "session_hosts" {
  subnet_id                 = azurerm_subnet.session_hosts.id
  network_security_group_id = azurerm_network_security_group.session_hosts.id
}

resource "azurerm_log_analytics_workspace" "this" {
  name                = var.log_analytics_workspace_name
  location            = local.location
  resource_group_name = local.resource_group_name
  sku                 = local.built.logs.sku
  retention_in_days   = local.built.logs.retention_days
  tags                = var.tags
}

# Host pool: Personal, Direct assignment, Start VM on Connect, RDP properties from data (SSO on; drive,
# clipboard and printer redirection off).
resource "azurerm_virtual_desktop_host_pool" "this" {
  name                = var.host_pool_name
  location            = local.location
  resource_group_name = local.resource_group_name

  type                             = local.built.host_pool.type
  personal_desktop_assignment_type = local.built.host_pool.assignment_type
  load_balancer_type               = local.built.host_pool.load_balancer_type
  start_vm_on_connect              = local.built.host_pool.start_vm_on_connect
  custom_rdp_properties            = local.custom_rdp_properties
  friendly_name                    = var.host_pool_name
  tags                             = var.tags
}

# The registration token is sensitive in the provider schema and is never an output. The expiry is taken
# once at the first plan; later plans ignore it, so the token is not re-issued on every run.
# Made only when the plan asks for it (var.agent_registration_needed): a desktop that has registered needs no new token when
# the first one has run out (lib/AgentRegistration.ps1).
resource "azurerm_virtual_desktop_host_pool_registration_info" "this" {
  count = var.agent_registration_needed ? 1 : 0

  hostpool_id     = azurerm_virtual_desktop_host_pool.this.id
  expiration_date = timeadd(plantimestamp(), "${local.avd.agent.registration_token_hours}h")

  lifecycle {
    ignore_changes = [expiration_date]
  }
}

resource "azurerm_virtual_desktop_application_group" "desktop" {
  name                = var.application_group_name
  location            = local.location
  resource_group_name = local.resource_group_name

  type                         = "Desktop"
  host_pool_id                 = azurerm_virtual_desktop_host_pool.this.id
  friendly_name                = var.application_group_name
  default_desktop_display_name = "Desktop"
  tags                         = var.tags
}

resource "azurerm_virtual_desktop_workspace" "this" {
  name                = var.workspace_name
  location            = local.location
  resource_group_name = local.resource_group_name
  friendly_name       = var.workspace_name
  tags                = var.tags
}

resource "azurerm_virtual_desktop_workspace_application_group_association" "desktop" {
  workspace_id         = azurerm_virtual_desktop_workspace.this.id
  application_group_id = azurerm_virtual_desktop_application_group.desktop.id
}

# The default desktop of a Desktop application group is created by the service; its objectId is the
# resourceid of the ms-avd:connect link (design v1k section 12). Read after the group exists.
data "azapi_resource" "desktop" {
  type      = local.avd.desktop.arm_type
  name      = local.avd.desktop.name
  parent_id = azurerm_virtual_desktop_application_group.desktop.id

  response_export_values = {
    object_id = "properties.objectId"
  }
}

# Session host: Trusted Launch (secure boot and vTPM), no public IP, image and size from inputs checked
# against data. The local administrator password comes from random_password: sensitive, never an output.
resource "random_password" "admin" {
  length           = local.built.vm.admin_password.length
  special          = true
  override_special = local.built.vm.admin_password.special_characters
  min_lower        = local.built.vm.admin_password.min_lower
  min_upper        = local.built.vm.admin_password.min_upper
  min_numeric      = local.built.vm.admin_password.min_numeric
  min_special      = local.built.vm.admin_password.min_special
}

resource "azurerm_network_interface" "session_host" {
  name                = "${var.vm_name}-nic"
  location            = local.location
  resource_group_name = local.resource_group_name
  tags                = var.tags

  ip_configuration {
    name                          = "primary"
    subnet_id                     = azurerm_subnet.session_hosts.id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_windows_virtual_machine" "session_host" {
  name                = var.vm_name
  location            = local.location
  resource_group_name = local.resource_group_name
  size                = local.vm_size
  admin_username      = local.built.vm.admin_username
  admin_password      = random_password.admin.result
  license_type        = local.built.vm.license_type
  tags                = var.tags

  network_interface_ids = [azurerm_network_interface.session_host.id]

  secure_boot_enabled = local.built.vm.secure_boot
  vtpm_enabled        = local.built.vm.vtpm

  # Encryption at host: the wrapper decides (true only when the subscription feature is registered, or the VM already
  # has it); never a literal here.
  encryption_at_host_enabled = var.encryption_at_host_enabled

  # A system-assigned identity is required by the Entra-join extension; it is harmless without it.
  identity {
    type = "SystemAssigned"
  }

  os_disk {
    caching              = local.built.vm.os_disk.caching
    storage_account_type = local.built.vm.os_disk.storage_account_type
  }

  source_image_reference {
    publisher = local.image.publisher
    offer     = local.image.offer
    sku       = local.image.sku
    version   = local.built.vm.image_version
  }

  depends_on = [azurerm_subnet_network_security_group_association.session_hosts]
}

# Entra join plus Intune enrolment: the product path. Absent when entra_join is false (no device object).
resource "azurerm_virtual_machine_extension" "entra_join" {
  count = var.entra_join ? 1 : 0

  name                       = local.avd.entra_join.type
  virtual_machine_id         = azurerm_windows_virtual_machine.session_host.id
  publisher                  = local.avd.entra_join.publisher
  type                       = local.avd.entra_join.type
  type_handler_version       = local.avd.entra_join.type_handler_version
  auto_upgrade_minor_version = local.avd.entra_join.auto_upgrade_minor_version
  settings                   = jsonencode({ mdmId = local.avd.entra_join.mdm_id })
  tags                       = var.tags
}

# AVD agent registration by run command (design v1k section 1, gaps). The token travels as a protected
# parameter; the download links come from data, so the script holds no URL of its own.
resource "azurerm_virtual_machine_run_command" "register_session_host" {
  name               = "register-session-host"
  location           = local.location
  virtual_machine_id = azurerm_windows_virtual_machine.session_host.id
  tags               = var.tags

  source {
    script = file("${path.module}/scripts/Register-SessionHost.ps1")
  }

  parameter {
    name  = "AgentUrl"
    value = local.avd.agent.agent_url
  }

  parameter {
    name  = "BootloaderUrl"
    value = local.avd.agent.bootloader_url
  }

  parameter {
    name  = "SignerOrganization"
    value = local.avd.agent.signer_organization
  }

  protected_parameter {
    name  = "RegistrationToken"
    value = try(azurerm_virtual_desktop_host_pool_registration_info.this[0].token, "none") # "none" is never sent: without a token the wrapper plans no run
  }

  depends_on = [azurerm_virtual_machine_extension.entra_join]

  # The agent is set up once per virtual machine: a token, a script or a tag that changes later never runs it again on a
  # desktop that works (the provider sends any change as the whole run command). A virtual machine that is replaced gives a new virtual_machine_id; one rebuilt under the same name gives a
  # new unique id (the terraform_data the user's assignment follows too).
  lifecycle {
    ignore_changes       = [protected_parameter, parameter, source, tags]
    replace_triggered_by = [terraform_data.session_host_unique_id]
  }
}

# Connect access. Three role assignments, none above the resource group (Learn, start-virtual-machine-connect: a scope
# below the subscription works when it contains the host pool and the session host).
resource "azurerm_role_assignment" "desktop_user_application_group" {
  count = var.connect_access ? 1 : 0

  scope              = azurerm_virtual_desktop_application_group.desktop.id
  role_definition_id = "${local.role_definition_prefix}/${local.constrained_roles[local.avd.connect_access.roles.application_group]}"
  principal_id       = var.desktop_user_object_id
  principal_type     = "User"
}

resource "azurerm_role_assignment" "desktop_user_vm_login" {
  count = var.connect_access ? 1 : 0

  scope              = azurerm_windows_virtual_machine.session_host.id
  role_definition_id = "${local.role_definition_prefix}/${local.constrained_roles[local.avd.connect_access.roles.virtual_machine]}"
  principal_id       = var.desktop_user_object_id
  principal_type     = "User"
}

resource "azurerm_role_assignment" "avd_power_on" {
  count = var.connect_access ? 1 : 0

  scope              = "/subscriptions/${var.subscription_id}/resourceGroups/${local.resource_group_name}"
  role_definition_id = "${local.role_definition_prefix}/${local.constrained_roles[local.avd.connect_access.roles.resource_group]}"
  principal_id       = var.avd_service_principal_object_id
  principal_type     = "ServicePrincipal"
}

# The desktop's user. A directly assigned personal pool shows "No resources available" until a user is assigned to the
# session host (Learn, configure-host-pool-personal-desktop-assignment-type). sessionHosts has no PUT, so this is one
# PATCH (REST session-hosts/update), sent once, after the agent has registered the host: the host appears some time
# after the run command returns, so a not-found answer is retried until the data timeout. The force parameter is sent only
# for a desktop that changes hands (var.desktop_user_takeover, decided and guarded by the wrapper, lib/DesktopUser.ps1). The action is tied to the VM's unique id, which changes when the VM
# is rebuilt under the same name (its ARM id does not), so a rebuilt VM gets its user again. The unique id is kept in
# state by terraform_data: it is replaced when a plan replaces the VM, and also when a VM that was rebuilt outside
# Terraform is read again with another unique id (a change replace_triggered_by on the VM itself would not see, because
# a refresh is not a planned change).
resource "terraform_data" "session_host_unique_id" {
  triggers_replace = azurerm_windows_virtual_machine.session_host.virtual_machine_id
}

resource "azapi_resource_action" "assign_desktop_user" {
  count = var.connect_access ? 1 : 0

  type        = local.avd.connect_access.session_host.arm_type
  resource_id = "${azurerm_virtual_desktop_host_pool.this.id}/sessionHosts/${azurerm_windows_virtual_machine.session_host.name}"
  method      = "PATCH"
  when        = "apply"

  query_parameters = var.desktop_user_takeover ? { force = ["true"] } : null

  body = {
    properties = {
      assignedUser = var.desktop_user_upn
    }
  }

  retry = {
    error_message_regex  = local.avd.connect_access.session_host.retry_error_message_regex
    interval_seconds     = local.avd.connect_access.session_host.retry_interval_seconds
    max_interval_seconds = local.avd.connect_access.session_host.retry_max_interval_seconds
  }

  timeouts {
    create = local.avd.connect_access.session_host.timeout
  }

  depends_on = [azurerm_virtual_machine_run_command.register_session_host]

  lifecycle {
    replace_triggered_by = [terraform_data.session_host_unique_id]
  }
}
