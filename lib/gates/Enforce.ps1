# The enforce gate (design v1m sections 3.2 and 18.4 NB1; reviews B1 and B2; job J7 check 3): the ONLY verb that turns the
# Conditional Access state flag on, and the ONLY place Security Defaults goes off. Deny by default: the operator's
# sign-in evidence must exist for every stamped policy and hold only accepted results. Order: Terraform applies the CA
# stage with ca_enforced=true (Terraform is the only writer of CA state, review B1 fix round; the wrapper never PATCHes a
# policy), the policies are read back enabled and the flag is recorded, the Intune objects are assigned, THEN Security
# Defaults goes off through the singletons module (whose own precondition, N1, refuses unless the MFA policy reads
# enabled) and is read back. Every later stamp apply carries the recorded flag, so none of them reverts the policies.
#
# What this file reads, and who can edit it (rule 7):
#   data/gates.json, data/ca-templates.json, data/intune.json, data/singletons.json, data/confirmations.json
#                                 reviewed pull request only
#   the operator's values file   the operator (device_group_id, stamp_admin_group_id, operator_user_object_id, emergency_group_id,
#                                 vm_device_ids, resource_group_name)
#   Graph: auditLogs/signIns (AuditLog.Read.All plus Policy.Read.All for the applied policies), conditionalAccess/policies,
#          deviceManagement policies, identitySecurityDefaultsEnforcementPolicy, devices by displayName (Device.Read.All, J9)
#                                 the tenant, through the stamp identity
#   ARM: the stamp-tagged resource listing (the VM name whose device is read back, J9)   the tenant, through the stamp identity
#   the state storage account    the prior record (lib/Singletons.ps1)
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..' 'Workstation.ps1')   # Set-StampIntuneAssignments: the ONE assignment, shared with stamp workstation

function Get-StampCaPolicies {
    # Callers wrap the result in @().
    param([Parameter(Mandatory)] $Graph)
    return @($Graph.ListConditionalAccessPolicies() | Where-Object { $null -ne $_ -and (Test-StampPolicyName -Kind 'conditional-access-policy' -Name (Get-ReadbackField -Object $_ -Name 'displayName')) })
}

function Get-EnforceWayBack {
    # What a person can do when the sign-in rules are on and the record says that they are not (data enforce.way_back). Two
    # stories look the same: an enforce that stopped half way, with Security Defaults still on, and one that ran to its end and
    # whose record is lost or old, with Security Defaults off. In the second the rules are the only MFA the tenant has, so
    # nobody may be told to take them back. Not readable counts as off.
    param([Parameter(Mandatory)] $Graph)
    $on = $false
    try { $on = [bool] (Get-SingletonCurrentValue -Graph $Graph -Def (Get-StampData 'singletons').singletons.securityDefaults) } catch { Write-Debug 'Security Defaults could not be read' }
    return [string] (Get-GateRules).enforce.way_back[$(if ($on) { 'defaults_on' } else { 'defaults_off' })]
}

function Assert-StampCaPoliciesThere {
    # Every sign-in rule that data names exists before enforce changes anything (terms-of-use only with its id in the values
    # file, as modules/ca makes it). Terraform would make a missing one and switch it on in the same step, without a time in
    # test mode, and the counts after it would refuse with everything on.
    param([Parameter(Mandatory)][AllowEmptyCollection()] $Policies, [Parameter(Mandatory)][hashtable] $V)
    $templates = (Get-StampData 'ca-templates').templates
    $prefix = "$((Get-StampData 'gates').name_conflicts.policy_prefix): "
    $hasTerms = $V.ContainsKey('terms_of_use_id') -and -not [string]::IsNullOrWhiteSpace([string] $V['terms_of_use_id'])
    $have = @($Policies | ForEach-Object { [string] (Get-ReadbackField -Object $_ -Name 'displayName') })
    $missing = @(foreach ($k in ($templates.Keys | Sort-Object)) {
            if ($templates[$k].ContainsKey('requires_terms_of_use_id') -and [bool] $templates[$k].requires_terms_of_use_id -and -not $hasTerms) { continue }
            if ($have -cnotcontains "$prefix$($templates[$k].display_name)") { "$prefix$($templates[$k].display_name)" }
        })
    if ($missing.Count -gt 0) { throw (New-Refusal 'enforce-rules-missing' ([string] (Get-GateRules).enforce.rules_missing).Replace('{names}', ($missing -join ', '))) }
}

