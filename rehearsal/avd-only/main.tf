# Deploys ONLY the AVD module into one dedicated rehearsal resource group. Nothing in Entra, Intune or
# Conditional Access is touched: entra_join is the literal false, there are no role assignments and no user
# assignment to the application group.
module "avd" {
  source = "../../modules/avd"

  resource_group_name   = var.resource_group_name
  create_resource_group = true
  location              = var.location
  vm_size               = var.vm_size

  entra_join = false

  # Every resource carries the rehearsal tag with the group's name, so Stop-Rehearsal can list leftovers by tag.
  tags = {
    (local.avd.rehearsal.tag_key) = var.resource_group_name
  }
}
