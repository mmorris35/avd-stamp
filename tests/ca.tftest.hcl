# Job J4 checks 3 to 9: the Conditional Access module and the custom strength, planned offline with mock providers.
# No tenant, Azure or Graph call. Every twin is a data fixture under tests/fixtures/ca-twins/ (the only path the
# module accepts) and must fail the plan by name: expect_failures makes the run green only when the guard fires.

mock_provider "azuread" {}
mock_provider "msgraph" {}

# The emergency group is a read-only data source; the mock gives it two members (section 3.1 minimum).
override_data {
  target = data.azuread_group.emergency
  values = {
    members = ["66666666-6666-6666-6666-666666666661", "66666666-6666-6666-6666-666666666662"]
  }
}

variables {
  emergency_group_id                = "11111111-1111-1111-1111-111111111111"
  stamp_admin_group_id              = "22222222-2222-2222-2222-222222222222"
  authentication_strength_policy_id = "77777777-7777-7777-7777-777777777777"
  vm_device_ids                     = ["55555555-5555-5555-5555-555555555555"]
  operator_user_object_id           = "88888888-8888-8888-8888-888888888888"
}

run "ca_plans_every_template_report_only" {
  command = plan

  module {
    source = "./modules/ca"
  }

  assert {
    condition     = length(azuread_conditional_access_policy.this) == length(keys(jsondecode(file("data/ca-templates.json")).templates)) - 1 && length(output.skipped_templates) == 1 && contains(output.skipped_templates, "terms-of-use")
    error_message = "every template but one plans without a terms-of-use id, and the one that is skipped is named"
  }

  # Check 3: every policy is report-only.
  assert {
    condition     = alltrue([for k, p in azuread_conditional_access_policy.this : p.state == "enabledForReportingButNotEnforced"])
    error_message = "every policy must have state enabledForReportingButNotEnforced"
  }

  # Check 4: the module adds the emergency group to every policy's excluded_groups itself.
  assert {
    condition     = alltrue([for k, p in azuread_conditional_access_policy.this : contains(p.conditions[0].users[0].excluded_groups, "11111111-1111-1111-1111-111111111111")])
    error_message = "every policy must exclude the emergency group"
  }

  # Check 5: the operator is excluded on the two device-class policies and nowhere else; no other group anywhere.
  assert {
    condition = alltrue([for k, p in azuread_conditional_access_policy.this :
      (contains(["device-class-block-all", "device-class-platforms"], k) ? p.conditions[0].users[0].excluded_users == tolist(["88888888-8888-8888-8888-888888888888"]) : length(p.conditions[0].users[0].excluded_users) == 0)
      && length(p.conditions[0].users[0].excluded_groups) == 1 && length(p.conditions[0].users[0].excluded_roles) == 0
    ])
    error_message = "the operator may be excluded on the device-class policies only; no roles and no second group anywhere"
  }

  # Check 6: the stamp-admin group is excluded nowhere.
  assert {
    condition     = alltrue([for k, p in azuread_conditional_access_policy.this : !contains(p.conditions[0].users[0].excluded_groups, "22222222-2222-2222-2222-222222222222")])
    error_message = "the stamp-admin group is never excluded"
  }

  # Check 8: the MFA policy is all users, all resources, strength only.
  assert {
    condition = (azuread_conditional_access_policy.this["mfa-all-users"].conditions[0].users[0].included_users == tolist(["All"])
      && azuread_conditional_access_policy.this["mfa-all-users"].conditions[0].applications[0].included_applications == tolist(["All"])
      && azuread_conditional_access_policy.this["mfa-all-users"].grant_controls[0].authentication_strength_policy_id == "/policies/authenticationStrengthPolicies/77777777-7777-7777-7777-777777777777"
      && length(azuread_conditional_access_policy.this["mfa-all-users"].grant_controls[0].built_in_controls) == 0
      && length(azuread_conditional_access_policy.this["mfa-all-users"].conditions[0].platforms) == 0
      && length(azuread_conditional_access_policy.this["mfa-all-users"].conditions[0].locations) == 0
    && length(azuread_conditional_access_policy.this["mfa-all-users"].conditions[0].devices) == 0)
    error_message = "the MFA policy must be All users, All resources, with the custom strength as its only grant control and no narrowing condition"
  }

  # Check 9: the device-class filter string, byte for byte (the OR shape, N1).
  assert {
    condition     = azuread_conditional_access_policy.this["device-class-block-all"].conditions[0].devices[0].filter[0].rule == "(device.enrollmentProfileName -in [\"Stamp Autopilot\"] -and device.trustType -eq \"AzureAD\" -and device.operatingSystem -eq \"Windows\") -or device.deviceId -in [\"55555555-5555-5555-5555-555555555555\"]"
    error_message = "the block-all device filter must be rendered exactly as data writes it"
  }

  assert {
    condition     = azuread_conditional_access_policy.this["device-class-block-all"].conditions[0].devices[0].filter[0].mode == "exclude" && azuread_conditional_access_policy.this["device-class-block-all"].grant_controls[0].built_in_controls == tolist(["block"])
    error_message = "block-all is a block policy with the filter in exclude mode"
  }

  assert {
    condition     = azuread_conditional_access_policy.this["device-class-platforms"].conditions[0].platforms[0].excluded_platforms == tolist(["windows"]) && azuread_conditional_access_policy.this["device-class-platforms"].conditions[0].platforms[0].included_platforms == tolist(["all"])
    error_message = "the device-class platform policy blocks every platform but Windows (macOS, iOS, Android, Linux and unknown)"
  }

  # Check 2: templates are data.
  assert {
    condition     = azuread_conditional_access_policy.this["block-legacy-auth"].conditions[0].client_app_types == tolist(["exchangeActiveSync", "other"]) && azuread_conditional_access_policy.this["block-legacy-auth"].grant_controls[0].built_in_controls == tolist(["block"])
    error_message = "legacy auth is blocked for Exchange ActiveSync and other clients"
  }

  # The block of the device code sign-in holds only for that way in; every other policy holds for every way in.
  assert {
    condition = (azuread_conditional_access_policy.this["block-device-code"].conditions[0].authentication_flow_transfer_methods == toset(["deviceCodeFlow"])
      && azuread_conditional_access_policy.this["block-device-code"].grant_controls[0].built_in_controls == tolist(["block"])
      && azuread_conditional_access_policy.this["block-device-code"].conditions[0].users[0].included_users == tolist(["All"])
      && azuread_conditional_access_policy.this["block-device-code"].conditions[0].applications[0].included_applications == tolist(["All"])
    && alltrue([for k, p in azuread_conditional_access_policy.this : k == "block-device-code" || p.conditions[0].authentication_flow_transfer_methods == null]))
    error_message = "the device code sign-in is blocked for everybody and everything, and no other policy is narrowed to one way in"
  }

  assert {
    condition     = azuread_conditional_access_policy.this["sign-in-frequency"].session_controls[0].sign_in_frequency == 12 && azuread_conditional_access_policy.this["sign-in-frequency"].session_controls[0].sign_in_frequency_period == "hours"
    error_message = "the sign-in frequency comes from data (12 hours)"
  }

  assert {
    condition     = length(azuread_conditional_access_policy.this["admin-portals-mfa"].conditions[0].users[0].included_roles) == 14 && azuread_conditional_access_policy.this["admin-portals-mfa"].conditions[0].applications[0].included_applications == tolist(["MicrosoftAdminPortals"])
    error_message = "the admin-portal policy targets the fourteen admin roles from data on the Microsoft Admin Portals app"
  }

  assert {
    condition     = azuread_conditional_access_policy.this["compliant-device"].grant_controls[0].built_in_controls == tolist(["compliantDevice"])
    error_message = "the compliant-device policy requires a compliant device"
  }

  # Somebody with a phone or a Mac must not notice a rule that only reports; no other policy but the two about platforms is narrowed.
  assert {
    condition = (toset(azuread_conditional_access_policy.this["compliant-device"].conditions[0].platforms[0].excluded_platforms) == toset(["android", "iOS", "macOS"])
      && azuread_conditional_access_policy.this["compliant-device"].conditions[0].platforms[0].included_platforms == tolist(["all"])
    && alltrue([for k, p in azuread_conditional_access_policy.this : contains(["compliant-device", "block-unknown-platforms", "device-class-platforms"], k) || length(p.conditions[0].platforms) == 0]))
    error_message = "while it only reports, the compliant-device policy leaves out Android, iOS and macOS"
  }
}

