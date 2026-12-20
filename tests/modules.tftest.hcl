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

run "ca_plans" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    emergency_group_id   = "11111111-1111-1111-1111-111111111111"
    stamp_admin_group_id = "22222222-2222-2222-2222-222222222222"
  }

  assert {
    condition     = output.emergency_group_id == "11111111-1111-1111-1111-111111111111"
    error_message = "the CA module must carry the emergency group it was given"
  }
}

run "ca_refuses_empty_emergency_group" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    emergency_group_id   = ""
    stamp_admin_group_id = "22222222-2222-2222-2222-222222222222"
  }

  expect_failures = [var.emergency_group_id]
}

run "avd_plans" {
  command = plan

  module {
    source = "./modules/avd"
  }

  variables {
    resource_group_name  = "rg-stamp-test"
    location             = "eastus"
    stamp_admin_group_id = "22222222-2222-2222-2222-222222222222"
  }

  assert {
    condition     = output.host_pool_name == "stamp-hp"
    error_message = "default host pool name should be stamp-hp"
  }
}

run "intune_plans" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    assignment_group_id = "22222222-2222-2222-2222-222222222222"
    installer_sha256    = "0000000000000000000000000000000000000000000000000000000000000000"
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
