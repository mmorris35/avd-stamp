# Plan-time preconditions (design v1m sections 3.2(c), 3.3, 3.5, 9 and 18.1 D1; job J7 check 1). Every rule is a named
# refusal with an offline twin; every threshold and name comes from data/gates.json. Nothing here writes anything.
#
# What this file reads, and who can edit it (rule 7):
#   data/gates.json, data/breakglass.json, data/ca-templates.json, data/auth-strength.json, data/intune.json
#                                 reviewed pull request only
#   the operator's values file   the operator (never committed); a missing key refuses by name; emergency_group_id is
#                                 cross-checked against the group found by name (J9)
#   az account show              the operator's own CLI sign-in
#   Graph: subscribedSkus, groups and their members, Conditional Access policies, authentication strengths, Intune policies
#                                 the tenant, read through the stamp identity's application permissions
#                                 (data/identity-permissions.json: Organization.Read.All, Group.Read.All, Policy.Read.All,
#                                 DeviceManagementConfiguration.ReadWrite.All)
Set-StrictMode -Version Latest

function Get-GateRules { return (Get-StampData 'gates') }

function Get-RequiredValue {
    # A values key a gate needs; absent or blank is a named refusal (data/gates.json values_keys).
    param([Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][string] $Key)
    if (-not $V.ContainsKey($Key) -or [string]::IsNullOrWhiteSpace([string] $V[$Key])) {
        throw (New-Refusal 'values-missing-key' "refused: the values file has no '$Key' (data/gates.json values_keys)")
    }
    return [string] $V[$Key]
}

function Assert-SignedInAccount {
    # Design 18.1 D1 (the J-carry): the signed-in tenantId AND subscription id both equal the values file, or refuse naming both.
    param([Parameter(Mandatory)] $Arm, [Parameter(Mandatory)][hashtable] $V)
    $wantTenant = Get-RequiredValue -V $V -Key 'tenant_id'
    $wantSub = Get-RequiredValue -V $V -Key 'subscription_id'
    $acct = $Arm.GetAccount()
    if ($null -eq $acct) { throw (New-Refusal 'account-unreadable' 'refused: the signed-in account could not be read (az account show returned nothing); nothing runs against an unknown tenant') }
    $gotTenant = [string] (Get-ReadbackField -Object $acct -Name 'tenantId')
    $gotSub = [string] (Get-ReadbackField -Object $acct -Name 'id')
    $tenantOk = $gotTenant -ieq $wantTenant
    $subOk = $gotSub -ieq $wantSub
    if (-not ($tenantOk -and $subOk)) {
        throw (New-Refusal 'wrong-tenant' "refused: the signed-in account is tenant $gotTenant, subscription $gotSub; the values file names tenant $wantTenant, subscription $wantSub (tenant $(if ($tenantOk) { 'equal' } else { 'DIFFERS' }), subscription $(if ($subOk) { 'equal' } else { 'DIFFERS' })). Design 18.1 D1: sign in to the right tenant and subscription first")
    }
    Write-StampLog 'signed-in account: tenant id and subscription id both equal the values file'
    return [ordered]@{ tenant_id = $gotTenant; subscription_id = $gotSub }
}

function Get-EnabledServicePlans {
    # Service plan names carried by an enabled SKU with units, provisioned (data/gates.json licences). Returns @{ skus; plans }.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Rules)
    $skus = @($Graph.ListSubscribedSkus() | Where-Object { $null -ne $_ })
    $plans = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($sku in $skus) {
        if ([string] (Get-ReadbackField -Object $sku -Name 'capabilityStatus') -cne [string] $Rules.capability_status) { continue }
        $prepaid = Get-ReadbackField -Object $sku -Name 'prepaidUnits'
        if ($null -eq $prepaid -or [int] (Get-ReadbackField -Object $prepaid -Name 'enabled') -le 0) { continue }
        foreach ($sp in @(Get-ReadbackField -Object $sku -Name 'servicePlans')) {
            if ($null -ne $sp -and [string] (Get-ReadbackField -Object $sp -Name 'provisioningStatus') -ceq [string] $Rules.provisioning_status) {
                $null = $plans.Add([string] (Get-ReadbackField -Object $sp -Name 'servicePlanName'))
            }
        }
    }
    return [ordered]@{ skus = $skus.Count; plans = $plans }
}

