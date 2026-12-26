# Undo and verify-clean (design v1m section 3.3, W4; reviews B1 and B3; job J7 checks 4, 4b, 5, 6). Undo is the reverse of
# enforce, ordered per the Learn cite in data/gates.json undo: Terraform (the only writer of CA state) applies the CA stage
# with the enforced flag off, the stamped policies read back report-only and the record is updated, THEN Security Defaults is restored from its write-once record and read back (restore-before-destroy, J6),
# then the Intune assignments are removed, then terraform destroy runs in stages with the AVD resources last. The
# break-glass group and its accounts are never touched. The "what protection remains" print comes BEFORE the destroy
# confirmation; if neither Conditional Access MFA outside the stamp nor Security Defaults would remain, the extra typed
# phrase is required or nothing is destroyed.
#
# What this file reads, and who can edit it (rule 7):
#   data/gates.json, data/confirmations.json, data/singletons.json, data/ca-templates.json, data/intune.json, data/profiles.json
#                                 reviewed pull request only
#   the operator's values file (resource_group_name, profile)   the operator
#   typed phrases                the operator at the keyboard
#   Graph, ARM and the state storage account through the stamp identity
#   verify-clean's leftover-device line (C3): data/avd.json session_host.vm_name, data/gates.json vm_name_device, and Graph
#                                 GET /devices by displayName (read only; lib/gates/Gates.ps1 Get-VmNameDevices)
Set-StrictMode -Version Latest

