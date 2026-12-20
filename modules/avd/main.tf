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
  avd = jsondecode(file("${path.module}/../../data/avd.json"))

  resource_group_name = var.create_resource_group ? azurerm_resource_group.this[0].name : data.azurerm_resource_group.existing[0].name
  location            = var.location

  # The host pool RDP properties string: the data list joined with ";" and terminated by ";", never literals here.
  custom_rdp_properties = "${join(";", local.avd.rdp_properties.values)};"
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
  address_space       = var.vnet_address_space
  tags                = var.tags
}

resource "azurerm_subnet" "session_hosts" {
  name                 = "session-hosts"
  resource_group_name  = local.resource_group_name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = [var.subnet_address_prefix]
}

resource "azurerm_network_security_group" "session_hosts" {
  name                = "${var.host_pool_name}-nsg"
  location            = local.location
  resource_group_name = local.resource_group_name
  security_rule       = []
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
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = var.tags
}

# Host pool: Personal, Direct assignment, Start VM on Connect, RDP properties from data (SSO on; drive,
# clipboard and printer redirection off).
resource "azurerm_virtual_desktop_host_pool" "this" {
  name                = var.host_pool_name
  location            = local.location
  resource_group_name = local.resource_group_name

  type                             = "Personal"
  personal_desktop_assignment_type = "Direct"
  load_balancer_type               = "Persistent"
  start_vm_on_connect              = true
  custom_rdp_properties            = local.custom_rdp_properties
  friendly_name                    = var.host_pool_name
  tags                             = var.tags
}

# The registration token is sensitive in the provider schema and is never an output. The expiry is taken
# once at the first plan; later plans ignore it, so the token is not re-issued on every run.
resource "azurerm_virtual_desktop_host_pool_registration_info" "this" {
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
  length           = 24
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
  min_lower        = 1
  min_upper        = 1
  min_numeric      = 1
  min_special      = 1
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
  size                = var.vm_size
  admin_username      = var.admin_username
  admin_password      = random_password.admin.result
  license_type        = "Windows_Client"
  tags                = var.tags

  network_interface_ids = [azurerm_network_interface.session_host.id]

  secure_boot_enabled = true
  vtpm_enabled        = true

  # A system-assigned identity is required by the Entra-join extension; it is harmless without it.
  identity {
    type = "SystemAssigned"
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
  }

  source_image_reference {
    publisher = var.image.publisher
    offer     = var.image.offer
    sku       = var.image.sku
    version   = "latest"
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
  auto_upgrade_minor_version = true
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
    value = azurerm_virtual_desktop_host_pool_registration_info.this.token
  }

  depends_on = [azurerm_virtual_machine_extension.entra_join]
}
