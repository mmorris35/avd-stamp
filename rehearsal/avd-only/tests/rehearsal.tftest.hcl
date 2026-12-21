# Offline plan of the rehearsal root (job J5, check 4) with azurerm, azapi and random mocked: no Azure call,
# no CLI sign-in. Run with: terraform -chdir=rehearsal/avd-only test

mock_provider "azurerm" {}
mock_provider "azapi" {}
mock_provider "random" {}

override_data {
  target = module.avd.data.azapi_resource.desktop
  values = {
    output = { object_id = "33333333-3333-3333-3333-333333333333" }
  }
}

variables {
  subscription_id     = "00000000-0000-0000-0000-000000000000"
  resource_group_name = "stamp-rehearsal-test"
  location            = "eastus"
}

run "rehearsal_plans_without_entra_join" {
  command = plan

  assert {
    condition     = output.entra_join_extension_count == 0
    error_message = "the rehearsal must plan no Entra-join (AADLoginForWindows) extension"
  }

  assert {
    condition     = output.resource_group_name == "stamp-rehearsal-test"
    error_message = "the rehearsal deploys into the rehearsal group it was given"
  }
}

run "rehearsal_refuses_a_group_without_the_prefix" {
  command = plan

  variables {
    resource_group_name = "rg-production"
  }

  expect_failures = [var.resource_group_name]
}

run "rehearsal_refuses_a_bare_prefix" {
  command = plan

  variables {
    resource_group_name = "stamp-rehearsal-"
  }

  expect_failures = [var.resource_group_name]
}

run "rehearsal_refuses_a_malformed_subscription_id" {
  command = plan

  variables {
    subscription_id = "not-a-guid"
  }

  expect_failures = [var.subscription_id]
}

# Existing-group mode (fleet identity design v2 section 6): the module reads the group instead of creating it.
run "rehearsal_existing_group_mode_reads_the_group" {
  command = plan

  variables {
    use_existing_group = true
  }

  override_data {
    target = module.avd.data.azurerm_resource_group.existing
    values = {
      name     = "stamp-rehearsal-test"
      location = "eastus"
    }
  }

  assert {
    condition     = output.resource_group_name == "stamp-rehearsal-test"
    error_message = "existing-group mode deploys into the existing group, read by the data source"
  }

  assert {
    condition     = output.entra_join_extension_count == 0
    error_message = "existing-group mode still plans no Entra-join extension"
  }
}
