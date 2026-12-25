# Intune module (design v1m sections 5 and 6; job J6). One Windows compliance policy, one more for the Windows version (days of grace of its own), and the settings-catalog policies
# from data/intune.json, each a microsoft/msgraph 0.6.0 msgraph_resource (docs/resources/resource.md: url, api_version,
# body, response_export_values; exports id and output). Every Graph value comes from data; nothing is a literal here.
#
# Intune has no report-only state, so every object is created UNASSIGNED here (check 6). `stamp workstation`, the last
# step of stamp apply, assigns them. The assignment bodies are computed here too, from the device-group input only, and guarded: a target that is not the data target type
# (All Devices, All Users) fails the plan by name (check 4). Guards are lifecycle preconditions, as in modules/ca.

locals {
  intune_data = jsondecode(file("${path.module}/../../data/intune.json"))
  # Decoded from a string conditional: an empty object and a decoded fixture have no common object type.
  twin = jsondecode(var.twins_file == null ? "{}" : file("${path.module}/../../${var.twins_file}"))

  graph      = local.intune_data.graph
  assignment = merge(local.intune_data.assignment, lookup(local.twin, "assignment", {}))
  compliance = merge(local.intune_data.compliance, lookup(local.twin, "compliance", {}))
  catalog    = merge(local.intune_data.settings_catalog, lookup(local.twin, "settings_catalog", {}))

  # Check 2: every compliance value is an input with its default in data. Unknown override keys are refused by name.
  compliance_defaults = { for k, s in local.compliance.settings : k => s.default }
  compliance_unknown  = [for k in keys(var.compliance_values) : k if !contains(keys(local.compliance.settings), k)]
  # A setting data leaves out for this profile (compliance.left_out.profiles) is not in the body at all: not sent as false.
  # An override of a left-out setting, and a left-out key that is no data setting, are refused by name.
  left_out_keys       = try(sort(keys(local.compliance.left_out.profiles[var.profile])), [])
  left_out_unknown    = [for k in local.left_out_keys : k if !contains(keys(local.compliance.settings), k)]
  left_out_overridden = [for k in keys(var.compliance_values) : k if contains(local.left_out_keys, k)]
  compliance_values = merge(
    { for k, v in local.compliance_defaults : k => v if !contains(local.left_out_keys, k) },
    { for k, v in var.compliance_values : k => v if contains(keys(local.compliance.settings), k) && !contains(local.left_out_keys, k) },
  )
  # The instance key of the compliance policy: "full" when nothing is left out, else a name made from the left-out set.
  # The provider's update is a PATCH of the keys that changed, and a key that was removed from the body is never in it
  # (terraform-provider-msgraph v0.6.0 internal/utils/json.go DiffObject: "include keys present in new"; a body that only
  # lost keys gives "No changes detected in body, skipping update"). So a policy that exists with BitLocker required would
  # keep requiring it. A new instance key makes Terraform delete the old policy and create the new one, and the plan shows both.
  compliance_shape    = length(local.left_out_keys) == 0 ? "full" : "without-${substr(sha256(join(",", local.left_out_keys)), 0, 12)}"
  compliance_bad_enum = [for k, s in local.compliance.settings : k if contains(keys(s), "allowed") && contains(keys(local.compliance_values), k) && !contains(s.allowed, tostring(lookup(local.compliance_values, k, "")))]

  sched = local.compliance.scheduled_action
  compliance_body = merge(
    {
      "@odata.type" = local.graph.compliance.odata_type
      displayName   = "${var.policy_prefix}: ${local.compliance.display_name}"
      description   = local.compliance.description
      scheduledActionsForRule = [{
        "@odata.type" = local.sched.rule_odata_type
        ruleName      = local.sched.rule_name
        scheduledActionConfigurations = [{
          "@odata.type"    = local.sched.item_odata_type
          actionType       = local.sched.action_type
          gracePeriodHours = local.sched.grace_period_hours
        }]
      }]
    },
    local.compliance_values,
  )

  # The update rule: one more compliance policy with one setting and days of grace of its own (data updates).
  updates = merge(local.intune_data.updates, lookup(local.twin, "updates", {}))
  updates_body = {
    "@odata.type"    = local.graph.compliance.odata_type
    displayName      = "${var.policy_prefix}: ${local.updates.display_name}"
    description      = local.updates.description
    osMinimumVersion = local.updates.os_minimum_version
    scheduledActionsForRule = [{
      "@odata.type" = local.sched.rule_odata_type
      ruleName      = local.sched.rule_name
      scheduledActionConfigurations = [{
        "@odata.type"    = local.sched.item_odata_type
        actionType       = local.sched.action_type
        gracePeriodHours = local.updates.grace_period_hours
      }]
    }]
  }

  # Check 3: settings-catalog policies, one deviceManagementConfigurationPolicy each; the settings and their ids are data.
  catalog_kinds     = keys(local.graph.settings_catalog.instance_types)
  catalog_bad_kinds = { for k, p in local.catalog.policies : k => [for s in p.settings : s.kind if !contains(local.catalog_kinds, s.kind)] }
  catalog_bodies = { for k, p in local.catalog.policies : k => {
    "@odata.type" = local.graph.settings_catalog.odata_type
    name          = "${var.policy_prefix}: ${p.name}"
    description   = p.description
    platforms     = local.graph.settings_catalog.platforms
    technologies  = local.graph.settings_catalog.technologies
    # The two instance shapes differ (choiceSettingValue vs simpleSettingValue), so each kind is its own list and the
    # two are concatenated (a conditional would need one unified object type). Data keeps one setting per policy.
    settings = concat(
      [for s in p.settings : {
        "@odata.type" = local.graph.settings_catalog.setting_odata_type
        settingInstance = {
          "@odata.type"       = local.graph.settings_catalog.instance_types.choice
          settingDefinitionId = s.setting_definition_id
          choiceSettingValue  = { value = s.value, children = [] }
        }
      } if s.kind == "choice"],
      [for s in p.settings : {
        "@odata.type" = local.graph.settings_catalog.setting_odata_type
        settingInstance = {
          "@odata.type"       = local.graph.settings_catalog.instance_types.integer
          settingDefinitionId = s.setting_definition_id
          simpleSettingValue  = { "@odata.type" = local.graph.settings_catalog.integer_value_type, value = s.value }
        }
      } if s.kind == "integer"],
    )
  } }

  # Check 4: the one assignment target, from the input. Deny by default: the type must be on the allow list and off the
  # refused list, and the id must be the device group given.
  target_type_ok = contains(local.assignment.allowed_target_types, local.assignment.target_type) && !contains(local.assignment.refused_target_types, local.assignment.target_type)
  assignment_body = {
    assignments = [{
      target = {
        "@odata.type" = local.assignment.target_type
        groupId       = var.assignment_group_id
      }
    }]
  }
}