function Get-PreferHeaders {
    $h = @{}
    $prefer = (Get-GateRules).enforce.prefer_header
    foreach ($k in @($prefer.Keys)) { $h[[string] $k] = [string] $prefer[$k] }
    return $h
}

function Test-SignInEvidence {
    # Design 3.2(c), NB1: for EVERY stamped policy, the operator's sign-ins in the window must exist and every result must be
    # on the accepted list. Anything else refuses naming the policy, the value and the count. Zero rows refuses too.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Clock, [Parameter(Mandatory)][string] $OperatorId, [Parameter(Mandatory)][AllowEmptyCollection()] $Policies, [Parameter(Mandatory)] $Readback)
    $rules = (Get-GateRules).enforce
    $to = ([datetime] $Clock.Now()).ToUniversalTime()
    $from = $to.AddHours(-1 * [double] $rules.signin_window_hours)
    $rows = @($Graph.ListSignIns($OperatorId, $from, $to, (Get-PreferHeaders)) | Where-Object { $null -ne $_ })
    $accepted = @($rules.accepted_results)
    foreach ($p in @($Policies)) {
        $id = [string] (Get-ReadbackField -Object $p -Name 'id')
        $results = @(foreach ($r in $rows) {
                foreach ($a in @(Get-ReadbackField -Object $r -Name 'appliedConditionalAccessPolicies')) {
                    if ($null -ne $a -and [string] (Get-ReadbackField -Object $a -Name 'id') -eq $id) { [string] (Get-ReadbackField -Object $a -Name 'result') }
                }
            })
        if ($results.Count -eq 0) {
            throw (New-Refusal 'enforce-no-signin-evidence' "refused: policy $id was evaluated by 0 of the operator's $($rows.Count) sign-in(s) in the last $($rules.signin_window_hours) hours; no evidence is not a pass (design 18.4 NB1). Sign in, wait for the log, run enforce again")
        }
        $bad = @($results | Group-Object | Where-Object { $_.Name -cnotin $accepted } | Sort-Object Name)
        if ($bad.Count -gt 0) {
            throw (New-Refusal 'enforce-signin-result' "refused: policy $id has sign-in result(s) not on the accepted list: $(@($bad | ForEach-Object { "$($_.Name) x$($_.Count)" }) -join ', ') (accepted: $($accepted -join ', '); data/gates.json enforce.accepted_results). The operator would have been prompted or blocked")
        }
        $Readback.counts.signins_evaluated += $results.Count
        Write-StampLog "sign-in evidence: policy $id evaluated $($results.Count) time(s), all accepted"
    }
    Write-StampLog "sign-in evidence: $($rows.Count) operator sign-in(s) in the window, read with Prefer: $((Get-PreferHeaders)['Prefer'])"
}

function Get-ValuesList {
    # A values key holding a list: the trimmed, lowercased, distinct non-empty entries, sorted. Absent, null or empty is @().
    param([Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][string] $Key)
    if (-not $V.ContainsKey($Key) -or $null -eq $V[$Key]) { return @() }
    return @(@($V[$Key]) | Where-Object { $null -ne $_ } | ForEach-Object { ([string] $_).Trim().ToLowerInvariant() } | Where-Object { $_ } | Sort-Object -Unique)
}

