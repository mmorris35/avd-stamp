# Job J6 check 5: the tenant-singletons module planned offline with the msgraph provider mocked. No tenant or Graph call.

mock_provider "msgraph" {}

# The CA MFA policy id the root passes from module.ca; the mocked Graph read returns report-only unless a run overrides it.
variables {
  ca_mfa_policy_id = "cccccccc-0000-0000-0000-000000000001"
}

override_data {
  target = data.msgraph_resource.ca_mfa_policy
  values = {
    output = { state = "enabledForReportingButNotEnforced" }
  }
}

run "singleton_holds_the_recorded_value" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  variables {
    security_defaults_current    = true
    security_defaults_is_enabled = true
  }

  # Already on and to stay on: nothing is written. Graph refuses isEnabled=true while any Conditional Access policy exists.
  assert {
    condition     = length(msgraph_update_resource.security_defaults) == 0 && output.security_defaults_is_enabled == true
    error_message = "Security Defaults that already reads on is held without a write"
  }
  assert {
    condition     = length(output.skipped_singletons) == 0 && output.security_defaults_object_id == "securityDefaults"
    error_message = "nothing is skipped when the wrapper supplied the values"
  }
}

run "singleton_holds_false_when_that_is_what_was_recorded" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  variables {
    security_defaults_current    = false
    security_defaults_is_enabled = false
  }

  assert {
    condition     = msgraph_update_resource.security_defaults[0].body.isEnabled == false
    error_message = "a tenant recorded with Security Defaults off is held off, never switched on by apply"
  }
  assert {
    condition     = msgraph_update_resource.security_defaults[0].url == "/policies/identitySecurityDefaultsEnforcementPolicy" && msgraph_update_resource.security_defaults[0].api_version == "v1.0"
    error_message = "Security Defaults is held through msgraph_update_resource at the data URL"
  }
}

# Twin (check 5, review B1): a J6 plan never changes isEnabled, in either direction.
run "twin_turning_security_defaults_off_is_refused" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  variables {
    security_defaults_current    = true
    security_defaults_is_enabled = false
  }

  expect_failures = [msgraph_update_resource.security_defaults]
}

run "twin_turning_security_defaults_on_is_refused" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  variables {
    security_defaults_current    = false
    security_defaults_is_enabled = true
  }

  expect_failures = [msgraph_update_resource.security_defaults]
}

# Without the wrapper's values the singleton is skipped and named, never defaulted.
run "singleton_without_wrapper_values_is_skipped_and_named" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  assert {
    condition     = length(msgraph_update_resource.security_defaults) == 0 && output.skipped_singletons == tolist(["securityDefaults"]) && output.security_defaults_is_enabled == null
    error_message = "no current value, no resource: the skip is named"
  }
}

# J7 review N1: allow_change alone cannot turn Security Defaults off; the Conditional Access MFA policy must read enabled.
run "n1_allow_change_with_mfa_policy_enabled_turns_security_defaults_off" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  override_data {
    target = data.msgraph_resource.ca_mfa_policy
    values = {
      output = { state = "enabled" }
    }
  }

  variables {
    security_defaults_current    = true
    security_defaults_is_enabled = false
    allow_change                 = true
  }

  assert {
    condition     = msgraph_update_resource.security_defaults[0].body.isEnabled == false && output.ca_mfa_policy_state == "enabled"
    error_message = "with the MFA policy enabled, enforce's allow_change holds Security Defaults off"
  }
}

run "twin_n1_allow_change_with_mfa_policy_report_only_is_refused" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  variables {
    security_defaults_current    = true
    security_defaults_is_enabled = false
    allow_change                 = true
  }

  expect_failures = [msgraph_update_resource.security_defaults]
}

run "n1_allow_change_turning_security_defaults_back_on_needs_no_mfa_policy" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  variables {
    security_defaults_current    = false
    security_defaults_is_enabled = true
    allow_change                 = true
  }

  assert {
    condition     = msgraph_update_resource.security_defaults[0].body.isEnabled == true
    error_message = "switching Security Defaults ON never needs the MFA policy (it adds protection)"
  }
}

# J7 review C1: after enforce Security Defaults is already off, so N1 never fires on a plain apply. While the stamp says
# enforced (ca_enforced) and holds Security Defaults off, the MFA policy must read enabled on EVERY plan.
# (a) record enforced, live MFA policy report-only (set back by hand): refused by name, nothing changes.
run "twin_c1_enforced_with_mfa_policy_report_only_is_refused" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  variables {
    security_defaults_current    = false
    security_defaults_is_enabled = false
    ca_enforced                  = true
  }

  expect_failures = [msgraph_update_resource.security_defaults]
}

# (b) record not enforced, Security Defaults off from before the stamp, MFA policy report-only: not this rule's case; applies.
run "c1_not_enforced_with_security_defaults_already_off_passes" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  variables {
    security_defaults_current    = false
    security_defaults_is_enabled = false
    ca_enforced                  = false
  }

  assert {
    condition     = msgraph_update_resource.security_defaults[0].body.isEnabled == false && output.ca_mfa_policy_state == "enabledForReportingButNotEnforced"
    error_message = "not enforced with Security Defaults off before the stamp (an org's own Conditional Access) is held as recorded; the C1 rule is not keyed on Security Defaults off alone"
  }
}

# (c) record enforced, MFA policy enabled: the plain apply after enforce; holds off, no change.
run "c1_enforced_with_mfa_policy_enabled_passes" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  override_data {
    target = data.msgraph_resource.ca_mfa_policy
    values = {
      output = { state = "enabled" }
    }
  }

  variables {
    security_defaults_current    = false
    security_defaults_is_enabled = false
    ca_enforced                  = true
  }

  assert {
    condition     = msgraph_update_resource.security_defaults[0].body.isEnabled == false && output.ca_mfa_policy_state == "enabled"
    error_message = "enforced with the MFA policy enabled holds Security Defaults off, unchanged"
  }
}

# C1 is about holding off: enforced with Security Defaults held ON (not yet switched, MFA policy report-only) is not refused.
run "c1_enforced_holding_security_defaults_on_needs_no_mfa_policy" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  variables {
    security_defaults_current    = true
    security_defaults_is_enabled = true
    ca_enforced                  = true
  }

  assert {
    condition     = length(msgraph_update_resource.security_defaults) == 0 && output.security_defaults_is_enabled == true
    error_message = "holding Security Defaults on never needs the MFA policy, and writes nothing"
  }
}