function Invoke-Undo {
    # Runs inside the state firewall after the typed tenant pair. Order and refusals as above.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [Parameter(Mandatory)] $Current, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir, [scriptblock] $Reader)
    $gates = Get-GateRules
    $graph = $Clients.graph
    $reportOnly = [string] (Get-StampData 'ca-templates').state.report_only

    # 4b / W4: the print BEFORE the confirmation, from reads (a missing record refuses here, before anything changes).
    $protection = Get-ProtectionRemaining -Graph $graph -Storage $Clients.storage -Account $Account -Readback $Readback
    if (-not $protection.mfa_remains) {
        Write-StampLog 'undo would leave this tenant with neither Conditional Access MFA nor Security Defaults: the extra phrase is required'
        Confirm-TypedPhrase -Name ([string] $gates.undo.protection.no_mfa_phrase) -Reader $Reader -Note ([string] $protection.changes_line) | Out-Null
    }
    Confirm-TypedPhrase -Name 'undo' -Reader $Reader -Note ([string] $protection.changes_line) | Out-Null
    # J10b N2 / 1b: what undo never touches, said before anything changes: break-glass, the stamp-admin and device groups, the
    # state resource group and account (none is in Terraform state; the destroy stages name module targets only).
    Write-StampLog "undo: never touched: break-glass group and accounts; stamp-admin and device groups; the stamp's resource group itself (emptied, not deleted); state resource group '$(Get-RequiredValue -V $V -Key ([string] (Get-StampData 'bootstrap').state.values_keys.resource_group))' and account '$Account'"
    $profileRow = Get-ProfileSettings -ProfileName $V.profile
    if ($profileRow.ContainsKey('undo_extra_phrase') -and $profileRow.undo_extra_phrase) { Confirm-TypedPhrase -Name ([string] $profileRow.undo_extra_phrase) -Reader $Reader | Out-Null }

    # Step 1: every stamped policy back to report-only through Terraform (the enforced flag off), read back, and the record
    # updated so a crash after this step leaves a record that matches the tenant.
    $policies = @(Get-StampCaPolicies -Graph $graph)
    $toRevert = @($policies | Where-Object { [string] (Get-ReadbackField -Object $_ -Name 'state') -ne $reportOnly })
    # With nothing to revert the stage is not run: it would first create whatever a failed apply never made, and fail again there.
    if ($toRevert.Count -gt 0) {
        try { $reverted = $Clients.terraform.Apply([string] $Current.applied_run_id, @(Get-CaStateStage), (Get-CaEnforcedTerraformVariables -Enforced $false), @()) }   # @(): no delete or replace is allowed here
        catch {
            # The person learns what protects the tenant right now, read again, before the cause. A read that fails says so.
            $on = 'an unknown number'; $total = $policies.Count; $sd = 'not known'
            try { $live = @(Get-StampCaPolicies -Graph $graph); $total = $live.Count; $on = [string] @($live | Where-Object { [string] (Get-ReadbackField -Object $_ -Name 'state') -ne $reportOnly }).Count } catch { Write-Debug 'the sign-in rules could not be read again' }
            try { $sd = $(if (Get-SingletonCurrentValue -Graph $graph -Def (Get-StampData 'singletons').singletons.securityDefaults) { 'on' } else { 'off' }) } catch { Write-Debug 'Security Defaults could not be read' }
            Write-StampLog ([string] $gates.undo.revert_failed_line).Replace('{on}', $on).Replace('{total}', [string] $total).Replace('{security_defaults}', $sd)
            throw
        }
        $Readback.counts.resources_changed = [int] $reverted.resources_changed
    }
    $after = @(Get-StampCaPolicies -Graph $graph)
    $still = @($after | Where-Object { [string] (Get-ReadbackField -Object $_ -Name 'state') -ne $reportOnly })
    if ($still.Count -gt 0) { throw (New-Refusal 'ca-report-only-readback' "refused: $($still.Count) stamped polic$(if ($still.Count -eq 1) { 'y does' } else { 'ies do' }) not read back report-only; Security Defaults is not restored and nothing is destroyed") }
    foreach ($p in $after) { $Readback.objects += , ([ordered]@{ id = [string] (Get-ReadbackField -Object $p -Name 'id'); type = 'ca-policy'; state = 'report-only' }) }
    $Readback.counts.ca_policies_report_only = $after.Count
    if (Test-StampEnforced -Current $Current) {
        $Current['enforced'] = $false
        Write-JsonFile -Path (Join-Path $StateDir 'current.json') -Value $Current
    }
    Write-StampLog "undo: $($toRevert.Count) polic$(if ($toRevert.Count -eq 1) { 'y' } else { 'ies' }) returned to report-only through Terraform; $($after.Count) read back report-only"

    # Step 2: Security Defaults restored from the record and read back (J6 restore-before-destroy; refuses by name).
    $singletons = Get-StampData 'singletons'
    foreach ($id in @($Current.changed_singletons)) {
        $defs = @($singletons.singletons.Values | Where-Object { [string] $_.object_id -eq [string] $id })
        if ($defs.Count -ne 1) { throw (New-Refusal 'singleton-unknown' "refused: current.json names singleton '$id' but data/singletons.json has $($defs.Count) definition(s) for it") }
        Restore-Singleton -Graph $graph -Storage $Clients.storage -Account $Account -Def $defs[0] -Readback $Readback
    }

    # Step 3: the Intune assignments removed (the assign action with an empty set), read back unassigned.
    $empty = @{ assignments = @() }
    $compliance = @($graph.ListCompliancePolicies() | Where-Object { $null -ne $_ -and (Test-StampPolicyName -Kind 'intune-compliance' -Name (Get-ReadbackField -Object $_ -Name 'displayName')) })
    $catalog = @($graph.ListConfigurationPolicies() | Where-Object { $null -ne $_ -and (Test-StampPolicyName -Kind 'intune-catalog' -Name (Get-ReadbackField -Object $_ -Name 'name')) })
    $assignedBefore = @(@($compliance) + @($catalog) | Where-Object { @(Get-ReadbackField -Object $_ -Name 'assignments' | Where-Object { $null -ne $_ }).Count -gt 0 })
    foreach ($p in $compliance) { if (@(Get-ReadbackField -Object $p -Name 'assignments' | Where-Object { $null -ne $_ }).Count -gt 0) { $null = $graph.AssignCompliancePolicy([string] (Get-ReadbackField -Object $p -Name 'id'), $empty) } }
    foreach ($p in $catalog) { if (@(Get-ReadbackField -Object $p -Name 'assignments' | Where-Object { $null -ne $_ }).Count -gt 0) { $null = $graph.AssignConfigurationPolicy([string] (Get-ReadbackField -Object $p -Name 'id'), $empty) } }
    # Only "unassigned" is asked before the destroy. Settings that differ from data (a half-made policy, a value Graph writes in
    # another form) are about to be deleted with the policy; refusing on them would leave everything else running.
    $now = @($graph.ListCompliancePolicies() | Where-Object { $null -ne $_ -and (Test-StampPolicyName -Kind 'intune-compliance' -Name (Get-ReadbackField -Object $_ -Name 'displayName')) })
    $now += @($graph.ListConfigurationPolicies() | Where-Object { $null -ne $_ -and (Test-StampPolicyName -Kind 'intune-catalog' -Name (Get-ReadbackField -Object $_ -Name 'name')) })
    $assigned = @($now | Where-Object { -not (Test-IntuneAssignments -Assignments (Get-ReadbackField -Object $_ -Name 'assignments')) })
    foreach ($p in $now) { $Readback.objects += , ([ordered]@{ id = [string] (Get-ReadbackField -Object $p -Name 'id'); type = 'intune-policy'; state = $(if ($assigned -contains $p) { 'left' } else { 'OK' }) }) }
    $Readback.counts.intune_policies_assigned = $assigned.Count
    if ($assigned.Count -gt 0) { throw (New-Refusal 'intune-unassign-readback' "refused: $($assigned.Count) Intune polic$(if ($assigned.Count -eq 1) { 'y' } else { 'ies' }) still read back assigned; nothing is destroyed") }
    Write-StampLog "undo: $($assignedBefore.Count) Intune assignment set(s) removed; $($compliance.Count + $catalog.Count) object(s) read back unassigned"

    # Step 3b: the programs stamp app put into Intune (lib/App.ps1), before the desktop goes.
    Remove-StampAppsForUndo -Apps $Clients.apps -GroupId (Get-RequiredValue -V $V -Key 'device_group_id')

    # Step 4: terraform destroy in the data stages (identity first, everything else with AVD last).
    $stages = @(foreach ($st in @($gates.undo.destroy_stages)) { [ordered]@{ name = [string] $st.name; arguments = @('destroy', '-input=false', '-auto-approve') + @($st.targets | ForEach-Object { "-target=$_" }); reason = [string] $st.reason } })
    # B: a destroy stage that fails says what to do, in one line worded in data: which stage stopped, that no later stage ran,
    # and that the way on is stamp undo again (the record is still there), not cycle.ps1, which would apply first.
    try { $destroyed = $Clients.terraform.Destroy($stages) }
    catch { Write-StampLog ([string] $gates.undo.destroy_stage_failed_line).Replace('{stage}', (Get-FailedStageName -Exception $_.Exception)); throw }
    $Readback.counts.resources_changed += [int] $destroyed.resources_changed
    Remove-StampRecord -StateDir $StateDir
    Write-StampLog "undo: destroy ran in $($stages.Count) stage(s): $(@($stages | ForEach-Object { $_.name }) -join ', ')"

    # Check 6: the print again, after undo, from the read-back.
    Get-ProtectionRemaining -Graph $graph -Storage $Clients.storage -Account $Account -Readback $Readback -AfterUndo | Out-Null
}

