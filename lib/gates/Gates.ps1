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
#   the leftover-device gate (C2): data/avd.json session_host.vm_name and data/gates.json vm_name_device (reviewed pull
#                                 request only); data/bootstrap.json permission_profile and data/identity-permissions.json
#                                 (reviewed pull request only) decide whether the identity may read devices at all;
#                                 ARM: the tagged resources of the stamp's resource group; Graph: GET /devices by
#                                 displayName (Device.Read.All, already in the product profile). Read only: the stamp
#                                 holds no permission to delete a device and gets none here.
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

function Read-SignedInAccount {
    # Who is signed in with the CLI, for a caller that goes on without a sign-in: @{ state; account }. 'out' only when the
    # CLI says that nobody is; any other failure is 'unread', which says nothing about the person.
    param([Parameter(Mandatory)] $Client)
    try { return [ordered]@{ state = 'read'; account = (New-BootstrapAccountReader -Client $Client).GetAccount() } }
    catch {
        $ex = $_.Exception
        while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
        if ($ex -is [StampRefusal] -and [string] $ex.Reason -ceq 'operator-not-signed-in') { return [ordered]@{ state = 'out'; account = $null } }
        Write-StampLog "signed-in account: $(Get-ReadFailure -ErrorRecord $_)"
        return [ordered]@{ state = 'unread'; account = $null }
    }
}

function Write-SignedInAccount {
    # Who is signed in, for the page's top line: a progress event and nothing else (no log line, no read-back: it is a name).
    # The names are the CLI's own; an older CLI has no tenant name. $null for -Account: nobody is signed in.
    param([AllowNull()] $Account, [Parameter(Mandatory)][hashtable] $V)
    $kind = [string] (Get-StampData 'terraform').progress.account_kind
    if ($null -eq $Account) { Write-StampProgress -Kind $kind -Id 'operator' -State out; return }
    $read = { param($From, [string[]] $Names) foreach ($n in $Names) { $x = [string] (Get-ReadbackField -Object $From -Name $n); if ($x) { return $x } }; return '' }
    $who = Get-ReadbackField -Object $Account -Name 'user'
    $user = $(if ($null -ne $who) { & $read $who @('name') } else { '' })
    $fits = (& $read $Account @('tenantId')) -ieq [string] $V['tenant_id'] -and (& $read $Account @('id')) -ieq [string] $V['subscription_id']
    $desktopUser = [string] $V['desktop_user_upn']
    Write-StampProgress -Kind $kind -Id 'operator' -State $(if ($fits) { 'in' } else { 'wrong' }) -More ([ordered]@{ user = $user; tenant = (& $read $Account @('tenantDisplayName', 'tenantDefaultDomain')); desktop_user = $(if ($user -and $desktopUser -and $user -ine $desktopUser) { $desktopUser } else { '' }); shared_folder = (-not (Get-StampAzureFolder).own) })
}

