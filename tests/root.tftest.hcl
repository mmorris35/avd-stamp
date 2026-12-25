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

# J7: the singletons module reads the MFA policy's live state for the N1 and C1 preconditions; the mock returns report-only.
# In a mocked root plan the read depends on module.ca's policy id, unknown until apply, so the preconditions are deferred
# here; they are proven at plan in tests/singletons.tftest.hcl, where the id is an input.
override_data {
  target = module.tenant_singletons.data.msgraph_resource.ca_mfa_policy
  values = {
    output = { state = "enabledForReportingButNotEnforced" }
  }
}

variables {
  tenant_id            = "00000000-0000-0000-0000-000000000000"
  client_id            = "00000000-0000-0000-0000-000000000000"
  subscription_id      = "00000000-0000-0000-0000-000000000000"
  profile              = "personal-research"
  emergency_group_id   = "11111111-1111-1111-1111-111111111111"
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

run "root_plans" {
  command = plan

  # C1: the session host's name has one source, data/avd.json session_host.vm_name; the root passes it to the module.
  assert {
    condition     = module.avd.session_host_name == jsondecode(file("data/avd.json")).session_host.vm_name
    error_message = "the root must pass data/avd.json session_host.vm_name to module avd as vm_name"
  }

  assert {
    condition     = module.avd.creates_resource_group == false
    error_message = "the stamp's resource group is bootstrap's: the identity's roles are scoped to it before the first plan"
  }

  assert {
    condition     = module.avd.tags == tomap({ stamp = var.resource_group_name })
    error_message = "every Azure resource carries the tag verify-clean lists by, or verify-clean finds nothing whatever is left"
  }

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

  # J6: the Intune objects plan unassigned, their one assignment body targets the device group, and without the
  # wrapper's values the Security Defaults singleton is skipped and named (never defaulted).
  assert {
    condition     = module.intune.assigned_count == 0 && module.intune.assignment_body.assignments[0].target.groupId == var.device_group_id
    error_message = "Intune objects are unassigned at apply and the enforce body targets the device group"
  }
  assert {
    condition     = module.tenant_singletons.skipped_singletons == tolist(["securityDefaults"])
    error_message = "without the wrapper's current value the singleton is skipped and named"
  }
}

# J6: with the wrapper's values (equal by construction) the singleton is held, unchanged.
run "root_holds_security_defaults_as_recorded" {
  command = plan

  variables {
    security_defaults_current    = true
    security_defaults_is_enabled = true
  }

  assert {
    condition     = module.tenant_singletons.security_defaults_is_enabled == true && length(module.tenant_singletons.skipped_singletons) == 0
    error_message = "the singleton holds the recorded value"
  }
}

# J7 review B1 (fix round): the wrapper's ca_enforced flag (from the stamp's current record) is the only writer of CA
# state. With it, every stamped policy plans enabled, so a plain re-apply after enforce holds enabled, never report-only.
# Review C1: the flag reaches the singletons module too, which then needs the MFA policy to read enabled live (c).
run "root_enforced_flag_holds_every_policy_enabled" {
  command = plan

  override_data {
    target = module.tenant_singletons.data.msgraph_resource.ca_mfa_policy
    values = {
      output = { state = "enabled" }
    }
  }

  variables {
    ca_enforced                  = true
    security_defaults_current    = false
    security_defaults_is_enabled = false
  }

  assert {
    condition     = alltrue([for k, st in module.ca.policy_states : st == "enabled"]) && sort(keys(module.ca.policy_states)) == sort([for k in keys(jsondecode(file("data/ca-templates.json")).templates) : k if k != "terms-of-use"]) && contains(keys(module.ca.policy_states), "block-device-code")
    error_message = "with ca_enforced every policy of the data file is held enabled (terms-of-use needs its id), the block of the device code sign-in with them"
  }
  assert {
    condition     = module.tenant_singletons.security_defaults_is_enabled == false
    error_message = "Security Defaults recorded off after enforce is held off, unchanged (the MFA policy mocked enabled, as live after enforce; C1)"
  }
}

# Review C1 (b): not enforced, Security Defaults off from before the stamp, MFA policy report-only (the mock): applies.
run "root_not_enforced_with_security_defaults_already_off_plans" {
  command = plan

  variables {
    ca_enforced                  = false
    security_defaults_current    = false
    security_defaults_is_enabled = false
  }

  assert {
    condition     = module.tenant_singletons.security_defaults_is_enabled == false && alltrue([for k, st in module.ca.policy_states : st == "enabledForReportingButNotEnforced"])
    error_message = "an org that ran its own Conditional Access before the stamp (Security Defaults off, not enforced) still applies"
  }
}

# The J6 twin (a plan that would turn Security Defaults off is refused by name) is in tests/singletons.tftest.hcl: a root
# test cannot expect_failures on a resource inside a module (Terraform 1.15 limits it to the root's checkable objects).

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

# J9: vm_device_ids is optional at plan and apply; the root plans with an empty list and the filter carries no deviceId term.
run "root_plans_with_no_vm_device_ids" {
  command = plan

  variables {
    vm_device_ids = []
  }

  assert {
    condition     = module.ca.device_filter_rule == "(device.enrollmentProfileName -in [\"Stamp Autopilot\"] -and device.trustType -eq \"AzureAD\" -and device.operatingSystem -eq \"Windows\")"
    error_message = "with no VM id the device filter is the data template without the VM clause"
  }

  assert {
    condition     = alltrue([for k, st in module.ca.policy_states : st == "enabledForReportingButNotEnforced"])
    error_message = "every stamped policy must be report-only"
  }
}

# The size in the values file reaches the desktop; without one it is data's standard size. (That a size that isn't allowed refuses is shown in tests/avd.tftest.hcl.)
run "root_takes_the_size_from_the_values_file" {
  command = plan

  variables {
    vm_size = "Standard_D8as_v5"
  }

  assert {
    condition     = module.avd.session_host_size == "Standard_D8as_v5"
    error_message = "vm_size must reach the session host"
  }
}

run "root_without_a_size_takes_the_standard_one" {
  command = plan

  assert {
    condition     = module.avd.session_host_size == jsondecode(file("data/avd.json")).built.vm.size
    error_message = "without vm_size the session host has data's standard size"
  }
}
