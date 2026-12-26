# Offline plan of each module on its own, with every provider mocked.

mock_provider "azurerm" {}
mock_provider "azuread" {}
mock_provider "msgraph" {}
mock_provider "azapi" {}

run "identity_plans" {
  command = plan

  module {
    source = "./modules/identity"
  }

  variables {
    client_id            = "00000000-0000-0000-0000-000000000000"
    stamp_admin_group_id = "22222222-2222-2222-2222-222222222222"
    profile              = "personal-research"
    allowed_ip_ranges    = ["203.0.113.0/24"]
  }

  assert {
    condition     = output.location_fence_enabled == true
    error_message = "an IP range was given, so the fence should be enabled"
  }
}

# The CA module's own runs (and its twins) are in tests/ca.tftest.hcl.
run "ca_refuses_empty_emergency_group" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    emergency_group_id                = ""
    stamp_admin_group_id              = "22222222-2222-2222-2222-222222222222"
    authentication_strength_policy_id = "77777777-7777-7777-7777-777777777777"
    vm_device_ids                     = ["55555555-5555-5555-5555-555555555555"]
  }

  expect_failures = [var.emergency_group_id]
}

# The Intune module's own runs (and its twins) are in tests/intune.tftest.hcl; the singletons' in tests/singletons.tftest.hcl.
run "intune_plans" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    assignment_group_id = "22222222-2222-2222-2222-222222222222"
    installer_sha256    = "0000000000000000000000000000000000000000000000000000000000000000"
  }

  assert {
    condition     = output.assigned_count == 0
    error_message = "nothing is assigned by stamp apply"
  }
}

run "intune_refuses_short_installer_hash" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    assignment_group_id = "22222222-2222-2222-2222-222222222222"
    installer_sha256    = "abc123"
  }

  expect_failures = [var.installer_sha256]
}