function Assert-LicencesPresent {
    # Design 9: a missing licence plan refuses by name. NB13: P2 or ID Governance for the PIM role reads.
    param([Parameter(Mandatory)] $Graph)
    $rules = (Get-GateRules).licences
    $have = Get-EnabledServicePlans -Graph $Graph -Rules $rules
    if ($have.skus -eq 0) { throw (New-Refusal 'licence-none' 'refused: subscribedSkus returned no SKU; the tenant holds no licence the stamp can check (data/gates.json licences)') }
    $required = @($rules.required_service_plans.Keys | Sort-Object)
    $missing = @(foreach ($k in $required) { if (-not $have.plans.Contains($k)) { "$k ($($rules.required_service_plans[$k].name))" } })
    if ($missing.Count -gt 0) {
        throw (New-Refusal 'licence-missing' "refused: no enabled SKU with units carries service plan(s) $($missing -join ', ') (data/gates.json licences.required_service_plans; $($have.skus) SKU(s) read)")
    }
    $anyOf = @($rules.any_of_service_plans.plans.Keys | Sort-Object)
    $present = @($anyOf | Where-Object { $have.plans.Contains($_) })
    if ($present.Count -eq 0) {
        throw (New-Refusal 'licence-p2-missing' "refused: none of $($anyOf -join ', ') is present; the break-glass permanent-role read uses the PIM APIs, which need Microsoft Entra ID P2 or Microsoft Entra ID Governance (NB13; data/gates.json licences.any_of_service_plans)")
    }
    Write-StampLog "licences: $($have.skus) SKU(s) read; all $($required.Count) required service plan(s) present; P2 or Governance present ($($present -join ', '))"
}

function Assert-EmergencyGroupReady {
    # Design 3.1 and 9: the emergency group exists, is unique, has at least the data minimum of members, and (J9, J8b owner
    # review point 2) its id equals the values file's emergency_group_id, the id Terraform excludes from every policy: the
    # group found by name and the group the policies exclude must be the same object, or refuse naming both. Returns @{ id; members }.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback)
    $bg = Get-StampData 'breakglass'
    $minimum = [int] (Get-StampData 'ca-templates').emergency_group.minimum_members
    $name = [string] $bg.group_display_name
    $want = Get-RequiredValue -V $V -Key 'emergency_group_id'
    $groups = @($Graph.FindGroupByDisplayName($name))
    if ($groups.Count -eq 0) { throw (New-Refusal 'emergency-group-missing' "refused: no group named '$name' exists; run stamp breakglass -Create under the operator's sign-in first (design 3.1)") }
    if ($groups.Count -gt 1) { throw (New-Refusal 'emergency-group-ambiguous' "refused: $($groups.Count) groups are named '$name'; the emergency group must be unique") }
    $id = [string] (Get-ReadbackField -Object $groups[0] -Name 'id')
    if ($id -ine $want) {
        throw (New-Refusal 'emergency-group-id-mismatch' "refused: the group named '$name' has id $id, but the values file's emergency_group_id is $want; the policies would exclude a group that is not the break-glass group found by name (design 3.1). Fix the values file or the group, then plan again")
    }
    $members = @($Graph.ListGroupMembers($id) | Where-Object { $null -ne $_ })
    if ($members.Count -lt $minimum) { throw (New-Refusal 'emergency-group-short' "refused: the emergency group has $($members.Count) member(s), minimum $minimum (data/ca-templates.json emergency_group)") }
    $Readback.counts.breakglass_members = $members.Count
    Write-StampLog "emergency group: present with $($members.Count) member(s) (minimum $minimum); id $id equals the values file's emergency_group_id"
    return [ordered]@{ id = $id; members = $members }
}

