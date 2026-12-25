# Whose desktop it is, and giving it to somebody else (stamp move-user). Three things name the desktop's user, and stamp plan
# shows exactly these: two role assignments and the session host's assigned user (modules/avd). Terraform is the only writer.
#
# Azure refuses another user for a session host that has one, unless the request carries force=true (rehearsed 2026-12-24 on a
# throwaway pool: HTTP 400 without it, taken with it). What force does to a session that is open is not known. So:
#   - force is asked for only when the desktop changes hands (Resolve-DesktopUserTakeover). From then on it stays asked for on
#     this desktop: taking it away again would be a change of its own, and the next plan would not be empty.
#   - before any apply that sends the assignment, Assert-DesktopUserMayChange reads who has the desktop and whether anybody has
#     a session. A stranger, a session, or an answer that can't be read refuses before anything is changed.
#   - the assignment is applied first, as a stage of its own (Get-DesktopUserStages): when Azure refuses it, both roles are
#     still the old person's. create_before_destroy on the roles would give the same order, but Terraform hands it on to
#     everything they depend on, the virtual machine included, and two of those can't share a name.
#
# What this file reads, and who can edit it (rule 7):
#   data/avd.json (connect_access.desktop_user, connect_access.takeover), data/confirmations.json   reviewed pull request only
#   the values file (desktop_user_*, desktop_user_previous_*, resource_group_name)                  the operator
#   the stamp's current record (state_dir/current.json: the takeover flag)                          the operator
#   ARM (the stamp identity, inside its resource group); Graph (the signed-in admin, move-user only)
Set-StrictMode -Version Latest

function Get-TakeoverRules { return (Get-StampData 'avd').connect_access.takeover }

function Read-DesktopAssignment {
    # Who has the desktop now and how many sessions are on it: @{ there; user; sessions }. there = false when no session host is
    # registered. A read that fails throws: the caller must not take it for "nobody".
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V)
    try {
        $ids = Find-StampAvdResources -Arm $Clients.arm -V $V
        if (-not $ids.host_pool) { return [ordered]@{ there = $false; user = ''; sessions = 0 } }
        $sessionHost = $Clients.arm.GetSessionHost($ids.host_pool, [string] (Get-StampData 'avd').session_host.vm_name)
        if ($null -eq $sessionHost) { return [ordered]@{ there = $false; user = ''; sessions = 0 } }
        $notOpen = @((Get-PowerRules).sessions.not_open)
        $open = @(@($Clients.arm.ListUserSessionStates($ids.host_pool)) | Where-Object { $notOpen -cnotcontains [string] $_ }).Count
        return [ordered]@{ there = $true; user = [string] $sessionHost.assigned_user; sessions = $open }
    } catch {
        Write-StampLog "desktop user: $(Get-ReadFailure -ErrorRecord $_)"
        throw (New-Refusal 'desktop-user-unread' ([string] (Get-TakeoverRules).refusals.unread))
    }
}

function Assert-DesktopUserKnown {
    # The one who has the desktop must be nobody, the person the values file names, or the one it named before. Anybody else was
    # put there by hand, and force would take the desktop from that person.
    param([Parameter(Mandatory)] $Assignment, [Parameter(Mandatory)][hashtable] $V)
    $u = (Get-StampData 'avd').connect_access.desktop_user
    $known = @('') + @([string] $u.upn_values_key, [string] $u.previous_upn_values_key | ForEach-Object { if ($V.ContainsKey($_)) { [string] $V[$_] } })
    if (@($known | Where-Object { $_ -ieq [string] $Assignment.user }).Count -eq 0) { throw (New-Refusal 'desktop-user-stranger' ([string] (Get-TakeoverRules).refusals.stranger)) }
}

function Resolve-DesktopUserTakeover {
    # stamp plan: whether this plan asks Azure to take the desktop from the one who has it.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [AllowNull()] $Current)
    $rules = Get-TakeoverRules
    $key = [string] $rules.record_key
    $asked = ($null -ne $Current -and $Current.ContainsKey($key) -and [bool] $Current[$key])
    if ($null -eq $Current) { return $false }
    $now = Read-DesktopAssignment -Clients $Clients -V $V
    if (-not $now.there) { return $asked }
    Assert-DesktopUserKnown -Assignment $now -V $V
    $changes = ($now.user -and $now.user -ine [string] $V[[string] (Get-StampData 'avd').connect_access.desktop_user.upn_values_key])
    if ($changes) { Write-StampLog ([string] $rules.lines.plan) }
    return ($asked -or $changes)
}

function Get-DesktopUserTakeoverVariables {
    param([Parameter(Mandatory)][bool] $Takeover)
    return [ordered]@{ "TF_VAR_$([string] (Get-TakeoverRules).terraform_variable)" = $(if ($Takeover) { 'true' } else { 'false' }) }
}

function Get-PlannedDesktopUserTakeover {
    # stamp apply: the value the plan record holds. A record from before the key existed refuses: apply never decides it.
    param([Parameter(Mandatory)] $Plan)
    $key = [string] (Get-TakeoverRules).record_key
    if (-not $Plan.Contains($key) -or $null -eq $Plan[$key]) { throw (New-Refusal 'plan-stale' "refused: the plan on record (run $($Plan.run_id)) does not say whether the desktop changes hands; run stamp plan again") }
    return [bool] $Plan[$key]
}

