# Deploys ONLY the AVD module into one dedicated rehearsal resource group. Nothing in Entra, Intune or
# Conditional Access is touched: entra_join is the literal false, there are no role assignments and no user
# assignment to the application group. In existing-group mode (use_existing_group, fleet identity design v2
# section 6) the group already exists and is kept by Stop-Rehearsal; the module reads it instead of creating it.
module "avd" {
  source = "../../modules/avd"

  resource_group_name   = var.resource_group_name
  create_resource_group = !var.use_existing_group
  location              = var.location
  vm_size               = var.vm_size
  vm_name               = local.avd.rehearsal.vm_name

  entra_join = false

  # The rehearsal has no user and joins nothing: no role assignment, no user assignment, and encryption at host stays off.
  connect_access             = false
  encryption_at_host_enabled = false
  agent_registration_needed  = true

  # Every resource carries the rehearsal tag with the group's name, so Stop-Rehearsal can list leftovers by tag.
  tags = {
    (local.avd.rehearsal.tag_key) = var.resource_group_name
  }
}
