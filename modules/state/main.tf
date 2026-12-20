terraform {
  required_version = "~> 1.15.0"
}

# Stub: records the intended backend settings so plan and validate have
# something to evaluate. No Azure resource is created here.
resource "terraform_data" "backend_settings" {
  input = {
    resource_group_name = var.resource_group_name
    location            = var.location
    container_name      = var.container_name
    key                 = var.state_key
  }
}
