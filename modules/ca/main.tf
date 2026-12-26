# Conditional Access module (design v1k sections 3.1, 3.2(b), 11 and 13). One azuread_conditional_access_policy per
# template in data/ca-templates.json, every one created report-only; var.enforced (J7 enforce, review B1) is the ONLY
# thing that makes them enabled, so Terraform is the one writer of CA state. Provider page read on 2026-12-21:
# hashicorp/azuread 3.10.0 docs/resources/conditional_access_policy.md (state; conditions.users.excluded_groups,
# excluded_users, excluded_roles, excluded_guests_or_external_users; applications.excluded_applications;
# locations.excluded_locations; platforms.excluded_platforms; devices.filter {mode, rule};
# conditions.authentication_flow_transfer_methods; grant_controls.authentication_strength_policy_id, built_in_controls, terms_of_use; session_controls.sign_in_frequency)
# and docs/data-sources/group.md (object_id; exported members).
#
# Guards are lifecycle preconditions, not `check` blocks: a check block only WARNS on plan and apply, a precondition
# fails the plan by name, and `terraform test` can expect it with expect_failures.

locals {
  ca_data = jsondecode(file("${path.module}/../../data/ca-templates.json"))
  # Twin fixtures (tests only; the path is locked by the variable validation) merge over the data templates.
  twin_templates = var.templates_file == null ? {} : jsondecode(file("${path.module}/../../${var.templates_file}")).templates
  all_templates  = merge(local.ca_data.templates, local.twin_templates)

  # The terms-of-use template needs an agreement id; without one it is skipped and named.
  templates = { for k, t in local.all_templates : k => t if !(lookup(t, "requires_terms_of_use_id", false) && var.terms_of_use_id == "") }
  skipped   = [for k, t in local.all_templates : k if lookup(t, "requires_terms_of_use_id", false) && var.terms_of_use_id == ""]

  report_only = local.ca_data.state.report_only
  gates_data  = jsondecode(file("${path.module}/../../data/gates.json"))
  ca_enabled  = local.gates_data.enforce.ca_enabled_state
  # The one state every policy must hold this run: enabled only when the wrapper says the stamp is enforced.
  desired_state = var.enforced ? local.ca_enabled : local.report_only
  emergency_id  = data.azuread_group.emergency.object_id

  # Symbolic tokens a template may use: resolved here, never written as ids in data.
  tokens = {
    "operator"    = var.operator_user_object_id
    "stamp-admin" = var.stamp_admin_group_id
  }

  # The device-class filter, rendered from data exactly as section 13 writes it (an OR between the Autopilot clause
  # and the VM clause; an AND would make the VM's own exclusion match nothing). With no VM id yet (J9: vm_device_ids is
  # optional until enforce) the data template WITHOUT the VM clause is rendered: the filter syntax has no empty list
  # (data device_class.syntax_learn), so `device.deviceId -in []` is never written.
  dc                   = local.ca_data.device_class
  device_rule_template = length(var.vm_device_ids) > 0 ? local.dc.rule_template : local.dc.rule_template_no_vm
  device_rule = replace(replace(replace(replace(local.device_rule_template,
    "PROFILES", join(", ", [for p in local.dc.autopilot_profile_names : "\"${p}\""])),
    "TRUST", local.dc.trust_type),
    "OS", local.dc.operating_system),
  "VMIDS", join(", ", [for v in var.vm_device_ids : "\"${v}\""]))

  policies = { for k, t in local.templates : k => {
    display_name = "${var.policy_prefix}: ${t.display_name}"
    state        = var.enforced ? local.ca_enabled : lookup(t, "state", local.report_only)
    device_class = lookup(t, "device_class", false)
    invariant    = lookup(t, "all_users_all_apps_invariant", false)

    include_users  = lookup(t.users, "include_users", [])
    include_groups = lookup(t.users, "include_groups", [])
    include_roles = concat(lookup(t.users, "include_roles", []),
    contains(keys(t.users), "include_roles_from_data") ? values(local.ca_data[t.users.include_roles_from_data].template_ids) : [])
    exclude_users  = [for u in lookup(t.users, "exclude_users", []) : lookup(local.tokens, u, u) if lookup(local.tokens, u, u) != ""]
    exclude_groups = [for g in lookup(t.users, "exclude_groups", []) : lookup(local.tokens, g, g) if lookup(local.tokens, g, g) != ""]
    exclude_roles  = lookup(t.users, "exclude_roles", [])
    exclude_guests = lookup(t.users, "exclude_guests_or_external_users", null)

    include_applications = concat(lookup(t.applications, "include_applications", []),
    [for a in lookup(t.applications, "include_applications_from_data", []) : local.ca_data.applications[a].id])
    exclude_applications = lookup(t.applications, "exclude_applications", [])
    include_user_actions = lookup(t.applications, "include_user_actions", [])

    client_app_types    = t.client_app_types
    sign_in_risk_levels = lookup(t, "sign_in_risk_levels", [])
    user_risk_levels    = lookup(t, "user_risk_levels", [])
    auth_flows          = lookup(t, "authentication_flows", [])
    # A policy that only reports may leave out platforms that would bother people; once enforced it never does (data why).
    platforms_only_reporting = !var.enforced && contains(keys(t), "platforms_report_only")
    platforms                = !var.enforced && contains(keys(t), "platforms_report_only") ? t.platforms_report_only : lookup(t, "platforms", null)
    locations                = lookup(t, "locations", null)
    device_filter = lookup(t, "device_filter", null) == null ? null : {
      mode = t.device_filter.mode
      rule = lookup(t.device_filter, "rule_from_data", false) ? local.device_rule : t.device_filter.rule
    }

    grant   = lookup(t, "grant", null)
    session = lookup(t, "session", null)

    allowed = lookup(t, "allowed_exclusions", {})
    # Twin fixtures only: drop the module's own emergency exclusion to prove the guard fires. Data templates cannot set it.
    drop_emergency = try(local.twin_templates[k].twin_drop_emergency_exclusion, false)
  } }

  # The emergency group is added by the module to every policy (section 3.1); it is not a template field.
  final_exclude_groups = { for k, p in local.policies : k => concat(p.drop_emergency ? [] : [local.emergency_id], p.exclude_groups) }

  # Section 3.2(b), deny by default: every exclusion field is compared with the template's allow list. The operator
  # and stamp-admin tokens resolve here too; a user or group allow list is honoured on device-class templates only.
  allowed_users  = { for k, p in local.policies : k => p.device_class ? [for u in lookup(p.allowed, "users.exclude_users", []) : lookup(local.tokens, u, u)] : [] }
  allowed_groups = { for k, p in local.policies : k => p.device_class ? [for g in lookup(p.allowed, "users.exclude_groups", []) : lookup(local.tokens, g, g)] : [] }

  exclusion_violations = { for k, p in local.policies : k => concat(
    [for u in setsubtract(p.exclude_users, local.allowed_users[k]) : "users.exclude_users has ${u}"],
    [for g in setsubtract(p.exclude_groups, local.allowed_groups[k]) : "users.exclude_groups has ${g}"],
    contains(p.exclude_groups, var.stamp_admin_group_id) ? ["users.exclude_groups has the stamp-admin group (it may only be granted)"] : [],
    [for r in setsubtract(p.exclude_roles, lookup(p.allowed, "users.exclude_roles", [])) : "users.exclude_roles has ${r}"],
    p.exclude_guests != null && !lookup(p.allowed, "users.exclude_guests_or_external_users", false) ? ["users.exclude_guests_or_external_users is set"] : [],
    [for a in setsubtract(p.exclude_applications, lookup(p.allowed, "applications.excluded_applications", [])) : "applications.excluded_applications has ${a}"],
    [for l in setsubtract(p.locations == null ? [] : lookup(p.locations, "exclude_locations", []), lookup(p.allowed, "locations.excluded_locations", [])) : "locations.excluded_locations has ${l}"],
    [for pl in setsubtract(p.platforms == null ? [] : lookup(p.platforms, "exclude_platforms", []), lookup(p.allowed, p.platforms_only_reporting ? "platforms.excluded_platforms_report_only" : "platforms.excluded_platforms", [])) : "platforms.excluded_platforms has ${pl}"],
    p.device_filter != null && p.device_filter.mode == "exclude" && !lookup(p.allowed, "devices.filter_exclude", false) ? ["devices.filter is in exclude mode"] : [],
  ) }

  # Section 11 A2: the MFA/strength policies cover all users and all resources with the strength as the only grant control.
  a2_violations = { for k, p in local.policies : k => !p.invariant ? [] : concat(
    p.include_users != ["All"] ? ["include_users is not [All]"] : [],
    p.include_applications != ["All"] ? ["include_applications is not [All]"] : [],
    length(p.include_user_actions) > 0 ? ["include_user_actions is set"] : [],
    length(p.sign_in_risk_levels) > 0 ? ["sign_in_risk_levels is set"] : [],
    length(p.user_risk_levels) > 0 ? ["user_risk_levels is set"] : [],
    p.locations != null ? ["locations are set"] : [],
    p.platforms != null ? ["platforms are set"] : [],
    length(p.auth_flows) > 0 ? ["authentication_flows are set"] : [],
    p.device_filter != null ? ["a device filter is set"] : [],
    length(p.exclude_roles) > 0 ? ["exclude_roles is set"] : [],
    p.exclude_guests != null ? ["exclude_guests_or_external_users is set"] : [],
    p.grant == null || !lookup(p.grant, "authentication_strength", false) ? ["the grant is not the authentication strength"] : [],
    p.grant != null && length(lookup(p.grant, "built_in_controls", [])) > 0 ? ["built_in_controls are set beside the strength"] : [],
    p.grant != null && lookup(p.grant, "terms_of_use", false) ? ["terms_of_use is set beside the strength"] : [],
  ) }
}

