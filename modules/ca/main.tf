terraform {
  required_version = "~> 1.15.0"
}

# Stub: no resources. Records the policy set inputs for plan and validate.
resource "terraform_data" "policy_set" {
  input = {
    emergency_group_id   = var.emergency_group_id
    stamp_admin_group_id = var.stamp_admin_group_id
    report_only          = var.report_only
    policy_prefix        = var.policy_prefix
  }
}