# A policy made before the instance key existed is the "full" one: no change for a profile that leaves nothing out.
moved {
  from = msgraph_resource.compliance
  to   = msgraph_resource.compliance["full"]
}

resource "msgraph_resource" "compliance" {
  for_each = toset([local.compliance_shape])

  url         = local.graph.compliance.url
  api_version = local.graph.compliance.api_version
  body        = local.compliance_body

  response_export_values = {
    display_name = "displayName"
  }

  lifecycle {
    precondition {
      condition     = length(local.compliance_unknown) == 0
      error_message = "compliance policy refused: override key(s) not in data/intune.json compliance.settings: ${join(", ", local.compliance_unknown)}"
    }
    precondition {
      condition     = length(local.left_out_unknown) == 0
      error_message = "compliance policy refused: data/intune.json compliance.left_out names key(s) that are not compliance settings: ${join(", ", local.left_out_unknown)}"
    }
    precondition {
      condition     = length(local.left_out_overridden) == 0
      error_message = "compliance policy refused: the values file overrides setting(s) this profile leaves out (data/intune.json compliance.left_out): ${join(", ", local.left_out_overridden)}"
    }
    precondition {
      condition     = length(local.compliance_bad_enum) == 0
      error_message = "compliance policy refused: value(s) outside the allowed list in data/intune.json: ${join(", ", local.compliance_bad_enum)}"
    }
    precondition {
      condition     = local.target_type_ok
      error_message = "assignment refused: target type '${local.assignment.target_type}' is not the device-group target (allowed: ${join(", ", local.assignment.allowed_target_types)}); All Devices and All Users are never a stamp target."
    }
  }
}

resource "msgraph_resource" "updates" {
  url         = local.graph.compliance.url
  api_version = local.graph.compliance.api_version
  body        = local.updates_body

  response_export_values = {
    display_name = "displayName"
  }

  lifecycle {
    precondition {
      condition     = can(regex("^10\\.0\\.[0-9]{5}\\.[0-9]{1,5}$", local.updates.os_minimum_version))
      error_message = "update rule refused: os_minimum_version '${local.updates.os_minimum_version}' is not a full Windows version like 10.0.26100.9974 (data/intune.json updates)"
    }
    precondition {
      condition     = local.updates.grace_period_hours >= 24
      error_message = "update rule refused: without at least a day of grace (data/intune.json updates.grace_period_hours) a desktop loses its access in the moment the rule is raised"
    }
    precondition {
      condition     = local.target_type_ok
      error_message = "assignment refused: target type '${local.assignment.target_type}' is not the device-group target (allowed: ${join(", ", local.assignment.allowed_target_types)}); All Devices and All Users are never a stamp target."
    }
  }
}

resource "msgraph_resource" "catalog" {
  for_each = local.catalog_bodies

  url         = local.graph.settings_catalog.url
  api_version = local.graph.settings_catalog.api_version
  body        = each.value

  response_export_values = {
    name = "name"
  }

  lifecycle {
    precondition {
      condition     = length(local.catalog_bad_kinds[each.key]) == 0
      error_message = "settings-catalog policy ${each.key}: setting kind(s) not in data/intune.json graph.settings_catalog.instance_types: ${join(", ", local.catalog_bad_kinds[each.key])}"
    }
    precondition {
      condition     = local.target_type_ok
      error_message = "assignment refused: target type '${local.assignment.target_type}' is not the device-group target (allowed: ${join(", ", local.assignment.allowed_target_types)}); All Devices and All Users are never a stamp target."
    }
  }
}