run "ca_plans_terms_of_use_when_given" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    terms_of_use_id = "99999999-9999-9999-9999-999999999999"
  }

  assert {
    condition     = length(azuread_conditional_access_policy.this) == length(keys(jsondecode(file("data/ca-templates.json")).templates)) && length(output.skipped_templates) == 0 && azuread_conditional_access_policy.this["terms-of-use"].grant_controls[0].terms_of_use == tolist(["99999999-9999-9999-9999-999999999999"])
    error_message = "with a terms-of-use id the template is stamped with that agreement"
  }
}

# J7 review B1 (fix round): var.enforced is the only way a policy becomes enabled, and then every policy is.
run "ca_plans_every_policy_enabled_when_enforced" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    enforced = true
  }

  assert {
    condition     = length(azuread_conditional_access_policy.this) == length(keys(jsondecode(file("data/ca-templates.json")).templates)) - 1 && alltrue([for k, p in azuread_conditional_access_policy.this : p.state == "enabled"])
    error_message = "with enforced = true every stamped policy plans enabled"
  }
  assert {
    condition     = alltrue([for k, st in output.policy_states : st == "enabled"])
    error_message = "policy_states reports enabled for every template"
  }
  # The same run that turns it on takes the exclusion away: phones and Macs never stay outside an enforced rule.
  assert {
    condition     = length(azuread_conditional_access_policy.this["compliant-device"].conditions[0].platforms) == 0
    error_message = "once enforced, the compliant-device policy covers every platform"
  }
}

