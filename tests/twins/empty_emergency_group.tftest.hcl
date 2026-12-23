# TWIN: this run must FAIL. It plans the root with an empty emergency group and
# does not declare expect_failures, so the variable validation makes the run red.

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
  emergency_group_id   = ""
  stamp_admin_group_id = "22222222-2222-2222-2222-222222222222"
  device_group_id      = "33333333-3333-3333-3333-333333333333"
  vm_device_ids        = ["55555555-5555-5555-5555-555555555555"]
  location             = "eastus"
  resource_group_name  = "rg-stamp-test"
  oidc_request_url     = "http://127.0.0.1:0/assertion"
  oidc_request_token   = "test-token.example.invalid"

  desktop_user_object_id          = "77777777-7777-7777-7777-777777777777"
  desktop_user_upn                = "operator@example.onmicrosoft.com"
  avd_service_principal_object_id = "99999999-9999-9999-9999-999999999999"
}

run "twin_empty_emergency_group_must_fail" {
  command = plan
}