function Invoke-VerifyClean {
    # Check 5: 0 stamp objects remain in Graph and ARM, polled to the data cap (eventual consistency); an error is never read
    # as empty (it propagates as an error); the break-glass group and its accounts are excluded and named as kept.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback)
    $rules = (Get-GateRules).verify_clean
    $rg = Get-RequiredValue -V $V -Key 'resource_group_name'
    $tag = [string] $rules.tag_key
    $cap = [timespan]::FromMinutes([double] $rules.wait_minutes)
    $poll = [int] $rules.poll_seconds
    $clock = $Clients.clock
    $started = [datetime] $clock.Now()
    $polls = 0
    $left = @(); $resources = @()
    while ($true) {
        $polls++
        $left = @($Clients.graph.ListStampObjects() | Where-Object { $null -ne $_ })
        $left += @(Get-StampApps -Apps $Clients.apps | ForEach-Object { [ordered]@{ id = [string] (Get-ReadbackField -Object $_ -Name 'id'); type = 'win32LobApp' } })
        $resources = @($Clients.arm.ListStampResources($rg, $tag) | Where-Object { $null -ne $_ })
        if ($left.Count -eq 0 -and $resources.Count -eq 0) { break }
        $elapsed = ([datetime] $clock.Now()) - $started
        if ($elapsed -ge $cap) { break }
        Write-StampLog "verify-clean: $($left.Count) Graph object(s) and $($resources.Count) tagged resource(s) still listed (poll $polls, $([int] $elapsed.TotalSeconds) s of $([int] $cap.TotalSeconds) s); listings are eventually consistent, waiting"
        $clock.Sleep($poll)
    }
    foreach ($o in $left) { $Readback.objects += , ([ordered]@{ id = [string] (Get-ReadbackField -Object $o -Name 'id'); type = [string] (Get-ReadbackField -Object $o -Name 'type'); state = 'left' }) }
    foreach ($r in $resources) { $Readback.objects += , ([ordered]@{ id = (([string] (Get-ReadbackField -Object $r -Name 'id')) -split '/')[-1]; type = [string] (Get-ReadbackField -Object $r -Name 'type'); state = 'left' }) }
    # Kept on purpose, named: the break-glass group and its accounts (never the stamp's to delete).
    $bg = Get-StampData 'breakglass'
    $groups = @($Clients.graph.FindGroupByDisplayName([string] $bg.group_display_name) | Where-Object { $null -ne $_ })
    $kept = 0
    if ($groups.Count -eq 1) {
        $gid = [string] (Get-ReadbackField -Object $groups[0] -Name 'id')
        $members = @($Clients.graph.ListGroupMembers($gid) | Where-Object { $null -ne $_ })
        $kept = 1 + $members.Count
        $Readback.objects += , ([ordered]@{ id = $gid; type = 'breakglass-group'; state = 'kept' })
        foreach ($m in $members) { $Readback.objects += , ([ordered]@{ id = [string] (Get-ReadbackField -Object $m -Name 'id'); type = 'breakglass-account'; state = 'kept' }) }
    }
    $Readback.counts.breakglass_kept = $kept
    Write-StampLog "verify-clean: kept on purpose (never touched): break-glass group and accounts, $kept object(s)"
    # J10b N2 and 1b: the stamp-admin and device groups (data/bootstrap.json groups) and the state group and account (the values
    # file) live outside Terraform state like break-glass; never the stamp's to delete, named as kept.
    $bootstrap = Get-StampData 'bootstrap'
    $groupsKept = 0
    foreach ($key in 'stamp_admin', 'device') {
        $g = @($Clients.graph.FindGroupByDisplayName([string] $bootstrap.groups[$key].display_name) | Where-Object { $null -ne $_ })
        if ($g.Count -eq 1) { $groupsKept++; $Readback.objects += , ([ordered]@{ id = [string] (Get-ReadbackField -Object $g[0] -Name 'id'); type = "$($key.Replace('_', '-'))-group"; state = 'kept' }) }
    }
    $Readback.counts.groups_kept = $groupsKept
    $stateGroup = Get-RequiredValue -V $V -Key ([string] $bootstrap.state.values_keys.resource_group)
    $stateAccount = Get-RequiredValue -V $V -Key ([string] $bootstrap.state.values_keys.account)
    $Readback.objects += , ([ordered]@{ id = $rg; type = 'stamp-resource-group'; state = 'kept' })
    $Readback.objects += , ([ordered]@{ id = $stateGroup; type = 'state-resource-group'; state = 'kept' })
    $Readback.objects += , ([ordered]@{ id = $stateAccount; type = 'state-storage-account'; state = 'kept' })
    $Readback.counts.state_kept = 2
    Write-StampLog "verify-clean: kept on purpose (never touched): stamp-admin and device groups, $groupsKept object(s); state resource group and storage account, 2 object(s); the stamp's resource group '$rg' itself (bootstrap made it; the identity's roles sit on it)"
    # C3: a device still carrying the session host's name is named, with what to do before the next stamp. It is kept (the
    # stamp never deletes a device), not counted in objects_left, and does not change the exit code.
    $leftover = Get-VmNameDevices -Graph $Clients.graph
    if ($leftover.checked) {
        foreach ($d in @($leftover.devices)) { $Readback.objects += , ([ordered]@{ id = [string] (Get-ReadbackField -Object $d -Name 'id'); type = 'leftover-device'; state = 'kept' }) }
        $Readback.counts.leftover_devices = @($leftover.devices).Count
        $deviceRules = (Get-GateRules).vm_name_device
        $line = if (@($leftover.devices).Count -gt 0) { [string] $deviceRules.verify_clean_line } else { [string] $deviceRules.verify_clean_none_line }
        Write-StampLog $line.Replace('{name}', [string] $leftover.name).Replace('{count}', [string] @($leftover.devices).Count).Replace('{ids}', (@($leftover.devices | ForEach-Object { [string] (Get-ReadbackField -Object $_ -Name 'id') }) -join ', '))
    }
    $Readback.counts.objects_left = $left.Count + $resources.Count
    $Readback.counts.azure_resources = $resources.Count
    if ($Readback.counts.objects_left -gt 0) { throw (New-Refusal 'objects-left' "refused: $($left.Count) stamp Graph object(s) and $($resources.Count) tagged Azure resource(s) still exist after $polls poll(s) over $([int] $cap.TotalMinutes) minute(s)") }
    Write-StampLog "verify-clean: 0 stamp objects left after $polls poll(s)"
}