# Section 3.1: the emergency group is read, never managed. The plan is refused if it is missing (the read fails) or
# has fewer than the minimum members (two cloud-only accounts, Microsoft's recommendation, cited in data).
data "azuread_group" "emergency" {
  object_id        = var.emergency_group_id
  security_enabled = true

  lifecycle {
    postcondition {
      condition     = length(self.members) >= local.ca_data.emergency_group.minimum_members
      error_message = "emergency group ${var.emergency_group_id} has ${length(self.members)} member(s); at least ${local.ca_data.emergency_group.minimum_members} are required (data/ca-templates.json emergency_group)."
    }
  }
}

resource "azuread_conditional_access_policy" "this" {
  for_each = local.policies

  display_name = each.value.display_name
  state        = each.value.state

  conditions {
    client_app_types    = each.value.client_app_types
    sign_in_risk_levels = each.value.sign_in_risk_levels
    user_risk_levels    = each.value.user_risk_levels
    # deviceCodeFlow, authenticationTransfer: the policy holds only for a sign-in that comes this way. Left out: for every sign-in.
    authentication_flow_transfer_methods = length(each.value.auth_flows) > 0 ? each.value.auth_flows : null

    applications {
      included_applications = each.value.include_applications
      excluded_applications = each.value.exclude_applications
      included_user_actions = length(each.value.include_user_actions) > 0 ? each.value.include_user_actions : null
    }

    users {
      included_users  = each.value.include_users
      included_groups = each.value.include_groups
      included_roles  = each.value.include_roles
      excluded_users  = each.value.exclude_users
      excluded_groups = local.final_exclude_groups[each.key]
      excluded_roles  = each.value.exclude_roles

      dynamic "excluded_guests_or_external_users" {
        for_each = each.value.exclude_guests == null ? [] : [each.value.exclude_guests]
        content {
          guest_or_external_user_types = excluded_guests_or_external_users.value.guest_or_external_user_types
        }
      }
    }

    dynamic "platforms" {
      for_each = each.value.platforms == null ? [] : [each.value.platforms]
      content {
        included_platforms = platforms.value.include_platforms
        excluded_platforms = lookup(platforms.value, "exclude_platforms", [])
      }
    }

    dynamic "locations" {
      for_each = each.value.locations == null ? [] : [each.value.locations]
      content {
        included_locations = locations.value.include_locations
        excluded_locations = lookup(locations.value, "exclude_locations", [])
      }
    }

    dynamic "devices" {
      for_each = each.value.device_filter == null ? [] : [each.value.device_filter]
      content {
        filter {
          mode = devices.value.mode
          rule = devices.value.rule
        }
      }
    }
  }

  dynamic "grant_controls" {
    for_each = each.value.grant == null ? [] : [each.value.grant]
    content {
      operator                          = grant_controls.value.operator
      built_in_controls                 = lookup(grant_controls.value, "built_in_controls", [])
      authentication_strength_policy_id = lookup(grant_controls.value, "authentication_strength", false) ? "${local.ca_data.strength_id_prefix}${var.authentication_strength_policy_id}" : null
      terms_of_use                      = lookup(grant_controls.value, "terms_of_use", false) ? [var.terms_of_use_id] : []
    }
  }

  dynamic "session_controls" {
    for_each = each.value.session == null ? [] : [each.value.session]
    content {
      sign_in_frequency        = lookup(session_controls.value, "sign_in_frequency_from_data", false) ? local.ca_data.sign_in_frequency.hours : lookup(session_controls.value, "sign_in_frequency", null)
      sign_in_frequency_period = lookup(session_controls.value, "sign_in_frequency_from_data", false) ? local.ca_data.sign_in_frequency.period : lookup(session_controls.value, "sign_in_frequency_period", null)
    }
  }

  lifecycle {
    # Check 3 (and review B1): every policy is report-only until enforce sets var.enforced; enabled is allowed only then.
    precondition {
      condition     = each.value.state == local.desired_state
      error_message = "policy ${each.key}: state is '${each.value.state}', not '${local.desired_state}' (every policy is report-only until enforce; enabled is allowed only with enforced = true, which enforce sets after its gates)."
    }
    # Check 4: the emergency group is excluded from every policy.
    precondition {
      condition     = contains(local.final_exclude_groups[each.key], local.emergency_id)
      error_message = "policy ${each.key}: the emergency-access group ${local.emergency_id} is not in excluded_groups."
    }
    # Check 5 and 6: every exclusion field against its allow list, deny by default; the stamp-admin group is never excluded.
    precondition {
      condition     = length(local.exclusion_violations[each.key]) == 0
      error_message = "policy ${each.key}: exclusion(s) not on the allow list (data/ca-templates.json allowed_exclusions): ${join("; ", local.exclusion_violations[each.key])}"
    }
    # Check 8: the MFA/strength policy covers all users and all resources, with the strength as its only grant control.
    precondition {
      condition     = length(local.a2_violations[each.key]) == 0
      error_message = "policy ${each.key}: section 11 A2 invariant broken: ${join("; ", local.a2_violations[each.key])}"
    }
    # Check 9: the device-class block-all filter is rendered exactly as data writes it (the OR shape).
    precondition {
      condition     = !(each.value.device_class && each.value.device_filter != null) || each.value.device_filter.rule == local.device_rule
      error_message = "policy ${each.key}: the device filter rule differs from the data rendering: expected ${local.device_rule}"
    }
  }
}