function Test-DesktopUserPlanned {
    # Whether a recorded plan sends the assignment to a desktop that exists: not when the same plan makes or replaces the machine.
    param([AllowNull()][AllowEmptyCollection()] $Changes)
    $rules = Get-TakeoverRules
    $rows = @(@($Changes) | Where-Object { $null -ne $_ })
    $has = { param([string] $Address, [string[]] $Actions) @($rows | Where-Object { [string] $_.address -ceq $Address -and [string] $_.action -cin $Actions }).Count -gt 0 }
    return ((& $has ([string] $rules.assign_address) @('create', 'update', 'replace')) -and -not (& $has ([string] $rules.machine_address) @('create', 'replace')))
}

function Get-DesktopUserNote {
    # The sentence for the plan record's notes when a plan gives a desktop that exists to somebody else. Callers wrap in @().
    param([AllowNull()][AllowEmptyCollection()] $Changes)
    $rules = Get-TakeoverRules
    if (@(@($Changes) | Where-Object { $null -ne $_ -and [string] $_.address -ceq [string] $rules.assign_address -and [string] $_.action -ceq 'update' }).Count -gt 0) { [string] $rules.lines.plan_note }
}

function Assert-DesktopUserMayChange {
    # Directly before the apply, not only at plan: who has the desktop, and nobody is on it.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [AllowNull()][AllowEmptyCollection()] $Changes)
    if (-not (Test-DesktopUserPlanned -Changes $Changes)) { return }
    $now = Read-DesktopAssignment -Clients $Clients -V $V
    if (-not $now.there) { return }
    Assert-DesktopUserKnown -Assignment $now -V $V
    if ([int] $now.sessions -gt 0) { throw (New-Refusal 'desktop-user-session' ([string] (Get-TakeoverRules).refusals.session)) }
}

function Get-DesktopUserStages {
    # The stages stamp apply runs, with the assignment first when the plan sends it to a desktop that exists. Callers wrap in @().
    param([Parameter(Mandatory)] $Stages, [AllowNull()][AllowEmptyCollection()] $Changes)
    if (-not (Test-DesktopUserPlanned -Changes $Changes)) { return @($Stages) }
    $rules = Get-TakeoverRules
    return @([ordered]@{ name = [string] $rules.stage; arguments = @('apply', '-input=false', '-auto-approve', "-target=$([string] $rules.assign_address)"); reason = [string] $rules.stage_reason }) + @($Stages)
}

function Read-AdminFact {
    # One read under the admin's sign-in. $null when it failed: that is "not known", never "no".
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Url, [switch] $List)
    try { return @{ value = $(if ($List) { , @($Client.List($Url) | Where-Object { $null -ne $_ }) } else { $Client.Invoke('GET', $Url, $null) }) } }
    catch { Write-StampLog "move-user: $(Get-ReadFailure -ErrorRecord $_)"; return $null }
}

function Assert-NewDesktopUserReady {
    <#
      .SYNOPSIS
      What the new person needs before the desktop is theirs: a licence for the desktop, or it refuses, and a second factor,
      which is only said (the report is up to 36 hours old). Both are read before anything is said. An admin role then asks for typed words. A read that failed is said and goes on:
      "not known" is not "missing".
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $User)
    $rules = Get-TakeoverRules
    $say = { param([string] $Fact) Write-StampLog ([string] $rules.lines.not_known).Replace('{fact}', [string] $rules.facts[$Fact]) }
    $g = $script:BootstrapGraph
    $id = [string] (Get-LiveField $User 'id')
    $missing = @()

    $licences = Read-AdminFact -Client $Client -Url "$g/users/$id/licenseDetails" -List
    if ($null -eq $licences) { & $say 'licence' }
    else {
        $row = (Get-GateRules).licences.required_service_plans[[string] $rules.licence_plan]
        $good = @([string] $row.service_plan_id) + @($(if ($row.ContainsKey('instead')) { foreach ($p in $row.instead.plans.Values) { [string] $p.service_plan_id } }))
        $has = @(foreach ($l in @($licences.value)) { foreach ($p in @(Get-LiveField $l 'servicePlans')) { if ($null -ne $p -and [string] (Get-LiveField $p 'provisioningStatus') -ceq [string] (Get-GateRules).licences.provisioning_status) { [string] (Get-LiveField $p 'servicePlanId') } } })
        if (@($has | Where-Object { $good -icontains $_ }).Count -eq 0) { $missing += [string] $rules.missing.licence }
    }

    $mfa = Read-AdminFact -Client $Client -Url "$g/reports/authenticationMethods/userRegistrationDetails/$id"
    if ($null -eq $mfa -or $null -eq (Get-LiveField $mfa.value 'isMfaRegistered')) { & $say 'mfa' }
    elseif ((Get-LiveField $mfa.value 'isMfaRegistered') -ne $true) {
        # The report can be more than a day old, so "no" is said and never stops the move by itself.
        if ($missing.Count -gt 0) { $missing += [string] $rules.missing.mfa } else { Write-StampLog "move-user: $([string] $rules.missing.mfa)" }
    }
    # Everything there is to mend in one answer, before any question: nobody mends one thing and then stops at the next.
    if ($missing.Count -gt 0) { throw (New-Refusal 'move-user-not-ready' ([string] $rules.refusals.not_ready).Replace('{missing}', ($missing -join ' '))) }

    # Groups and roles together, sorted here: a request for the roles alone needs a header this client does not send.
    $memberOf = Read-AdminFact -Client $Client -Url "$g/users/$id/transitiveMemberOf" -List
    if ($null -eq $memberOf) { & $say 'roles' }
    elseif (@(@($memberOf.value) | Where-Object { [string] (Get-LiveField $_ '@odata.type') -ceq [string] $rules.role_type }).Count -gt 0) { Confirm-TypedPhrase -Name ([string] $rules.admin_phrase) | Out-Null }
    Write-StampLog ([string] $rules.lines.eligible_not_read)
}

