# Job J6 check 5: the tenant-singletons module planned offline with the msgraph provider mocked. No tenant or Graph call.

mock_provider "msgraph" {}

run "singleton_holds_the_recorded_value" {
  command = plan

  module {
    source = "./modules/tenant-singletons"
  }

  variables {
    security_defaults_current    = true
    security_defaults_is_enabled = true
  }

  assert {
    condition     = length(msgraph_update_resource.security_defaults) == 1 && msgraph_update_resource.security_defaults[0].url == "/policies/identitySecurityDefaultsEnforcementPolicy" && msgraph_update_resource.security_defaults[0].api_version == "v1.0"
    error_message = "Security Defaults is held through msgraph_update_resource at the data URL"
  }
  assert {
    condition     = msgraph_update_resource.security_defaults[0].body.isEnabled == true && output.security_defaults_is_enabled == true
    error_message = "the held isEnabled equals the recorded (current) value: J6 changes nothing"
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
