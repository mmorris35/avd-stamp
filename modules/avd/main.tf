terraform {
  required_version = "~> 1.15.0"
}

# Stub: no resources. Records the host pool inputs for plan and validate.
resource "terraform_data" "host_pool" {
  input = {
    resource_group_name  = var.resource_group_name
    location             = var.location
    stamp_admin_group_id = var.stamp_admin_group_id
    host_pool_name       = var.host_pool_name
    vm_size              = var.vm_size
    start_vm_on_connect  = var.start_vm_on_connect
  }
}
