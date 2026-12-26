# Root inputs. Values come from a private -var-file; example.tfvars.json holds
# placeholders only. There is no client secret variable: the stamp identity
# authenticates with a certificate assertion through the OIDC path.

variable "tenant_id" {
  description = "Entra tenant id the stamp runs in."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.tenant_id))
    error_message = "tenant_id must be a lowercase GUID."
  }
}

variable "client_id" {
  description = "Application (client) id of the single-tenant stamp app registration."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.client_id))
    error_message = "client_id must be a lowercase GUID."
  }
}

variable "subscription_id" {
  description = "Azure subscription that holds the stamp's resource group."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.subscription_id))
    error_message = "subscription_id must be a lowercase GUID."
  }
}

variable "profile" {
  description = "Which profile is being stamped. The allowed profiles and their rules are data (data/profiles.json); the wrapper validates this value against that file, so there is no list or default here."
  type        = string
}

variable "emergency_group_id" {
  description = "Object id of the emergency-access (break-glass) group. Every Conditional Access policy excludes it; a plan with no emergency group is refused."
  type        = string

  validation {
    condition     = length(trimspace(var.emergency_group_id)) > 0
    error_message = "emergency_group_id must not be empty: no Conditional Access policy is planned without a break-glass exclusion."
  }
}

variable "stamp_admin_group_id" {
  description = "Object id of the group whose members operate the stamp."
  type        = string
}

variable "device_group_id" {
  description = "Object id of the group holding only the stamped session host device(s): the ONLY target the Intune policies are ever assigned to. Terraform makes them unassigned; the last step of stamp apply assigns them."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.device_group_id))
    error_message = "device_group_id must be a lowercase GUID: a group object id, never 'All' or an empty value."
  }
}

variable "intune_compliance_values" {
  description = "Optional overrides of the Windows compliance settings, keyed by Graph property name; every default and its Learn citation is in data/intune.json. An unknown key fails the plan by name. Typed any (an object) so a number and a string override keep their types."
  type        = any
  default     = {}

  validation {
    condition     = can(keys(var.intune_compliance_values))
    error_message = "intune_compliance_values must be an object keyed by Graph property name."
  }
}

variable "security_defaults_current" {
  description = "Set by the wrapper only (TF_VAR_security_defaults_current): Security Defaults isEnabled as read from Graph this run, after the prior record was written. null skips the singleton, named."
  type        = bool
  default     = null
}

variable "security_defaults_is_enabled" {
  description = "Set by the wrapper only (TF_VAR_security_defaults_is_enabled): the Security Defaults value to hold. stamp apply passes the recorded prior value; a value different from the current one is refused outside enforce."
  type        = bool
  default     = null
}

variable "allow_change" {
  description = "Set by enforce only (TF_VAR_allow_change): permit security_defaults_is_enabled to differ from security_defaults_current. Off for every other verb. Even when set, modules/tenant-singletons refuses to turn Security Defaults off unless the Conditional Access MFA policy reads back enabled (review N1)."
  type        = bool
  default     = false
}

variable "ca_enforced" {
  description = "Set by the wrapper only (TF_VAR_ca_enforced, from the stamp's current record): the Conditional Access state Terraform holds for every stamped policy. false (the default) is report-only; true is enabled. enforce turns it on after the gates and records it; undo turns it off; every stamp apply carries the recorded value, so Terraform is the only writer of CA state and a re-apply after enforce plans no change (review B1)."
  type        = bool
  default     = false
}

variable "vm_device_ids" {
  description = "Optional: Entra device id(s) of the stamped session host VM, excluded by the device-class block-all filter (design section 13). Empty is allowed at plan and apply (the policies are report-only, so the filter has no effect yet; the VM clause is then omitted from the rule); stamp enforce refuses unless the list is non-empty and equals the device id(s) Graph holds for the stamp's VM."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for v in var.vm_device_ids : can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", v))])
    error_message = "every vm_device_ids entry must be a device id GUID."
  }
}

variable "operator_user_object_id" {
  description = "Optional: the operator's user object id, excluded from the two device-class policies only (design section 13, listed in EXCEPTIONS). Empty means no exception."
  type        = string
  default     = ""
}

variable "terms_of_use_id" {
  description = "Optional: terms-of-use agreement id. Empty skips the terms-of-use policy template, and the read-back names the skip."
  type        = string
  default     = ""
}

variable "allow_device_based_push" {
  description = "Add deviceBasedPush (passwordless phone sign-in) to the custom authentication strength. Off by default (design section 11)."
  type        = bool
  default     = false
}

variable "vm_size" {
  description = "Size of the desktop's virtual machine; null (the default) takes data/avd.json built.vm.size. The module refuses one that is not on data's allowed list."
  type        = string
  default     = null
}

variable "location" {
  description = "Azure region for the stamp's resources."
  type        = string
  default     = "eastus"
}

variable "resource_group_name" {
  description = "Name of the resource group that holds every Azure resource the stamp creates."
  type        = string
}

variable "oidc_request_url" {
  description = "URL of the local assertion endpoint the providers call for a client assertion. Ephemeral: never written to a plan or state."
  type        = string
  ephemeral   = true
  sensitive   = true
}

variable "oidc_request_token" {
  description = "Per-run bearer token for the assertion endpoint, read by the wrapper from a per-run file. Ephemeral: never written to a plan or state."
  type        = string
  ephemeral   = true
  sensitive   = true
}

variable "desktop_user_object_id" {
  description = "Object id of the user the desktop belongs to (stamp bootstrap writes the signed-in operator's into the values file when the key is blank)."
  type        = string
}

variable "desktop_user_upn" {
  description = "User principal name of the user the desktop belongs to: the session host's assigned user and the name in the connect link."
  type        = string
}

variable "avd_service_principal_object_id" {
  description = "Object id of the Azure Virtual Desktop service principal in this tenant (stamp bootstrap finds it by the app id in data/avd.json)."
  type        = string
}

variable "encryption_at_host_enabled" {
  description = "Encryption at host on the session host. The wrapper passes it on every plan and apply (TF_VAR_encryption_at_host_enabled): true only when the subscription feature Microsoft.Compute/EncryptionAtHost is registered or the VM already has it. The default is for the runs that do not plan the VM (the enforce stages and destroy)."
  type        = bool
  default     = false
}

variable "agent_registration_needed" {
  description = "Whether the plan makes a registration token for the desktop's agent. The wrapper passes it on every plan and apply (TF_VAR_agent_registration_needed, lib/AgentRegistration.ps1). The default is for the runs that do not plan the desktop (the enforce stages and destroy)."
  type        = bool
  default     = false
}

variable "desktop_user_takeover" {
  description = "Whether the desktop's assignment is sent with force=true, because it changes hands. The wrapper passes it on every plan and apply (TF_VAR_desktop_user_takeover, lib/DesktopUser.ps1). The default is for the runs that do not plan the desktop (the enforce stages and destroy)."
  type        = bool
  default     = false
}