function Invoke-StampMoveUser {
    <#
      .SYNOPSIS
      stamp move-user -To <user name>: checks the new person, asks once, and writes the values file: the two desktop_user keys,
      the old two kept as desktop_user_previous_*. It changes nothing in Azure: stamp plan shows what will change, stamp apply
      does it. The way back is the same command with the old name. No user name goes into the log.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current, [AllowEmptyString()][string] $To)
    $rules = Get-TakeoverRules
    $u = (Get-StampData 'avd').connect_access.desktop_user
    if ($To -notmatch [string] $rules.name_pattern) { throw (New-Refusal 'move-user-name' ([string] (Get-TakeoverRules).refusals.name)) }
    $client = $Clients.bootstrap
    Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $client) -V $V | Out-Null
    $Readback.tenant_id = (Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $client) -TenantId ([string] $V['tenant_id'])).tenant_id
    if ($null -eq $Current) { throw (New-Refusal 'nothing-stamped' 'refused: nothing is stamped (no current record), so there is no desktop to give to anybody') }
    Assert-DesktopUserPresent -V $V

    # The name is looked for among the tenant's users; exactly one, by its user principal name.
    $url = "$script:BootstrapGraph/users?`$filter=userPrincipalName eq '$(ConvertTo-ODataLiteral $To)'&`$select=id,userPrincipalName,userType,accountEnabled"
    $found = @($client.List($url) | Where-Object { $null -ne $_ })
    if ($found.Count -ne 1) { throw (New-Refusal 'move-user-unknown' ([string] (Get-TakeoverRules).refusals.unknown)) }
    $user = $found[0]
    $id = [string] (Get-LiveField $user 'id'); $upn = [string] (Get-LiveField $user 'userPrincipalName')
    if ([string] (Get-LiveField $user 'userType') -cne 'Member' -or $upn.ToUpperInvariant().Contains(([string] $u.guest_marker).ToUpperInvariant())) { throw (New-Refusal 'desktop-user-guest' ([string] (Get-TakeoverRules).refusals.guest)) }
    if ((Get-LiveField $user 'accountEnabled') -ne $true) { throw (New-Refusal 'move-user-off' ([string] (Get-TakeoverRules).refusals.account_off)) }
    if ($id -ieq [string] $V[[string] $u.object_id_values_key]) { Write-StampLog ([string] $rules.lines.same); return }

    $now = Read-DesktopAssignment -Clients $Clients -V $V
    if ($now.there) {
        Assert-DesktopUserKnown -Assignment $now -V $V
        if ([int] $now.sessions -gt 0) { throw (New-Refusal 'desktop-user-session' ([string] (Get-TakeoverRules).refusals.session)) }
    }
    Assert-NewDesktopUserReady -Client $client -User $user
    Confirm-TypedPhrase -Name ([string] $rules.phrase) | Out-Null
    # "Previous" is whoever has the desktop until the next apply: when an earlier move was never applied, that is still the one
    # the values file calls previous, and that name must not be lost.
    $notApplied = ($now.there -and $now.user -and $V.ContainsKey([string] $u.previous_upn_values_key) -and $now.user -ieq [string] $V[[string] $u.previous_upn_values_key] -and $now.user -ine [string] $V[[string] $u.upn_values_key])
    $keys = [ordered]@{
        ([string] $u.previous_object_id_values_key) = [string] $V[[string] $(if ($notApplied) { $u.previous_object_id_values_key } else { $u.object_id_values_key })]
        ([string] $u.previous_upn_values_key)       = [string] $V[[string] $(if ($notApplied) { $u.previous_upn_values_key } else { $u.upn_values_key })]
        ([string] $u.object_id_values_key)          = $id
        ([string] $u.upn_values_key)                = $upn
    }
    try { $null = Set-ValuesFileKeys -Path ([string] $V.values_path) -Keys $keys }
    catch { throw (New-Refusal 'values-not-written' "refused: the values file could not be changed ($($_.Exception.Message -replace '^refused:\s*', '')). The desktop stays as it is") }
    Write-StampLog ([string] $rules.lines.next)
}
