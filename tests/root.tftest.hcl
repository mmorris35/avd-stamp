# Offline plan of the root module. All four providers are mocked, so no
# tenant, Azure or Graph call is made.

mock_provider "azurerm" {}
mock_provider "azuread" {}
mock_provider "msgraph" {}
mock_provider "azapi" {}

# The emergency group is read, never managed: the mock returns two members (section 3.1 needs at least two).
override_data {
  target = module.ca.data.azuread_group.emergency
  values = {
    members = ["66666666-6666-6666-6666-666666666661", "66666666-6666-6666-6666-666666666662"]
  }
}

variables {
  tenant_id            = "00000000-0000-0000-0000-000000000000"
  client_id            = "00000000-0000-0000-0000-000000000000"
  subscription_id      = "00000000-0000-0000-0000-000000000000"
  profile              = "personal-research"
  emergency_group_id   = "11111111-1111-1111-1111-111111111111"
  stamp_admin_group_id = "22222222-2222-2222-2222-222222222222"
  vm_device_ids        = ["55555555-5555-5555-5555-555555555555"]
  location             = "eastus"
  resource_group_name  = "rg-stamp-test"
  oidc_request_url     = "http://127.0.0.1:0/assertion"
  oidc_request_token   = "test-token.example.invalid"
}

run "root_plans" {
  command = plan

  assert {
    condition     = module.ca.emergency_group_id == var.emergency_group_id
    error_message = "the CA module must carry the emergency group it was given"
  }

  assert {
    condition     = alltrue([for k, st in module.ca.policy_states : st == "enabledForReportingButNotEnforced"])
    error_message = "every stamped policy must be report-only"
  }

  assert {
    condition     = length(module.ca.skipped_templates) == 1 && contains(module.ca.skipped_templates, "terms-of-use")
    error_message = "with no terms-of-use id the terms-of-use template is skipped and named"
  }

  assert {
    condition     = module.identity.location_fence_enabled == false
    error_message = "no IP ranges were given, so no location fence is expected yet"
  }
}

run "customer_enclave_profile_plans" {
  command = plan

  variables {
    profile = "customer-enclave"
  }
}

run "empty_emergency_group_is_refused" {
  command = plan

  variables {
    emergency_group_id = ""
  }

  expect_failures = [var.emergency_group_id]
}

run "whitespace_emergency_group_is_refused" {
  command = plan

  variables {
    emergency_group_id = "   "
  }

  expect_failures = [var.emergency_group_id]
}

run "malformed_tenant_id_is_refused" {
  command = plan

  variables {
    tenant_id = "not-a-guid"
  }

  expect_failures = [var.tenant_id]
}
