# Inputs of the AVD module. Every finite choice (regions, sizes, images, RDP properties, agent links, the
# Entra-join extension) is read from data/avd.json, never written here (rule 8).

variable "resource_group_name" {
  description = "Resource group that holds every AVD resource. Created when create_resource_group is true, otherwise it must already exist."
  type        = string

  validation {
    condition     = can(regex("^[-\\w._()]{1,90}$", var.resource_group_name)) && !endswith(var.resource_group_name, ".")
    error_message = "resource_group_name must be 1 to 90 characters of letters, digits, '-', '_', '.', '(' or ')', not ending in a period."
  }
}

variable "create_resource_group" {
  description = "Create the resource group (true) or use an existing one by name (false)."
  type        = bool
  default     = true
}

variable "location" {
  description = "Azure region. Refused by name unless it is on the AVD region list in data/avd.json."
  type        = string

  validation {
    condition     = contains(local.avd.regions.allowed, var.location)
    error_message = "location '${var.location}' is not on the AVD region list (data/avd.json regions.allowed)."
  }
}

variable "vm_size" {
  description = "Session host VM size. Refused by name unless it is on the allowed-size list in data/avd.json."
  type        = string
  default     = "Standard_D4as_v5"

  validation {
    condition     = contains(local.avd.vm_sizes.allowed, var.vm_size)
    error_message = "vm_size '${var.vm_size}' is not on the allowed-size list (data/avd.json vm_sizes.allowed)."
  }
}

variable "image" {
  description = "Marketplace image of the session host (publisher, offer, sku). Refused by name unless the triple is on the allowed-image list in data/avd.json."
  type = object({
    publisher = string
    offer     = string
    sku       = string
  })
  default = {
    publisher = "MicrosoftWindowsDesktop"
    offer     = "windows-11"
    sku       = "win11-24h2-ent"
  }

  validation {
    condition = anytrue([
      for i in local.avd.images.allowed : i.publisher == var.image.publisher && i.offer == var.image.offer && i.sku == var.image.sku
    ])
    error_message = "image '${var.image.publisher}:${var.image.offer}:${var.image.sku}' is not on the allowed-image list (data/avd.json images.allowed)."
  }
}

variable "entra_join" {
  description = "Join the session host to Entra ID and enrol it in Intune through the Entra-join extension named in data/avd.json (the product default). false creates no Entra device object and needs no licence; the rehearsal root sets it to the literal false."
  type        = bool
  default     = true
}

variable "connect_access" {
  description = "Give the desktop user and the Azure Virtual Desktop service what a connection needs: three role assignments and the user's assignment to the session host (the product default). false makes none of them; the rehearsal root sets it to the literal false, as it has no user."
  type        = bool
  default     = true
}

variable "subscription_id" {
  description = "Subscription the resource group is in: the first part of each role definition id. Required when connect_access is true."
  type        = string
  default     = ""

  validation {
    condition     = !var.connect_access || can(regex("^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$", var.subscription_id))
    error_message = "subscription_id must be a GUID when connect_access is true."
  }
}

variable "desktop_user_object_id" {
  description = "Object id of the user the desktop belongs to. Required when connect_access is true."
  type        = string
  default     = ""

  validation {
    condition     = !var.connect_access || can(regex("^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$", var.desktop_user_object_id))
    error_message = "desktop_user_object_id must be an object id (a GUID) when connect_access is true."
  }
}

variable "desktop_user_upn" {
  description = "User principal name of the user the desktop belongs to: the value of the session host's assignedUser. Required when connect_access is true. A guest (#EXT#) is refused."
  type        = string
  default     = ""

  validation {
    condition     = !var.connect_access || (can(regex("^[^@\\s]+@[^@\\s]+$", var.desktop_user_upn)) && !strcontains(upper(var.desktop_user_upn), "#EXT#"))
    error_message = "desktop_user_upn must be a member user's user principal name (not a guest's) when connect_access is true."
  }
}

variable "desktop_user_takeover" {
  description = "Whether the assignment carries force=true: Azure needs it when the session host has another user. Decided by the wrapper (lib/DesktopUser.ps1), which also makes sure that nobody has a session."
  type        = bool
  default     = false
}

variable "avd_service_principal_object_id" {
  description = "Object id of the Azure Virtual Desktop service principal in this tenant (bootstrap finds it by the app id in data/avd.json). Required when connect_access is true."
  type        = string
  default     = ""

  validation {
    condition     = !var.connect_access || can(regex("^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$", var.avd_service_principal_object_id))
    error_message = "avd_service_principal_object_id must be an object id (a GUID) when connect_access is true."
  }
}

variable "agent_registration_needed" {
  description = "Whether this plan makes a registration token for the desktop's agent: false when it has registered already and its token has run out. No default: the root passes what the wrapper decided; the rehearsal root passes the literal true."
  type        = bool
}

variable "encryption_at_host_enabled" {
  description = "Encryption at host on the session host. No default: the root passes what the wrapper decided (true only when the subscription feature Microsoft.Compute/EncryptionAtHost is registered, or the VM already has it); the rehearsal root passes the literal false."
  type        = bool
}

variable "host_pool_name" {
  description = "Name of the personal host pool."
  type        = string
  default     = "stamp-hp"
}

variable "workspace_name" {
  description = "Name of the AVD workspace."
  type        = string
  default     = "stamp-ws"
}

variable "application_group_name" {
  description = "Name of the desktop application group."
  type        = string
  default     = "stamp-dag"
}

variable "vm_name" {
  description = "Name of the session host VM and its computer name (15 characters or fewer). No default: the root passes data/avd.json session_host.vm_name, the one source the plan gate and verify-clean also read; the rehearsal passes its own."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9][A-Za-z0-9-]{0,13}[A-Za-z0-9]$", var.vm_name))
    error_message = "vm_name must be 2 to 15 letters, digits or hyphens, starting and ending with a letter or digit (a Windows computer name)."
  }
}

variable "admin_username" {
  description = "Local administrator user name of the session host. The password is generated by random_password and is never an output."
  type        = string
  default     = "stampadmin"
}

variable "vnet_address_space" {
  description = "Address space of the session host virtual network."
  type        = list(string)
  default     = ["10.60.0.0/16"]
}

variable "subnet_address_prefix" {
  description = "Address prefix of the session host subnet."
  type        = string
  default     = "10.60.1.0/24"
}

variable "log_analytics_workspace_name" {
  description = "Name of the minimal Log Analytics workspace."
  type        = string
  default     = "stamp-law"
}

variable "tags" {
  description = "Tags set on every resource the module creates."
  type        = map(string)
  default     = {}
}
