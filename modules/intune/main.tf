terraform {
  required_version = "~> 1.15.0"
}

# Stub: no resources. Records the Intune inputs for plan and validate.
resource "terraform_data" "policies" {
  input = {
    assignment_group_id    = var.assignment_group_id
    compliance_policy_name = var.compliance_policy_name
    installer_sha256       = var.installer_sha256
  }
}
