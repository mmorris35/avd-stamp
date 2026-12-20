# Root composition. Each module is a stub until its own job lands:
# identity (J3), state (J2), ca (J4), avd (J5), intune (J6).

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

module "ca" {
  source = "./modules/ca"

  emergency_group_id   = var.emergency_group_id
  stamp_admin_group_id = var.stamp_admin_group_id
  report_only          = true
}

module "avd" {
  source = "./modules/avd"

  resource_group_name  = var.resource_group_name
  location             = var.location
  stamp_admin_group_id = var.stamp_admin_group_id
}

module "intune" {
  source = "./modules/intune"

  assignment_group_id = var.stamp_admin_group_id
}
