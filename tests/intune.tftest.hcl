# Job J6 checks 2, 3, 4 and 6: the Intune module planned offline with the msgraph provider mocked. No tenant, Azure or
# Graph call. Twins are data fixtures under tests/fixtures/intune-twins/ (the only path the module accepts) and must
# fail the plan by name: expect_failures makes the run green only when the guard fires.

mock_provider "msgraph" {}

variables {
  assignment_group_id = "33333333-3333-3333-3333-333333333333"
}

run "intune_plans_compliance_and_catalog_unassigned" {
  command = plan

  module {
    source = "./modules/intune"
  }

  # Check 2: one compliance policy; every value is data's default; Graph type, API version and scheduled action from data.
  assert {
    condition     = msgraph_resource.compliance.url == "/deviceManagement/deviceCompliancePolicies" && msgraph_resource.compliance.api_version == "beta"
    error_message = "the compliance policy is posted to the beta deviceCompliancePolicies collection (the firewall and antivirus properties exist only there)"
  }
  assert {
    condition     = msgraph_resource.compliance.body["@odata.type"] == "#microsoft.graph.windows10CompliancePolicy" && msgraph_resource.compliance.body.displayName == "stamp: Windows compliance"
    error_message = "the compliance policy is a windows10CompliancePolicy with the data display name"
  }
  assert {
    condition = (msgraph_resource.compliance.body.passwordRequired == true && msgraph_resource.compliance.body.passwordBlockSimple == true
      && msgraph_resource.compliance.body.passwordRequiredType == "alphanumeric" && msgraph_resource.compliance.body.passwordMinimumLength == 14
      && msgraph_resource.compliance.body.passwordMinutesOfInactivityBeforeLock == 15 && msgraph_resource.compliance.body.passwordExpirationDays == 365
      && msgraph_resource.compliance.body.passwordPreviousPasswordBlockCount == 24 && msgraph_resource.compliance.body.passwordRequiredToUnlockFromIdle == true
    && msgraph_resource.compliance.body.passwordMinimumCharacterSetCount == 3)
    error_message = "the password settings equal data/intune.json compliance.settings defaults"
  }
  assert {
    condition = (msgraph_resource.compliance.body.bitLockerEnabled == true && msgraph_resource.compliance.body.secureBootEnabled == true
      && msgraph_resource.compliance.body.codeIntegrityEnabled == true && msgraph_resource.compliance.body.storageRequireEncryption == true
      && msgraph_resource.compliance.body.tpmRequired == true && msgraph_resource.compliance.body.activeFirewallRequired == true
      && msgraph_resource.compliance.body.antivirusRequired == true && msgraph_resource.compliance.body.antiSpywareRequired == true
      && msgraph_resource.compliance.body.defenderEnabled == true && msgraph_resource.compliance.body.rtpEnabled == true
    && msgraph_resource.compliance.body.signatureOutOfDate == true)
    error_message = "BitLocker, Secure Boot, code integrity, encryption, TPM, firewall, antivirus, antispyware and Defender are all required by default"
  }
  assert {
    condition     = length(msgraph_resource.compliance.body.scheduledActionsForRule) == 1 && msgraph_resource.compliance.body.scheduledActionsForRule[0].ruleName == "PasswordRequired" && msgraph_resource.compliance.body.scheduledActionsForRule[0].scheduledActionConfigurations[0].actionType == "block"
    error_message = "the create body carries the one required block scheduled action"
  }
  assert {
    condition     = length(output.compliance_values) == 20
    error_message = "twenty compliance settings are data (password 9, device health 3, encryption, TPM, firewall, antivirus, antispyware, Defender 3)"
  }

  # Check 3: three settings-catalog policies, the built-in administrator disable among them, every id from data.
  assert {
    condition     = length(msgraph_resource.catalog) == 3 && contains(keys(msgraph_resource.catalog), "local-administrator-disabled")
    error_message = "three settings-catalog policies plan, including local-administrator-disabled"
  }
  assert {
    condition     = alltrue([for k, r in msgraph_resource.catalog : r.url == "/deviceManagement/configurationPolicies" && r.api_version == "beta" && r.body.platforms == "windows10" && r.body.technologies == "mdm"])
    error_message = "every settings-catalog policy is a Windows MDM configurationPolicy (beta)"
  }
  assert {
    condition     = msgraph_resource.catalog["local-administrator-disabled"].body.settings[0].settingInstance.settingDefinitionId == "device_vendor_msft_policy_config_localpoliciessecurityoptions_accounts_enableadministratoraccountstatus" && msgraph_resource.catalog["local-administrator-disabled"].body.settings[0].settingInstance.choiceSettingValue.value == "device_vendor_msft_policy_config_localpoliciessecurityoptions_accounts_enableadministratoraccountstatus_0"
    error_message = "the local administrator policy sets Accounts_EnableAdministratorAccountStatus to 0 (Disable), from data"
  }
  assert {
    condition     = msgraph_resource.catalog["screen-lock-inactivity"].body.settings[0].settingInstance.simpleSettingValue.value == 900
    error_message = "the screen-lock policy sets InteractiveLogon_MachineInactivityLimit to data's 900 seconds"
  }
  assert {
    condition     = msgraph_resource.catalog["screen-lock-inactivity"].body.settings[0].settingInstance.settingDefinitionId == "device_vendor_msft_policy_config_localpoliciessecurityoptions_interactivelogon_machineinactivitylimit_v2"
    error_message = "the screen-lock policy uses the _v2 definition: the one without the suffix is a deprecated choice setting and can't take a number"
  }

  # Check 4 and 6: nothing is assigned; the one assignment body for enforce targets the device group from the input.
  assert {
    condition     = output.assigned_count == 0 && output.assignment_state == "unassigned"
    error_message = "stamp apply assigns nothing: Intune has no report-only state, enforce assigns"
  }
  assert {
    condition     = length(output.assignment_body.assignments) == 1 && output.assignment_body.assignments[0].target["@odata.type"] == "#microsoft.graph.groupAssignmentTarget" && output.assignment_body.assignments[0].target.groupId == "33333333-3333-3333-3333-333333333333"
    error_message = "the assignment body enforce posts has exactly one target: the device group, as a groupAssignmentTarget"
  }
  assert {
    condition     = sort(keys(output.assignment_urls)) == tolist(["block-microsoft-accounts", "compliance", "local-administrator-disabled", "screen-lock-inactivity"])
    error_message = "one assign URL per object (compliance plus three catalog policies); the ids themselves are known only after apply"
  }
}

