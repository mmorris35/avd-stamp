# Custom authentication strength (design v1k section 11). hashicorp/azuread 3.10.0 has no resource for
# authenticationStrengthPolicy, so this is the one place the stamp uses microsoft/msgraph 0.6.0:
# msgraph_resource (docs/resources/resource.md: url, api_version, body, response_export_values; exports id and
# output). Graph: https://learn.microsoft.com/en-us/graph/api/resources/authenticationstrengthpolicy and
# https://learn.microsoft.com/en-us/graph/api/resources/authenticationmethodmodes (allowedCombinations members).

locals {
  strength_data = jsondecode(file("${path.module}/../../data/auth-strength.json"))
  # A twin fixture (tests only, path locked by the variable validation) replaces the combinations, never the allow list.
  strength_twin = try(jsondecode(file("${path.module}/../../${var.strength_file}")), {})
  strength      = merge(local.strength_data, { for k, v in local.strength_twin : k => v if k != "multifactor_allow_list" })

  optional_inputs = { allow_device_based_push = var.allow_device_based_push }
  optional_combinations = [
    for name, o in local.strength.optional_combinations : name if lookup(local.optional_inputs, o.input, false)
  ]
  allowed_combinations = concat(local.strength.combinations, local.optional_combinations)

  # Every combination must be on the multifactor allow list kept in data (section 11 gate).
  not_allowed = [for c in local.allowed_combinations : c if !contains(local.strength.multifactor_allow_list, c)]
}

resource "msgraph_resource" "strength" {
  url         = local.strength.graph_url
  api_version = "v1.0"

  body = {
    displayName         = local.strength.display_name
    description         = local.strength.description
    allowedCombinations = local.allowed_combinations
  }

  response_export_values = {
    allowed_combinations = "allowedCombinations"
  }

  lifecycle {
    # Graph returns allowedCombinations in its own order, so the provider sees a change on every later plan and sends a
    # PATCH, which Graph refuses for this property (405: "Combinations can only be updated using updateAllowedCombinations
    # action"; L1, 2026-12-23). The combinations are set at create and never patched. The read-back compares the live set
    # with data in any order, so a real difference is still reported; undo and apply again to change them.
    ignore_changes = [body.allowedCombinations]

    precondition {
      condition     = length(local.not_allowed) == 0
      error_message = "authentication strength refused: combination(s) not on the multifactor allow list (data/auth-strength.json): ${join(", ", local.not_allowed)}"
    }
    # Graph refuses a longer description at apply, after other objects are already made; refuse it at plan instead.
    precondition {
      condition     = length(local.strength.description) <= local.strength.max_description_length
      error_message = "authentication strength refused: the description has ${length(local.strength.description)} characters; Graph allows ${local.strength.max_description_length} (data/auth-strength.json)."
    }
    precondition {
      condition     = length(local.allowed_combinations) > 0
      error_message = "authentication strength refused: no allowed combinations."
    }
  }
}
