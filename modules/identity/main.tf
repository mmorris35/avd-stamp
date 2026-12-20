terraform {
  required_version = "~> 1.15.0"
}

# Stub: no resources. Records the identity fence inputs for plan and validate.
resource "terraform_data" "identity_fence" {
  input = {
    client_id            = var.client_id
    stamp_admin_group_id = var.stamp_admin_group_id
    profile              = var.profile
    allowed_ip_ranges    = var.allowed_ip_ranges
  }
}
