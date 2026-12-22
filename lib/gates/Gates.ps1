# Plan-time preconditions (design v1m sections 3.2(c), 3.3, 3.5, 9 and 18.1 D1; job J7 check 1). Every rule is a named
# refusal with an offline twin; every threshold and name comes from data/gates.json. Nothing here writes anything.
#
# What this file reads, and who can edit it (rule 7):
#   data/gates.json, data/breakglass.json, data/ca-templates.json, data/auth-strength.json, data/intune.json,
#   data/live-seam.json (the known-unbuilt list), data/identity-fence.json, data/profiles.json (through signers/Signer.ps1)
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

function Get-UnbuiltSignerNames {
    # The signers data/live-seam.json known_unbuilt lists (path signers/<name>.ps1), as names. Callers wrap in @().
    param([Parameter(Mandatory)] $Rules)
    $prefix = [string] $Rules.signer_path_prefix; $suffix = [string] $Rules.signer_path_suffix
    $out = @()
    foreach ($k in @((Get-StampData 'live-seam').known_unbuilt)) {
        $path = [string] (Get-ReadbackField -Object $k -Name 'path')
        if ($path.StartsWith($prefix, [System.StringComparison]::Ordinal) -and $path.EndsWith($suffix, [System.StringComparison]::Ordinal)) { $out += $path.Substring($prefix.Length, $path.Length - $prefix.Length - $suffix.Length) }
    }
    return @($out)
}

function Get-FenceGapsLive {
    # Gate (b): the fence read LIVE through the stamp identity (Policy.Read.All). Drift (N1) and a failed read (N2) refuse here
    # for every profile; what comes back is the list of gap codes (empty when the fence is ON). Returns @{ gaps; status }.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][string] $ServicePrincipalId, [Parameter(Mandatory)] $Readback)
    $gaps = @()
    $ranges = $null
    try { $ranges = @(Get-FenceAllowedRanges -V $V) } catch [StampRefusal] { if ($_.Exception.Reason -eq 'fence-ranges-empty') { $gaps += 'fence-ranges-empty' } else { throw } }
    try {
        $policies = @($Graph.ListConditionalAccessPolicies() | Where-Object { $null -ne $_ })
        $locations = @($Graph.ListNamedLocations() | Where-Object { $null -ne $_ })
        $skus = @($Graph.ListSubscribedSkus() | Where-Object { $null -ne $_ })
    } catch {
        $ex = $_.Exception; while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
        throw (New-Refusal 'fence-unreadable' "refused: the identity location fence could not be read ($($ex.Message)); a failed read is never taken as 'no fence' (N2: Policy.Read.All, data/identity-fence.json graph.permission)")
    }
    $state = Get-FenceState -Policies $policies -Locations $locations -ServicePrincipalId $ServicePrincipalId -AllowedRanges $ranges
    Assert-FenceNoDrift -State $state
    $licensed = Test-WorkloadIdentityLicence -Skus $skus
    foreach ($g in @($state.gaps)) {
        if ($g -eq 'fence-missing' -and -not $licensed) { $gaps += [string] (Get-FenceRules).licence.exception } else { $gaps += $g }
    }
    $Readback.counts.fence_status_on = $(if ($state.status -eq 'on') { 1 } else { 0 })
    Write-StampLog "fence: reads '$($state.status)' (licence $(if ($licensed) { 'present' } else { 'ABSENT' }))$(if ($gaps.Count -gt 0) { "; gap(s): $($gaps -join ', ')" })"
    return [ordered]@{ gaps = @($gaps); status = $state.status }
}

function Assert-FailClosed {
    <#
      .SYNOPSIS
      J11 check 4 (data/gates.json fail_closed): while anything the identity rests on is unbuilt or unproven, every profile
      except the relaxed one is refused by name, naming every gap: (a) the signer the values file names is on the known-unbuilt
      list; (b) the location fence is not ON (read live); (c) the app or its service principal holds any credential beyond this
      machine's signer certificate. The relaxed profile records the gaps as exceptions and proceeds.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [Parameter(Mandatory)] $Identity)
    $rules = (Get-GateRules).fail_closed
    $profileName = [string] $V.profile
    $relaxed = ($profileName -ceq [string] $rules.relaxed_profile)
    $gaps = @()
    # (a) the signer this run uses: the one the values file names (else the bootstrap default), allowed for the profile and built
    $unbuilt = @(Get-UnbuiltSignerNames -Rules $rules)
    $signer = [string] $(if ($V.ContainsKey('signer') -and $V['signer']) { $V['signer'] } else { (Get-StampData 'bootstrap').default_signer })
    $signerOk = @(Get-AllowedSignerNames -ProfileName $profileName) -ccontains $signer -and $unbuilt -cnotcontains $signer
    if (-not $signerOk) { $gaps += 'signer-unbuilt' }
    Write-StampLog "signer '$signer' for profile '$profileName': $(if ($signerOk) { 'usable' } else { "not usable: not allowed for the profile, or listed unbuilt ($($rules.unbuilt_list))" })"
    # (b) the fence
    $fence = Get-FenceGapsLive -Graph $Clients.graph -V $V -ServicePrincipalId ([string] $Identity.service_principal_id) -Readback $Readback
    $gaps += @($fence.gaps)
    # (c) the credentials: exactly this machine's signer certificate, and nothing else anywhere (lib/identity/Bootstrap.ps1)
    $credentials = $Identity.credentials
    $Readback.counts.identity_extra_credentials = [int] $credentials.extra
    if ([int] $credentials.extra -gt 0) { $gaps += 'identity-extra-credential' }
    Write-StampLog "identity credentials: $($credentials.total) in all, $($credentials.extra) beyond this machine's signer certificate$(if ($credentials.kinds.Count -gt 0) { " ($($credentials.kinds -join ', '))" })"
    foreach ($g in $gaps) { if (@($Readback.exceptions) -cnotcontains $g) { $Readback.exceptions = @($Readback.exceptions) + @($g) } }
    if ($gaps.Count -eq 0) { Write-StampLog "fail-closed: no gap (signer built, fence on, credentials exact)"; return }
    if ($relaxed) { Write-StampLog "fail-closed: profile '$profileName' is the relaxed profile ($($rules.relaxed_profile)); $($gaps.Count) gap(s) recorded as EXCEPTIONS and the plan proceeds: $($gaps -join ', ')"; return }
    throw (New-Refusal ([string] $rules.refusal) "refused: profile '$profileName' is not the relaxed profile ($($rules.relaxed_profile)) and $($gaps.Count) gap(s) stand: $($gaps -join ', ') (data/gates.json fail_closed; design 14 [J2], 15.3). Nothing but personal-research proceeds while the TPM signer is unproven, the identity location fence is not on, or the app holds a credential beyond this machine's")
}

function Invoke-PlanGates {
    # Check 1, in order: the account, the state group outside the stamp (J10b 1b), the licences, the emergency group, the
    # operator, name conflicts, then (J11) the fail-closed gate over the identity stamp plan resolved. Each refuses by name.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current, [Parameter(Mandatory)] $Identity)
    Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null
    Assert-StateOutsideStamp -V $V | Out-Null
    Assert-LicencesPresent -Graph $Clients.graph
    Assert-EmergencyGroupReady -Graph $Clients.graph -V $V -Readback $Readback | Out-Null
    Assert-OperatorInStampAdminGroup -Graph $Clients.graph -V $V
    Assert-NoNameConflicts -Graph $Clients.graph -Current $Current
    Assert-FailClosed -Clients $Clients -V $V -Readback $Readback -Identity $Identity
    $Readback.counts.gates_passed = 7
}
