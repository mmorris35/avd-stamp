# Offline plan of the root module. All four providers are mocked, so no
# tenant, Azure or Graph call is made.

mock_provider "azurerm" {}
mock_provider "azuread" {}
mock_provider "msgraph" {}
mock_provider "azapi" {}

variables {
  tenant_id            = "00000000-0000-0000-0000-000000000000"
  client_id            = "00000000-0000-0000-0000-000000000000"
  subscription_id      = "00000000-0000-0000-0000-000000000000"
  profile              = "personal-research"
  emergency_group_id   = "11111111-1111-1111-1111-111111111111"
  stamp_admin_group_id = "22222222-2222-2222-2222-222222222222"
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

run "unknown_profile_is_refused" {
  command = plan

  variables {
    profile = "lab"
  }

  expect_failures = [var.profile]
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
