# Offline plan of each module on its own, with every provider mocked.

mock_provider "azurerm" {}
mock_provider "azuread" {}
mock_provider "msgraph" {}
mock_provider "azapi" {}

run "state_plans" {
  command = plan

  module {
    source = "./modules/state"
  }

  variables {
    resource_group_name = "rg-stamp-test"
    location            = "eastus"
  }

  assert {
    condition     = output.backend_settings.container_name == "tfstate"
    error_message = "default container name should be tfstate"
  }
}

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

run "authstrength_plans" {
  command = plan

  module {
    source = "./modules/authstrength"
  }

  assert {
    condition     = length(output.allowed_combinations) == 6
    error_message = "the strength has the six data combinations by default (deviceBasedPush is off)"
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

run "avd_plans" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    resource_group_name = "rg-stamp-test"
    location            = "eastus"
    vm_name             = "stamp-sh-0" # the module has no default any more: the root passes data/avd.json session_host.vm_name

    subscription_id                 = "00000000-0000-0000-0000-000000000000"
    desktop_user_object_id          = "77777777-7777-7777-7777-777777777777"
    desktop_user_upn                = "operator@example.onmicrosoft.com"
    avd_service_principal_object_id = "99999999-9999-9999-9999-999999999999"
    encryption_at_host_enabled      = false
    agent_registration_needed       = true
  }

  assert {
    condition     = output.host_pool_name == "stamp-hp"
    error_message = "default host pool name should be stamp-hp"
  }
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