# Check 4 and 6 (mock apply): with ids known, every enforce URL is the object's own /assign action, and still nothing was assigned.
run "intune_assign_urls_end_in_assign_after_apply" {
  command = apply

  module {
    source = "./modules/intune"
  }

  assert {
    condition     = length(output.assignment_urls) == 4 && alltrue([for k, u in output.assignment_urls : endswith(u, "/assign")]) && output.assigned_count == 0
    error_message = "every enforce URL ends in /assign, and apply assigned nothing"
  }
  assert {
    condition     = startswith(output.assignment_urls["compliance"], "/deviceManagement/deviceCompliancePolicies/") && alltrue([for k in keys(msgraph_resource.catalog) : startswith(output.assignment_urls[k], "/deviceManagement/configurationPolicies/")])
    error_message = "each URL is under its object's own collection"
  }
}

# Check 2: a documented override replaces the default; every other value stays data's.
run "intune_compliance_override_is_an_input" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    compliance_values = { passwordMinimumLength = 16, passwordRequiredType = "numeric" }
  }

  assert {
    condition     = msgraph_resource.compliance.body.passwordMinimumLength == 16 && msgraph_resource.compliance.body.passwordRequiredType == "numeric" && msgraph_resource.compliance.body.passwordExpirationDays == 365
    error_message = "overrides replace their defaults only"
  }
}

# Twin (check 2): an override key that is not a data setting is refused by name.
run "twin_unknown_compliance_key_is_refused" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    compliance_values = { notASetting = true }
  }

  expect_failures = [msgraph_resource.compliance]
}

# Twin (check 2): a value off the allowed list is refused by name.
run "twin_password_type_off_list_is_refused" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    compliance_values = { passwordRequiredType = "biometric" }
  }

  expect_failures = [msgraph_resource.compliance]
}

# Twin (check 4): an assignment to All Devices fails the plan by name.
run "twin_assignment_all_devices_is_refused" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    twins_file = "tests/fixtures/intune-twins/assignment-all-devices.json"
  }

  expect_failures = [msgraph_resource.compliance, msgraph_resource.catalog]
}

# Twin (check 4): an assignment to All Users fails the plan by name.
run "twin_assignment_all_users_is_refused" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    twins_file = "tests/fixtures/intune-twins/assignment-all-users.json"
  }

  expect_failures = [msgraph_resource.compliance, msgraph_resource.catalog]
}

# Twin (check 4, deny by default): a target type on neither list is refused.
run "twin_assignment_unlisted_type_is_refused" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    twins_file = "tests/fixtures/intune-twins/assignment-unlisted-type.json"
  }

  expect_failures = [msgraph_resource.compliance, msgraph_resource.catalog]
}

# Twin (check 4): the group input is a GUID, never 'All' or empty.
run "twin_assignment_group_all_is_refused" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    assignment_group_id = "All"
  }

  expect_failures = [var.assignment_group_id]
}

# Twin: a fixture outside tests/fixtures/intune-twins/ is refused by the variable itself.
run "twin_fixture_path_outside_twins_is_refused" {
  command = plan

  module {
    source = "./modules/intune"
  }

  variables {
    twins_file = "data/intune.json"
  }

  expect_failures = [var.twins_file]
}