function Assert-VmDeviceIdsMatch {
    # J9 (J8b owner review point 1; design 13): vm_device_ids is optional at plan and apply (the policies are report-only, so
    # the filter has no effect yet), but enforce turns the block-all policy on, and that policy excludes ONLY the devices the
    # filter names. So: the list must be non-empty AND equal, as a set, the Entra deviceId(s) Graph holds for the stamp's VM(s)
    # (the ARM stamp listing gives the VM name(s); GET /devices by displayName gives each deviceId), or refuse naming both.
    # Rules: data/gates.json enforce.vm_device. Read-only; runs before the first write of enforce.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Arm, [Parameter(Mandatory)][hashtable] $V)
    $gates = Get-GateRules
    $rules = $gates.enforce.vm_device
    $tag = [string] $gates.verify_clean.tag_key
    $type = [string] $rules.resource_type
    $want = @(Get-ValuesList -V $V -Key 'vm_device_ids')
    if ($want.Count -eq 0) {
        throw (New-Refusal 'enforce-vm-device-ids-empty' "refused: the values file's vm_device_ids is empty; the device-class block-all policy would exclude no VM, so enabling it would lock the stamped session host out (design 13; data/gates.json enforce.vm_device). Put the VM's Entra device id in vm_device_ids, run stamp apply, then enforce again")
    }
    $rg = Get-RequiredValue -V $V -Key 'resource_group_name'
    $vms = @($Arm.ListStampResources($rg, $tag) | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'type') -ieq $type })
    if ($vms.Count -eq 0) { throw (New-Refusal 'enforce-vm-not-found' "refused: no $type carrying the tag '$tag' exists in resource group $rg; the stamp's VM must exist before its device id can be read back") }
    $names = @($vms | ForEach-Object { (([string] (Get-ReadbackField -Object $_ -Name 'id')) -split '/')[-1] } | Where-Object { $_ } | Sort-Object -Unique)
    $read = [System.Collections.Generic.List[string]]::new()
    foreach ($n in $names) {
        foreach ($d in @($Graph.FindDevicesByDisplayName($n))) { if ($null -ne $d) { $read.Add(([string] (Get-ReadbackField -Object $d -Name 'deviceId')).Trim().ToLowerInvariant()) } }
    }
    $found = @($read | Where-Object { $_ } | Sort-Object -Unique)
    if ($found.Count -eq 0) { throw (New-Refusal 'enforce-vm-device-missing' "refused: Graph holds no device named $($names -join ', ') (GET /devices by displayName); the stamp's VM has not registered with Entra, so vm_device_ids cannot be checked (data/gates.json enforce.vm_device)") }
    if (($want -join ',') -cne ($found -join ',')) {
        throw (New-Refusal 'enforce-vm-device-mismatch' "refused: the values file's vm_device_ids [$($want -join ', ')] differ from the device id(s) Graph holds for the stamp's VM $($names -join ', ') [$($found -join ', ')]; the block-all filter would not exclude the real VM (design 13). Fix the values file, run stamp apply, then enforce again")
    }
    Write-StampLog "vm device ids: values vm_device_ids equal the Entra device id(s) of $($names -join ', ') ($($found.Count) id(s)), read back through Graph"
}

function Assert-BreakGlassSignInTest {
    # Each emergency account must have signed in successfully inside the data cadence, or enforce refuses.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Clock, [Parameter(Mandatory)][AllowEmptyCollection()] $Members)
    $rules = (Get-GateRules).enforce
    $to = ([datetime] $Clock.Now()).ToUniversalTime()
    $days = [double] $rules.breakglass_signin_test_cadence_days
    $from = $to.AddDays(-1 * $days)
    foreach ($m in @($Members)) {
        $id = [string] (Get-ReadbackField -Object $m -Name 'id')
        $rows = @($Graph.ListSignIns($id, $from, $to, (Get-PreferHeaders)) | Where-Object { $null -ne $_ })
        $ok = @($rows | Where-Object { $st = Get-ReadbackField -Object $_ -Name 'status'; $null -ne $st -and [int] (Get-ReadbackField -Object $st -Name 'errorCode') -eq 0 })
        if ($ok.Count -eq 0) { throw (New-Refusal 'breakglass-signin-test-missing' "refused: break-glass account $id has no successful sign-in in the last $days days (data/gates.json enforce.breakglass_signin_test_cadence_days); test the account, then run enforce again") }
        Write-StampLog "break-glass account $id`: sign-in test inside the cadence ($($ok.Count) successful sign-in(s) in $days days)"
    }
}

function Get-StampCaMfaPolicyState {
    # The stamp's Conditional Access MFA policy (data/gates.json enforce.ca_mfa_template) among the given stamped policies:
    # @{ name; state }. state is the live value, or 'absent (<n> match(es))' when exactly one is not found. One definition for
    # enforce step 3 and the apply check (C1), so the two never read the policy differently.
    param([Parameter(Mandatory)][AllowEmptyCollection()] $Policies)
    $gates = Get-GateRules
    $name = "$($gates.name_conflicts.policy_prefix): $((Get-StampData 'ca-templates').templates[[string] $gates.enforce.ca_mfa_template].display_name)"
    $mfa = @($Policies | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'displayName') -ceq $name })
    $state = if ($mfa.Count -eq 1) { [string] (Get-ReadbackField -Object $mfa[0] -Name 'state') } else { "absent ($($mfa.Count) match(es))" }
    return [ordered]@{ name = $name; state = $state }
}

