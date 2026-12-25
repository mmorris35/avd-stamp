# Root composition: state (J2), identity (J3), authstrength and ca (J4), avd (J5), intune and tenant-singletons (J6),
# the enforce wiring (J7).

locals {
  gates = jsondecode(file("${path.module}/data/gates.json"))
}

module "state" {
  source = "./modules/state"

  resource_group_name = var.resource_group_name
  location            = var.location
}

module "identity" {
  source = "./modules/identity"

  client_id            = var.client_id
  stamp_admin_group_id = var.stamp_admin_group_id
  profile              = var.profile
}

module "authstrength" {
  source = "./modules/authstrength"

  allow_device_based_push = var.allow_device_based_push
}

module "ca" {
  source = "./modules/ca"

  emergency_group_id                = var.emergency_group_id
  stamp_admin_group_id              = var.stamp_admin_group_id
  authentication_strength_policy_id = module.authstrength.policy_id
  vm_device_ids                     = var.vm_device_ids
  operator_user_object_id           = var.operator_user_object_id
  terms_of_use_id                   = var.terms_of_use_id
  enforced                          = var.ca_enforced
}

# The resource group is bootstrap's (data/bootstrap.json stamp_resource_group): the stamp identity's roles are scoped to it,
# so it exists before the first plan and stays after undo. The tag is what readback, enforce and verify-clean list by.
module "avd" {
  source = "./modules/avd"

  resource_group_name   = var.resource_group_name
  create_resource_group = false
  location              = var.location
  vm_size               = var.vm_size
  vm_name               = jsondecode(file("${path.module}/data/avd.json")).session_host.vm_name

  # What a connection needs: the desktop's user and the Azure Virtual Desktop service principal, found by stamp bootstrap.
  subscription_id                 = var.subscription_id
  desktop_user_object_id          = var.desktop_user_object_id
  desktop_user_upn                = var.desktop_user_upn
  avd_service_principal_object_id = var.avd_service_principal_object_id
  # Set by the wrapper on every plan and apply (lib/DesktopUser.ps1): true once the desktop has changed hands.
  desktop_user_takeover = var.desktop_user_takeover

  # Set by the wrapper on every plan and apply (lib/EncryptionAtHost.ps1): true only when the subscription feature is
  # registered or the VM already has it.
  encryption_at_host_enabled = var.encryption_at_host_enabled

  # Set by the wrapper too (lib/AgentRegistration.ps1): false when the desktop's agent has registered and its token has run out.
  agent_registration_needed = var.agent_registration_needed

  tags = { (local.gates.verify_clean.tag_key) = var.resource_group_name }
}

module "intune" {
  source = "./modules/intune"

  assignment_group_id = var.device_group_id
  compliance_values   = var.intune_compliance_values
  # Which compliance settings the profile leaves out is data (data/intune.json compliance.left_out).
  profile = var.profile
}

# The wrapper reads Security Defaults, records it in the state storage account and passes the recorded value as both
# inputs, so apply holds the value as it is (lib/Singletons.ps1). Without the wrapper the singleton is skipped and named.
# allow_change is set by enforce only (TF_VAR_allow_change); even then the module refuses to turn Security Defaults off
# unless the Conditional Access MFA policy (its id from the CA module) reads back enabled (review N1).
# Conditional Access state is Terraform's alone (review B1): module.ca holds every policy enabled or report-only from
# var.ca_enforced, which the wrapper passes on EVERY run from the stamp's current record. A -target on this module pulls
# module.ca in as a dependency (ca_mfa_policy_id), so the singletons stage carries the flag too. The same flag goes to
# the singletons module (review C1): while it is true and Security Defaults is held off, the MFA policy must read enabled.
module "tenant_singletons" {
  source = "./modules/tenant-singletons"

  security_defaults_current    = var.security_defaults_current
  security_defaults_is_enabled = var.security_defaults_is_enabled
  allow_change                 = var.allow_change
  ca_enforced                  = var.ca_enforced
  ca_mfa_policy_id             = module.ca.policy_ids[local.gates.enforce.ca_mfa_template]
}