run "ca_without_operator_excludes_nobody" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    operator_user_object_id = ""
  }

  assert {
    condition     = alltrue([for k, p in azuread_conditional_access_policy.this : length(p.conditions[0].users[0].excluded_users) == 0])
    error_message = "with no operator id, no policy excludes any user"
  }
}

# Twin (check 4): an emergency group with one member refuses the plan.
run "twin_emergency_group_with_one_member_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  override_data {
    target = data.azuread_group.emergency
    values = {
      members = ["66666666-6666-6666-6666-666666666661"]
    }
  }

  expect_failures = [data.azuread_group.emergency]
}

# Twin (check 3: a policy with state enabled fails by name).
run "twin_state_enabled_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/state-enabled.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 4: a policy built without the emergency exclusion fails by name).
run "twin_no_emergency_exclusion_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/no-emergency-exclusion.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin: a report-only exclusion that is not on its own allow list fails by name.
run "twin_report_only_platform_not_allowed_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/report-only-leaves-out-windows.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 5 (B1): the Global Administrator role excluded on compliant-device fails by name).
run "twin_exclude_role_ga_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/exclude-role-ga.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 5: the operator excluded on the MFA policy fails by name).
run "twin_operator_on_mfa_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/operator-on-mfa.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 5: a second excluded group fails by name).
run "twin_second_group_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/second-group.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 5: an excluded application on the legacy-auth policy fails by name).
run "twin_excluded_app_legacy_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/excluded-app-legacy.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 5: a guest exclusion fails by name).
run "twin_guest_exclusion_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/guest-exclusion.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 6: the stamp-admin group excluded (even allow-listed) fails by name).
run "twin_stamp_admin_excluded_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/stamp-admin-excluded.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 8: a risk-level narrowing on the MFA policy fails by name).
run "twin_mfa_risk_level_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/mfa-risk-level.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 8: a trusted-location exclusion on the MFA policy fails by name).
run "twin_mfa_trusted_location_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/mfa-trusted-location.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 8: built-in mfa instead of the strength fails by name).
run "twin_mfa_builtin_grant_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/mfa-builtin-grant.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 8: the MFA policy scoped to one group fails by name).
run "twin_mfa_not_all_users_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/mfa-not-all-users.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Twin (check 9 (N1): the VM clause ANDed into the device filter fails by name).
run "twin_device_rule_anded_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "tests/fixtures/ca-twins/device-rule-anded.json"
  }

  expect_failures = [azuread_conditional_access_policy.this]
}

# Check 7: the custom strength.
run "strength_plans_from_data" {
  command = plan

  module {
    source = "./modules/authstrength"
  }

  assert {
    condition     = tolist(output.allowed_combinations) == tolist(["password,microsoftAuthenticatorPush", "password,softwareOath", "password,hardwareOath", "fido2", "windowsHelloForBusiness", "x509CertificateMultiFactor"])
    error_message = "allowedCombinations must be exactly the six data combinations"
  }

  assert {
    condition     = msgraph_resource.strength.url == "policies/authenticationStrengthPolicies"
    error_message = "the strength is created on the authenticationStrengthPolicies collection"
  }
}

run "strength_adds_device_based_push_behind_the_boolean" {
  command = plan

  module {
    source = "./modules/authstrength"
  }

  variables {
    allow_device_based_push = true
  }

  assert {
    condition     = length(output.allowed_combinations) == 7 && contains(output.allowed_combinations, "deviceBasedPush")
    error_message = "deviceBasedPush is added only when allow_device_based_push is true"
  }
}