function Assert-ApplyKeepsCaState {
    # stamp apply, BEFORE any terraform apply (review B1 fix round, review C1): the recorded flag decides the state Terraform
    # holds this run, and the tenant must agree with it.
    # - Record not enforced while a stamped policy reads enabled: refused by name; applying would silently return the policies
    #   to report-only, with Security Defaults possibly off (B1). A policy that somebody switched off is no such case: it
    #   protects nobody, so it goes back to report-only and a line says so. Any other state refuses too.
    # - Record enforced while the stamp's MFA policy does not read enabled: refused by name (C1). Security Defaults is held
    #   off, so the tenant is without MFA, and the CA stage (which runs before the singletons module's own C1 precondition
    #   can read the policy) would silently re-enable a policy someone set back by hand. Not keyed on Security Defaults off
    #   alone: a tenant with it off from before the stamp and no enforced record is not this case.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)][bool] $Enforced)
    if ($Enforced) {
        $enabled = [string] (Get-GateRules).enforce.ca_enabled_state
        $mfa = Get-StampCaMfaPolicyState -Policies @(Get-StampCaPolicies -Graph $Graph)
        if ($mfa.state -ne $enabled) {
            throw (New-Refusal 'apply-would-reenable-ca-mfa' "refused: the stamp record says enforced (Security Defaults held off), but the Conditional Access MFA policy '$($mfa.name)' reads $($mfa.state), not $enabled; the tenant is without MFA, and applying would silently re-enable a policy someone changed by hand (review C1). Run stamp readback, then decide: undo, or enable the policy and read it back, before applying again")
        }
        Write-StampLog "apply: the record says enforced and the Conditional Access MFA policy '$($mfa.name)' reads $enabled; Terraform holds enabled and Security Defaults off"
        return
    }
    $reportOnly = [string] (Get-StampData 'ca-templates').state.report_only
    $off = [string] (Get-GateRules).enforce.ca_switched_off_state
    $policies = @(Get-StampCaPolicies -Graph $Graph)
    $switchedOff = @($policies | Where-Object { [string] (Get-ReadbackField -Object $_ -Name 'state') -ceq $off })
    $notReportOnly = @($policies | Where-Object { [string] (Get-ReadbackField -Object $_ -Name 'state') -cnotin $reportOnly, $off })
    foreach ($line in @(Get-CaSwitchedOffNote -Names @($switchedOff | ForEach-Object { [string] (Get-ReadbackField -Object $_ -Name 'displayName') }))) { Write-StampLog $line }
    if ($notReportOnly.Count -gt 0) {
        throw (New-Refusal 'apply-would-revert-ca' "refused: the stamp record says not enforced, but $($notReportOnly.Count) stamped Conditional Access polic$(if ($notReportOnly.Count -eq 1) { 'y is' } else { 'ies are' }) not report-only: $(@($notReportOnly | ForEach-Object { "'$((Get-ReadbackField -Object $_ -Name 'displayName'))' $((Get-ReadbackField -Object $_ -Name 'id')) ($((Get-ReadbackField -Object $_ -Name 'state')))" }) -join ', '). Applying would return them to report-only (review B1); $(Get-EnforceWayBack -Graph $Graph)")
    }
}