function Assert-SignedInAccount {
    # Design 18.1 D1 (the J-carry): the signed-in tenantId AND subscription id both equal the values file, or refuse naming both.
    param([Parameter(Mandatory)] $Arm, [Parameter(Mandatory)][hashtable] $V)
    $wantTenant = Get-RequiredValue -V $V -Key 'tenant_id'
    $wantSub = Get-RequiredValue -V $V -Key 'subscription_id'
    $acct = $Arm.GetAccount()
    if ($null -eq $acct) { throw (New-Refusal 'account-unreadable' 'refused: the signed-in account could not be read (az account show returned nothing); nothing runs against an unknown tenant') }
    Write-SignedInAccount -Account $acct -V $V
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
    # The ids of the service plans an enabled SKU with units carries, provisioned (data/gates.json licences). Ids, because
    # Microsoft's own list spells one plan's name in several ways. Returns @{ skus; plans }.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Rules)
    $skus = @($Graph.ListSubscribedSkus() | Where-Object { $null -ne $_ })
    $plans = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($sku in $skus) {
        if ([string] (Get-ReadbackField -Object $sku -Name 'capabilityStatus') -cne [string] $Rules.capability_status) { continue }
        $prepaid = Get-ReadbackField -Object $sku -Name 'prepaidUnits'
        if ($null -eq $prepaid -or [int] (Get-ReadbackField -Object $prepaid -Name 'enabled') -le 0) { continue }
        foreach ($sp in @(Get-ReadbackField -Object $sku -Name 'servicePlans')) {
            if ($null -ne $sp -and [string] (Get-ReadbackField -Object $sp -Name 'provisioningStatus') -ceq [string] $Rules.provisioning_status) {
                $null = $plans.Add([string] (Get-ReadbackField -Object $sp -Name 'servicePlanId'))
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
    $missing = @(foreach ($k in $required) {
            $row = $rules.required_service_plans[$k]
            $does = [ordered]@{ $k = [string] $row.service_plan_id }
            if ($row.ContainsKey('instead')) { foreach ($o in @($row.instead.plans.Keys | Sort-Object)) { $does[$o] = [string] $row.instead.plans[$o].service_plan_id } }   # another plan that Microsoft accepts for the same thing
            if (@($does.Values | Where-Object { $have.plans.Contains($_) }).Count -eq 0) { "$($does.Keys -join ' or ') ($($row.name))" }
        })
    if ($missing.Count -gt 0) {
        throw (New-Refusal 'licence-missing' "refused: no enabled SKU with units carries service plan(s) $($missing -join ', ') (data/gates.json licences.required_service_plans; $($have.skus) SKU(s) read)")
    }
    $anyOf = @($rules.any_of_service_plans.plans.Keys | Sort-Object)
    $present = @($anyOf | Where-Object { $have.plans.Contains([string] $rules.any_of_service_plans.plans[$_].service_plan_id) })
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

function Get-VmNameDevices {
    # The Entra devices carrying the session host's name (data/avd.json session_host.vm_name), for the plan gate and
    # verify-clean. Returns @{ checked; name; devices }. checked is $false, with the data "not checked" line logged, when the
    # identity's permission profile (data/bootstrap.json permission_profile) does not hold the permission the read needs
    # (data/gates.json vm_name_device.permission): the fleet-test profile. A read that FAILS is an error and propagates; it
    # is never read as "none". Only an exact name counts (as Graph's eq compares it, without regard to case): another
    # machine's longer name is not this VM's.
    param([Parameter(Mandatory)] $Graph, [string] $PermissionProfile = ([string] (Get-StampData 'bootstrap').permission_profile))
    $rules = (Get-GateRules).vm_name_device
    $name = [string] (Get-StampData 'avd').session_host.vm_name
    $permission = [string] $rules.permission
    if (@((Get-IdentityProfile -Name $PermissionProfile).Graph | Where-Object { [string] $_.name -ceq $permission }).Count -eq 0) {
        Write-StampLog ([string] $rules.not_checked_line).Replace('{name}', $name).Replace('{profile}', $PermissionProfile).Replace('{permission}', $permission)
        return [ordered]@{ checked = $false; name = $name; devices = @() }
    }
    $devices = @($Graph.FindDevicesByDisplayName($name) | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'displayName') -ieq $name })
    return [ordered]@{ checked = $true; name = $name; devices = $devices }
}

function Assert-VmNameDeviceFree {
    # C2 (Learn, data/gates.json vm_name_device.learn): a VM can't join Microsoft Entra while a device has its name, and
    # deleting a VM leaves its device behind. So before a plan that would make the VM: if NO VM with the data name carries the
    # stamp tag in the resource group and Graph holds a device with that displayName, refuse by name, saying what to check
    # and where to delete it. If the VM exists the device is its own: logged, not refused. The stamp never deletes a device.
    # Returns $true when the check ran, $false when it was skipped (not checked).
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Arm, [Parameter(Mandatory)][hashtable] $V, [string] $PermissionProfile = ([string] (Get-StampData 'bootstrap').permission_profile))
    $gates = Get-GateRules
    $rules = $gates.vm_name_device
    $read = Get-VmNameDevices -Graph $Graph -PermissionProfile $PermissionProfile
    if (-not $read.checked) { return $false }
    $name = [string] $read.name
    $rg = Get-RequiredValue -V $V -Key 'resource_group_name'
    $type = [string] $gates.enforce.vm_device.resource_type
    $vms = @($Arm.ListStampResources($rg, [string] $gates.verify_clean.tag_key) | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'type') -ieq $type -and (([string] (Get-ReadbackField -Object $_ -Name 'id')) -split '/')[-1] -ieq $name })
    $count = @($read.devices).Count
    $fill = { param([string] $text) $text.Replace('{name}', $name).Replace('{count}', [string] $count).Replace('{resource_group}', $rg) }
    if ($vms.Count -gt 0) { Write-StampLog (& $fill ([string] $rules.vm_present_line)); return $true }
    if ($count -gt 0) { throw (New-Refusal 'vm-name-device-exists' (& $fill ([string] $rules.refusal))) }
    Write-StampLog (& $fill ([string] $rules.none_line))
    return $true
}

function Assert-DesktopUserPresent {
    # A1: stamp plan needs the desktop's user (object id and user name) and the Azure Virtual Desktop service principal,
    # which stamp bootstrap writes into the values file. One absent: refuse by name and say to run bootstrap again.
    param([Parameter(Mandatory)][hashtable] $V)
    $c = (Get-StampData 'avd').connect_access
    $keys = @([string] $c.desktop_user.object_id_values_key, [string] $c.desktop_user.upn_values_key, [string] $c.avd_service_principal.values_key)
    $missing = @($keys | Where-Object { -not $V.ContainsKey($_) -or [string]::IsNullOrWhiteSpace([string] $V[$_]) })
    if ($missing.Count -gt 0) { throw (New-Refusal 'desktop-user-missing' "refused: the values file has no $($missing -join ', '): nobody could open the desktop. Run stamp bootstrap again; it finds and writes them") }
    $upn = [string] $V[[string] $c.desktop_user.upn_values_key]
    if ($upn.ToUpperInvariant().Contains(([string] $c.desktop_user.guest_marker).ToUpperInvariant())) { throw (New-Refusal 'desktop-user-guest' "refused: the values file's $($c.desktop_user.upn_values_key) is a guest's user name; the desktop's user must be a member of this tenant") }
}

function Invoke-PlanGates {
    # Check 1, in order: the account, the state group outside the stamp (J10b 1b), the licences, the emergency group, the
    # operator, the device group, name conflicts, the leftover device (C2). Each refuses by name.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current)
    Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null
    Assert-StateOutsideStamp -V $V | Out-Null
    Assert-LicencesPresent -Graph $Clients.graph
    Assert-EmergencyGroupReady -Graph $Clients.graph -V $V -Readback $Readback | Out-Null
    Assert-OperatorInStampAdminGroup -Graph $Clients.graph -V $V
    Assert-DeviceGroupIsTheDesktops -Graph $Clients.graph -V $V
    Assert-NoNameConflicts -Graph $Clients.graph -Current $Current
    $deviceChecked = Assert-VmNameDeviceFree -Graph $Clients.graph -Arm $Clients.arm -V $V
    $Readback.counts.gates_passed = 7 + [int] [bool] $deviceChecked
}
