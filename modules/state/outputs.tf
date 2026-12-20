output "backend_settings" {
  description = "Partial backend settings the wrapper passes at init (storage account name is added at run time)."
  value = {
    resource_group_name = var.resource_group_name
    location            = var.location
    container_name      = var.container_name
    key                 = var.state_key
  }
}