# A later plan never patches the combinations of a strength that exists: Graph answers 405 to that PATCH (L1, 2026-12-23).
run "strength_exists" {
  command = apply

  module {
    source = "./modules/authstrength"
  }
}

run "strength_combinations_are_never_patched" {
  command = plan

  module {
    source = "./modules/authstrength"
  }

  variables {
    allow_device_based_push = true # any difference from what exists, as Graph's own order is one
  }

  assert {
    condition     = length(msgraph_resource.strength.body.allowedCombinations) == 6
    error_message = "the plan would change allowedCombinations of an existing strength; Graph refuses that PATCH"
  }
}

# Twin (check 7): password alone is refused.
run "twin_strength_password_alone_is_refused" {
  command = plan

  module {
    source = "./modules/authstrength"
  }

  variables {
    strength_file = "tests/fixtures/ca-twins/strength-password-alone.json"
  }

  expect_failures = [msgraph_resource.strength]
}

# Twin (check 7): a multi-use Temporary Access Pass is refused.
run "twin_strength_tap_multiuse_is_refused" {
  command = plan

  module {
    source = "./modules/authstrength"
  }

  variables {
    strength_file = "tests/fixtures/ca-twins/strength-tap-multiuse.json"
  }

  expect_failures = [msgraph_resource.strength]
}

# Twin: a description over Graph's limit is refused at plan, not half way through an apply.
run "twin_strength_description_too_long_is_refused" {
  command = plan

  module {
    source = "./modules/authstrength"
  }

  variables {
    strength_file = "tests/fixtures/ca-twins/strength-description-too-long.json"
  }

  expect_failures = [msgraph_resource.strength]
}

# Twin: a templates file outside tests/fixtures/ca-twins/ is refused by the variable itself.
run "twin_templates_file_outside_fixtures_is_refused" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    templates_file = "data/ca-templates.json"
  }

  expect_failures = [var.templates_file]
}

# J9 (J8b owner review point 1): with no VM id yet, the block-all exclude rule is the data template WITHOUT the deviceId
# clause, byte for byte: never `device.deviceId -in []` (the filter syntax has no empty list).
run "ca_block_all_without_vm_ids_omits_the_deviceId_clause" {
  command = plan

  module {
    source = "./modules/ca"
  }

  variables {
    vm_device_ids = []
  }

  assert {
    condition     = azuread_conditional_access_policy.this["device-class-block-all"].conditions[0].devices[0].filter[0].rule == "(device.enrollmentProfileName -in [\"Stamp Autopilot\"] -and device.trustType -eq \"AzureAD\" -and device.operatingSystem -eq \"Windows\")"
    error_message = "with vm_device_ids empty the block-all filter must be the data template without the VM clause, byte for byte"
  }

  assert {
    condition     = !strcontains(azuread_conditional_access_policy.this["device-class-block-all"].conditions[0].devices[0].filter[0].rule, "deviceId") && !strcontains(azuread_conditional_access_policy.this["device-class-block-all"].conditions[0].devices[0].filter[0].rule, "[]")
    error_message = "an empty vm_device_ids must render no deviceId term and no empty list"
  }

  assert {
    condition     = azuread_conditional_access_policy.this["device-class-block-all"].conditions[0].devices[0].filter[0].mode == "exclude" && azuread_conditional_access_policy.this["device-class-block-all"].state == "enabledForReportingButNotEnforced"
    error_message = "the policy is still the exclude-mode block, report-only"
  }
}

# The ids this module hands on are GUIDs. azuread 3.10.0 sets a policy's id to its whole path and object_id to the GUID; the
# singletons module builds .../policies/<id> from the output, so the path would be doubled and every later plan would fail.
run "ca_policy_ids_are_object_ids_not_the_providers_path_ids" {
  command = apply

  module {
    source = "./modules/ca"
  }

  override_resource {
    target = azuread_conditional_access_policy.this
    values = {
      id        = "/identity/conditionalAccess/policies/cccccccc-0000-0000-0000-000000000001"
      object_id = "cccccccc-0000-0000-0000-000000000001"
    }
  }

  assert {
    condition     = length(output.policy_ids) == length(keys(jsondecode(file("data/ca-templates.json")).templates)) - 1 && alltrue([for k, id in output.policy_ids : id == "cccccccc-0000-0000-0000-000000000001"])
    error_message = "policy_ids must carry object_id (the GUID), never the provider's path-shaped id"
  }
}