function Invoke-Enforce {
    # Runs inside the state firewall (the CA and singletons stages are terraform applies). Returns nothing; refuses by name.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [Parameter(Mandatory)] $Current, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir, [scriptblock] $Reader)
    $gates = Get-GateRules
    $rules = $gates.enforce
    $caData = Get-StampData 'ca-templates'
    $reportOnly = [string] $caData.state.report_only
    $enabled = [string] $rules.ca_enabled_state
    $graph = $Clients.graph

    # (a) every stamped policy exists report-only.
    $policies = @(Get-StampCaPolicies -Graph $graph)
    if ($policies.Count -eq 0) { throw (New-Refusal 'enforce-nothing-stamped' 'refused: no stamped Conditional Access policy exists; run stamp apply first') }
    Assert-StampCaPoliciesThere -Policies $policies -V $V
    $notReportOnly = @($policies | Where-Object { [string] (Get-ReadbackField -Object $_ -Name 'state') -ne $reportOnly })
    if ($notReportOnly.Count -gt 0) {
        throw (New-Refusal 'enforce-not-report-only' "refused: $($notReportOnly.Count) stamped polic$(if ($notReportOnly.Count -eq 1) { 'y is' } else { 'ies are' }) not report-only before enforce: $(@($notReportOnly | ForEach-Object { "$((Get-ReadbackField -Object $_ -Name 'id')) ($((Get-ReadbackField -Object $_ -Name 'state')))" }) -join ', ') (design 3.2(a)). $(Get-EnforceWayBack -Graph $graph)")
    }
    Write-StampLog "enforce: $($policies.Count) stamped polic$(if ($policies.Count -eq 1) { 'y' } else { 'ies' }) report-only"

    # (b) the operator is in the stamp-admin group.
    Assert-OperatorInStampAdminGroup -Graph $graph -V $V
    $operator = Get-RequiredValue -V $V -Key 'operator_user_object_id'

    # (c) sign-in evidence, deny by default. Unreadable logs need the typed phrase from data (design 3.2(c)), printed in the read-back.
    try {
        Test-SignInEvidence -Graph $graph -Clock $Clients.clock -OperatorId $operator -Policies $policies -Readback $Readback
    } catch [StampRefusal] { throw } catch {
        Write-StampLog "sign-in logs NOT READ: $($_.Exception.Message)"
        Confirm-TypedPhrase -Name 'enforce_without_signin_evidence' -Reader $Reader | Out-Null
        $Readback.enforce_without_signin_evidence = $true
        Write-StampLog 'enforce without sign-in evidence: the typed phrase was given (recorded in the read-back)'
    }

    # The break-glass sign-in test inside the cadence.
    $emergency = Assert-EmergencyGroupReady -Graph $graph -V $V -Readback $Readback
    Assert-BreakGlassSignInTest -Graph $graph -Clock $Clients.clock -Members $emergency.members

    # J9: the VM device id(s) in the values file must be the ones Graph holds for the stamp's VM, or the block-all policy,
    # once enabled, would not exclude the real VM. The last read before the first write.
    Assert-VmDeviceIdsMatch -Graph $graph -Arm $Clients.arm -V $V

    # Every Intune policy the rules will count on is there. Also a read, and also before the first write.
    Assert-StampIntunePoliciesThere -Graph $graph -Clock $Clients.clock

    # Order (review B1), step 1: Terraform, the only writer of CA state, applies the CA stage with the enforced flag on;
    # every stamped policy is read back enabled; the flag is recorded so every later apply holds enabled.
    $caVars = Get-CaEnforcedTerraformVariables -Enforced $true
    $caApplied = $Clients.terraform.Apply([string] $Current.applied_run_id, @(Get-CaStateStage), $caVars, @())   # @(): no delete or replace is allowed here
    $Readback.counts.resources_changed = [int] $caApplied.resources_changed
    $after = @(Get-StampCaPolicies -Graph $graph)
    $notEnabled = @($after | Where-Object { [string] (Get-ReadbackField -Object $_ -Name 'state') -ne $enabled })
    if ($notEnabled.Count -gt 0 -or $after.Count -ne $policies.Count) {
        throw (New-Refusal 'ca-enable-readback' "refused: after the state change $($notEnabled.Count) of $($after.Count) stamped policies do not read back '$enabled'; Security Defaults stays as it is. $([string] $rules.way_back.defaults_on)")
    }
    # State and platforms go in one write; a policy that still leaves out what it left out while it only reported covers less than it says.
    $narrow = @($after | Where-Object { -not (Test-CaPolicyPlatforms -Policy $_ -Enforced $true) })
    if ($narrow.Count -gt 0) { throw (New-Refusal 'ca-enable-readback' "refused: $($narrow.Count) of $($after.Count) stamped policies are on but do not read back with the platforms in data; Security Defaults stays as it is") }
    foreach ($p in $after) { $Readback.objects += , ([ordered]@{ id = [string] (Get-ReadbackField -Object $p -Name 'id'); type = 'ca-policy'; state = 'enabled' }) }
    $Readback.counts.ca_policies_enabled = $after.Count
    $Current['enforced'] = $true
    $Current['enforced_run_id'] = [string] $Readback.run_id
    $Current['enforced_at'] = (Get-Date).ToUniversalTime().ToString('o')
    Write-JsonFile -Path (Join-Path $StateDir 'current.json') -Value $Current
    Write-StampLog "enforce: $($after.Count) polic$(if ($after.Count -eq 1) { 'y' } else { 'ies' }) read back $enabled through Terraform (TF_VAR_$((Get-GateRules).enforce.ca_enforced_variable)=true, recorded in current.json: every later apply holds enabled)"

    # Step 2: assign the Intune objects to the device group (the ONE function stamp workstation calls too, lib/Workstation.ps1),
    # then read the assignments back.
    $deviceGroup = Get-RequiredValue -V $V -Key 'device_group_id'
    $assigned = Set-StampIntuneAssignments -Graph $graph -GroupId $deviceGroup
    $wrong = [System.Collections.Generic.List[string]]::new()
    Invoke-IntuneReadback -Graph $graph -Readback $Readback -ComplianceOverrides (Get-ComplianceOverrides -V $V) -AssignedGroupId $deviceGroup -ProfileName ([string] $V.profile) -WrongSettings $wrong
    Assert-IntuneReadback -Readback $Readback -WrongSettings $wrong -Tail '. Security Defaults stays as it is'
    $Readback.counts.intune_policies_assigned = [int] $assigned.total
    Write-StampLog "enforce: $($assigned.total) Intune object(s) assigned to device group $deviceGroup and read back"

    # Step 3: Security Defaults off, ONLY if the CA MFA policy reads back enabled, through the singletons module with allow_change.
    $mfa = Get-StampCaMfaPolicyState -Policies $after
    if ($mfa.state -ne $enabled) { throw (New-Refusal 'sd-off-without-ca-mfa' "refused: Security Defaults is not turned off because the Conditional Access MFA policy '$($mfa.name)' reads back $($mfa.state), not $enabled (review B1)") }
    $singletons = Get-StampData 'singletons'
    $def = $singletons.singletons.securityDefaults
    $record = Read-SingletonRecord -Storage $Clients.storage -Account $Account -Container ([string] $singletons.record.container) -Def $def
    if ($null -eq $record) { throw (New-Refusal 'prior-record-missing' "refused: no prior record for '$($def.object_id)' in storage account $Account; Security Defaults is not changed without a record to restore from") }
    $currentSd = Get-SingletonCurrentValue -Graph $graph -Def $def
    $Readback.counts.prior_records_verified++
    $stage = $rules.security_defaults_stage
    $tfVars = [ordered]@{}
    $enforcedValue = [bool] $def.enforced_value   # data/singletons.json: the value enforce holds, and every later apply holds
    $tfVars["TF_VAR_$($def.terraform_variables.value)"] = ([string] $enforcedValue).ToLowerInvariant()
    $tfVars["TF_VAR_$($def.terraform_variables.current)"] = ([string] $currentSd).ToLowerInvariant()
    $tfVars["TF_VAR_$($stage.allow_change_variable)"] = 'true'
    foreach ($kv in (Get-CaEnforcedTerraformVariables -Enforced $true).GetEnumerator()) { $tfVars[$kv.Key] = $kv.Value }   # the target pulls module.ca in: the flag rides along
    $stages = @([ordered]@{ name = [string] $stage.name; arguments = @('apply', '-input=false', '-auto-approve') + @($stage.targets | ForEach-Object { "-target=$_" }); reason = [string] $stage.comment })
    $applied = $Clients.terraform.Apply([string] $Current.applied_run_id, $stages, $tfVars, @())
    $Readback.counts.resources_changed += [int] $applied.resources_changed
    $back = Get-SingletonCurrentValue -Graph $graph -Def $def
    if ($back -ne $enforcedValue) { throw (New-Refusal 'sd-off-readback' "refused: Security Defaults reads back isEnabled=$back after the switch to $enforcedValue; the Conditional Access policies ARE enabled, so MFA is enforced; investigate before running enforce again") }
    $Readback.objects += , ([ordered]@{ id = [string] $def.object_id; type = 'singleton'; state = 'changed' })
    Write-StampLog "enforce: Security Defaults isEnabled $currentSd -> $enforcedValue, read back (record of the prior value verified; undo restores it; every apply holds $enforcedValue while the record says enforced)"
}