function Assert-OperatorInStampAdminGroup {
    # Design 3.2(b) and 9: the operator's account is a member of the named stamp-admin group.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)][hashtable] $V)
    $groupId = Get-RequiredValue -V $V -Key 'stamp_admin_group_id'
    $operator = Get-RequiredValue -V $V -Key 'operator_user_object_id'
    $group = $Graph.GetGroup($groupId)
    if ($null -eq $group) { throw (New-Refusal 'stamp-admin-group-missing' "refused: no group with id $groupId exists (values stamp_admin_group_id)") }
    $members = @($Graph.ListGroupMembers($groupId) | Where-Object { $null -ne $_ })
    if (@($members | Where-Object { [string] (Get-ReadbackField -Object $_ -Name 'id') -ieq $operator }).Count -eq 0) {
        throw (New-Refusal 'operator-not-stamp-admin' "refused: operator $operator is not a member of the stamp-admin group $groupId ($($members.Count) member(s)); design 3.2(b)")
    }
    Write-StampLog "operator $operator is a member of the stamp-admin group ($($members.Count) member(s))"
}

function Get-StampDisplayNames {
    # Every display name the stamp would create, from the same data the modules render. Callers wrap the result in @().
    $prefix = "$((Get-GateRules).name_conflicts.policy_prefix): "
    $ca = Get-StampData 'ca-templates'; $strength = Get-StampData 'auth-strength'; $intune = Get-StampData 'intune'
    $names = @()
    foreach ($k in ($ca.templates.Keys | Sort-Object)) { $names += , ([ordered]@{ kind = 'conditional-access-policy'; name = "$prefix$($ca.templates[$k].display_name)" }) }
    $names += , ([ordered]@{ kind = 'authentication-strength'; name = [string] $strength.display_name })
    $names += , ([ordered]@{ kind = 'intune-compliance'; name = "$prefix$($intune.compliance.display_name)" })
    foreach ($k in ($intune.settings_catalog.policies.Keys | Sort-Object)) { $names += , ([ordered]@{ kind = 'intune-catalog'; name = "$prefix$($intune.settings_catalog.policies[$k].name)" }) }
    return @($names)
}

function Assert-NoReservedNames {
    # The stamp's name prefix is reserved: apply, undo, readback and verify-clean take every Conditional Access and Intune policy
    # that starts with it as the stamp's own. One that isn't the stamp's is refused by display name before anything changes: left
    # there it stops apply, and stops undo after everything has been made (first live apply, 2026-12-22).
    param([Parameter(Mandatory)] $Graph)
    $prefix = "$((Get-GateRules).name_conflicts.policy_prefix): "
    $ours = @(Get-StampDisplayNames)
    $held = @()
    $held += @($Graph.ListConditionalAccessPolicies() | Where-Object { $null -ne $_ } | ForEach-Object { [ordered]@{ kind = 'conditional-access-policy'; name = [string] (Get-ReadbackField -Object $_ -Name 'displayName') } })
    $held += @($Graph.ListCompliancePolicies() | Where-Object { $null -ne $_ } | ForEach-Object { [ordered]@{ kind = 'intune-compliance'; name = [string] (Get-ReadbackField -Object $_ -Name 'displayName') } })
    $held += @($Graph.ListConfigurationPolicies() | Where-Object { $null -ne $_ } | ForEach-Object { [ordered]@{ kind = 'intune-catalog'; name = [string] (Get-ReadbackField -Object $_ -Name 'name') } })
    $foreign = @($held | Where-Object { $h = $_; $h.name.StartsWith($prefix, [System.StringComparison]::Ordinal) -and @($ours | Where-Object { $_.kind -eq $h.kind -and $_.name -ceq $h.name }).Count -eq 0 })
    if ($foreign.Count -gt 0) { throw (New-Refusal 'reserved-name' "refused: $($foreign.Count) existing polic$(if ($foreign.Count -eq 1) { 'y starts' } else { 'ies start' }) with '$prefix' and the stamp did not make $(if ($foreign.Count -eq 1) { 'it' } else { 'them' }): $(@($foreign | ForEach-Object { "$($_.kind) '$($_.name)'" }) -join '; '). The stamp treats every policy with that start as its own. Rename $(if ($foreign.Count -eq 1) { 'it' } else { 'them' }) (what a policy does isn't changed by its name) and run this again. Nothing was changed. If an older version of the stamp made it, undo with that version") }
}

