output "compliance_policy_name" {
  description = "Display name of the compliance policy."
  value       = local.compliance_body.displayName
}

output "compliance_policy_id" {
  description = "Graph id of the compliance policy."
  value       = msgraph_resource.compliance[local.compliance_shape].id
}

output "compliance_values" {
  description = "The compliance setting values as planned (data defaults with the input overrides), for the read-back and the tests."
  value       = local.compliance_values
}

output "compliance_left_out" {
  description = "The compliance settings left out of the policy for this profile (data/intune.json compliance.left_out), sorted."
  value       = local.left_out_keys
}

output "catalog_policy_ids" {
  description = "Graph ids of the settings-catalog policies, keyed by data name."
  value       = { for k, r in msgraph_resource.catalog : k => r.id }
}

output "catalog_policy_names" {
  description = "Names of the settings-catalog policies, keyed by data name."
  value       = { for k, b in local.catalog_bodies : k => b.name }
}

output "assignment_state" {
  description = "Every Intune object's assignment state after Terraform's own step (stamp workstation assigns them next): data/intune.json assignment.state_until_enforce (Intune has no report-only state; enforce assigns)."
  value       = local.assignment.state_until_enforce
}

output "assignment_urls" {
  description = "The URL enforce (J7) posts each assignment body to, keyed by object (compliance, then the catalog names)."
  value = merge(
    { compliance = "${local.graph.compliance.url}/${msgraph_resource.compliance[local.compliance_shape].id}/${local.assignment.action}" },
    { updates = "${local.graph.compliance.url}/${msgraph_resource.updates.id}/${local.assignment.action}" },
    { for k, r in msgraph_resource.catalog : k => "${local.graph.settings_catalog.url}/${r.id}/${local.assignment.action}" },
  )
}

output "assignment_body" {
  description = "The one assignment body enforce posts: the stamp's device group as the only target, from the input."
  value       = local.assignment_body
}

output "assigned_count" {
  description = "Assignments made by this module: always zero (check 6)."
  value       = 0
}

output "installer_sha256" {
  description = "The pinned Win32 installer sha256 the app job checks before upload (null until given)."
  value       = var.installer_sha256
}
