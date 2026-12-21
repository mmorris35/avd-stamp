# Root composition. Each module is a stub until its own job lands:
# identity (J3), state (J2), authstrength and ca (J4), avd (J5), intune (J6).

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
}

module "avd" {
  source = "./modules/avd"

  resource_group_name = var.resource_group_name
  location            = var.location
}

module "intune" {
  source = "./modules/intune"

  assignment_group_id = var.stamp_admin_group_id
}