function Assert-NoNameConflicts {
    # Design 3.5: before the first apply, an existing object carrying a stamp name is a named refusal (never imported).
    param([Parameter(Mandatory)] $Graph, [AllowNull()] $Current)
    if ($null -ne $Current) { Write-StampLog 'name conflicts: something is stamped (current record), so the stamp''s own objects are expected; check skipped'; return }
    $existing = @()
    $existing += @($Graph.ListConditionalAccessPolicies() | ForEach-Object { [ordered]@{ kind = 'conditional-access-policy'; name = [string] (Get-ReadbackField -Object $_ -Name 'displayName') } })
    $existing += @($Graph.ListAuthenticationStrengthPolicies() | ForEach-Object { [ordered]@{ kind = 'authentication-strength'; name = [string] (Get-ReadbackField -Object $_ -Name 'displayName') } })
    $existing += @($Graph.ListCompliancePolicies() | ForEach-Object { [ordered]@{ kind = 'intune-compliance'; name = [string] (Get-ReadbackField -Object $_ -Name 'displayName') } })
    $existing += @($Graph.ListConfigurationPolicies() | ForEach-Object { [ordered]@{ kind = 'intune-catalog'; name = [string] (Get-ReadbackField -Object $_ -Name 'name') } })
    $conflicts = @()
    foreach ($want in @(Get-StampDisplayNames)) {
        if (@($existing | Where-Object { $_.kind -eq $want.kind -and $_.name -ceq $want.name }).Count -gt 0) { $conflicts += "$($want.kind) '$($want.name)'" }
    }
    if ($conflicts.Count -gt 0) { throw (New-Refusal 'name-conflict' "refused: $($conflicts.Count) existing object(s) carry a name the stamp would create and nothing is stamped: $($conflicts -join '; '). Import is never automatic (design 3.5)") }
    Write-StampLog "name conflicts: none ($($existing.Count) existing object(s) compared with $(@(Get-StampDisplayNames).Count) stamp name(s))"
}

function Assert-StateOutsideStamp {
    # J10b 1b (design 3.4): the state account lives in its own resource group, never the stamp's, so undo's destroy can never
    # reach the state it runs from. Equal names (case-insensitive, as ARM compares them) refuse by name. A missing key refuses too.
    param([Parameter(Mandatory)][hashtable] $V)
    $stamp = Get-RequiredValue -V $V -Key 'resource_group_name'
    $state = Get-RequiredValue -V $V -Key ([string] (Get-StampData 'bootstrap').state.values_keys.resource_group)
    if ($state -ieq $stamp) { throw (New-Refusal 'state-group-is-stamp-group' "refused: state_resource_group_name equals resource_group_name ('$stamp'); the state account lives in its own resource group, outside the stamp's (design 3.4), so undo can never destroy the state it runs from") }
    Write-StampLog "state group '$state' is not the stamp group '$stamp'"
    return $state
}

function Invoke-PlanGates {
    # Check 1, in order: the account, the state group outside the stamp (J10b 1b), the licences, the emergency group, the
    # operator, reserved names, name conflicts. Each refuses by name.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current)
    Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null
    Assert-StateOutsideStamp -V $V | Out-Null
    Assert-LicencesPresent -Graph $Clients.graph
    Assert-EmergencyGroupReady -Graph $Clients.graph -V $V -Readback $Readback | Out-Null
    Assert-OperatorInStampAdminGroup -Graph $Clients.graph -V $V
    Assert-NoReservedNames -Graph $Clients.graph
    Assert-NoNameConflicts -Graph $Clients.graph -Current $Current
    $Readback.counts.gates_passed = 6
}
