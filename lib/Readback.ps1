# The JSON read-back document: counts, ids and states only. Validated against readback.schema.json before it is written.
Set-StrictMode -Version Latest

function New-Readback {
    param([Parameter(Mandatory)][string] $Verb, [Parameter(Mandatory)][string] $RunId, [string] $Clients = 'live')
    return [ordered]@{
        schema_version = 1
        run_id         = $RunId
        verb           = $Verb
        clients        = $Clients
        stamp_version  = (Get-StampVersion)   # which copy of Stamp wrote this: the one place (lib/Common.ps1)
        stamp_commit   = (Get-StampCommit)
        started_utc    = (Get-Date).ToUniversalTime().ToString('o')
        finished_utc   = $null
        result         = 'running'
        refusal        = $null
        profile        = $null
        mode           = $null
        mode_change    = $null
        tenant_id      = $null
        protection     = $null
        enforce_without_signin_evidence = $false
        state_network  = [ordered]@{ public_network_access = 'unknown'; stamp_rules_remaining = 0; leftover_rules_removed = 0 }
        counts         = [ordered]@{ resources_planned = 0; resources_changed = 0; prior_records_written = 0; prior_records_verified = 0; objects_left = 0; ca_policies_report_only = 0; ca_policies_not_report_only = 0; ca_policies_without_emergency_exclusion = 0; breakglass_members = 0; breakglass_accounts_created = 0; intune_policies_ok = 0; intune_policies_not_ok = 0; gates_passed = 0; ca_policies_enabled = 0; intune_policies_assigned = 0; azure_resources = 0; signins_evaluated = 0; breakglass_kept = 0; ca_policies_changing_state = 0; bootstrap_writes_sent = 0; bootstrap_steps_held = 0; identity_graph_roles = 0; identity_azure_roles = 0; identity_secrets = 0; identity_certificates = 0; state_writes_sent = 0; group_writes_sent = 0; groups_kept = 0; state_kept = 0; changes_not_in_plan = 0; leftover_devices = 0 }
        objects        = @()
        # stamp status and stamp connect: the card (data/connect.json card). $null for every other verb.
        card           = $null
    }
}

function Test-ReadbackDocument {
    # Schema first, then a content scan: no '@' (UPNs, emails) and no bearer or JWT shapes anywhere in a string value.
    param([Parameter(Mandatory)][string] $Json, [string] $SchemaPath = (Join-Path (Get-RepoRoot) 'readback.schema.json'))
    $errors = $null
    $ok = Test-Json -Json $Json -SchemaFile $SchemaPath -ErrorAction SilentlyContinue -ErrorVariable errors
    if (-not $ok) {
        $detail = ($errors | ForEach-Object { $_.Exception.Message }) -join '; '
        throw (New-Refusal 'readback-schema' "read-back does not match readback.schema.json: $detail")
    }
    $doc = $Json | ConvertFrom-Json -AsHashtable -Depth 32
    $strings = [System.Collections.Generic.List[string]]::new()
    $walk = {
        param($node)
        if ($node -is [string]) { $strings.Add($node); return }
        if ($node -is [System.Collections.IDictionary]) { foreach ($v in $node.Values) { & $walk $v }; return }
        if ($node -is [System.Collections.IEnumerable]) { foreach ($v in $node) { & $walk $v } }
    }
    & $walk $doc
    foreach ($s in $strings) {
        if ($s -match '@') { throw (New-Refusal 'readback-content' "read-back holds an address-like value ('@'): only counts, ids and states are allowed") }
        if ($s -match '(?i)\bbearer\b|^eyJ[A-Za-z0-9_-]+\.') { throw (New-Refusal 'readback-content' 'read-back holds a token-like value') }
    }
    return $true
}

function Write-Readback {
    param(
        [Parameter(Mandatory)] $Readback,
        [Parameter(Mandatory)][string] $Dir,
        [Parameter(Mandatory)][string] $Result,
        [string] $Refusal
    )
    $Readback.finished_utc = (Get-Date).ToUniversalTime().ToString('o')
    $Readback.result = $Result
    $Readback.refusal = if ($Refusal) { $Refusal } else { $null }
    $Readback.objects = @($Readback.objects)
    $json = $Readback | ConvertTo-Json -Depth 32
    Test-ReadbackDocument -Json $json | Out-Null
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
    $path = Join-Path $Dir "readback-$($Readback.verb)-$($Readback.run_id).json"
    Write-WholeFile -Path $path -Text ($json + "`n")
    Write-WholeFile -Path (Join-Path $Dir 'readback-latest.json') -Text ($json + "`n")
    return $path
}

function Get-ReadbackField {
    param([Parameter(Mandatory)] $Object, [Parameter(Mandatory)][string] $Name)
    if ($Object -is [System.Collections.IDictionary]) { return $(if ($Object.Contains($Name)) { $Object[$Name] } else { $null }) }
    return $(if ($null -ne $Object.PSObject.Properties[$Name]) { $Object.$Name } else { $null })
}

function Test-IntuneAssignments {
    # Without -AssignedGroupId nothing may be assigned (before stamp workstation has run, and after undo); with it
    # every assignment must target that group with the data target type.
    param([AllowNull()] $Assignments, [string] $AssignedGroupId, [string] $TargetType)
    $list = @($Assignments | Where-Object { $null -ne $_ })
    if (-not $AssignedGroupId) { return ($list.Count -eq 0) }
    if ($list.Count -eq 0) { return $false }
    foreach ($a in $list) {
        $target = Get-ReadbackField -Object $a -Name 'target'
        if ($null -eq $target) { return $false }
        if ([string] (Get-ReadbackField -Object $target -Name '@odata.type') -ne $TargetType) { return $false }
        if ([string] (Get-ReadbackField -Object $target -Name 'groupId') -ne $AssignedGroupId) { return $false }
    }
    return $true
}

function Get-ComplianceLeftOut {
    # The compliance settings data leaves out for a profile (data/intune.json compliance.left_out.profiles), sorted. A profile
    # not named there, or no profile, leaves nothing out. Callers wrap the result in @().
    param([AllowNull()][AllowEmptyString()][string] $ProfileName)
    $profiles = (Get-StampData 'intune').compliance.left_out.profiles
    if (-not $ProfileName -or -not $profiles.Contains($ProfileName)) { return @() }
    return @($profiles[$ProfileName].Keys | Sort-Object)
}

function Test-ComplianceSettingOff {
    # A left-out setting reads off on the live policy when the answer lacks it, holds null, or holds one of the data off
    # values, compared by type: false is not 0 and not the text 'False'.
    param([AllowNull()] $Value)
    if ($null -eq $Value) { return $true }
    foreach ($off in @((Get-StampData 'intune').compliance.left_out.off_values)) {
        if ($off -is [bool] -and $Value -is [bool] -and $Value -eq $off) { return $true }
        if ($off -is [string] -and $Value -is [string] -and $Value -ceq $off) { return $true }
    }
    return $false
}

function Invoke-IntuneReadback {
    # J6 check 7: per stamped Intune policy, the setting values equal data (with the operator's documented overrides) and
    # the assignment target is what the verb expects (none until stamp workstation has run). Counts and ids only.
    # -ProfileName: the settings data leaves out for that profile (compliance.left_out) are not compared with a default; each
    # is read on the LIVE policy instead and must be off (absent, null or a data off value). One still on is MISSING: the
    # provider never sends a removed key, so a policy that was there before could keep requiring it.
    # -WrongSettings: a list the caller gives; the name of each setting that is not as data says is added to it, so that the
    # caller can tell a wrong SETTING from a missing assignment (Assert-IntuneReadback). The names never go into the read-back.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Readback, [hashtable] $ComplianceOverrides = @{}, [string] $AssignedGroupId = '', [string] $ProfileName = '', [AllowNull()] $WrongSettings)
    $data = Get-StampData 'intune'
    $targetType = [string] $data.assignment.target_type
    $leftOut = @(Get-ComplianceLeftOut -ProfileName $ProfileName)
    $expected = @{}
    foreach ($k in @($data.compliance.settings.Keys)) { if ($leftOut -cnotcontains $k) { $expected[$k] = $data.compliance.settings[$k].default } }
    foreach ($k in @($ComplianceOverrides.Keys)) { if ($expected.ContainsKey($k)) { $expected[$k] = $ComplianceOverrides[$k] } }
    $prefix = "$((Get-StampData 'gates').name_conflicts.policy_prefix): "

    $compliance = @($Graph.ListCompliancePolicies() | Where-Object { Test-StampPolicyName -Kind 'intune-compliance' -Name (Get-ReadbackField -Object $_ -Name 'displayName') })
    foreach ($p in $compliance) {
        # Two compliance policies, by their exact names: the settings, and the update rule with its one value.
        $isUpdates = [string] (Get-ReadbackField -Object $p -Name 'displayName') -ceq "$prefix$($data.updates.display_name)"
        $wanted = $(if ($isUpdates) { @{ osMinimumVersion = [string] $data.updates.os_minimum_version } } else { $expected })
        $diffs = @(foreach ($k in ($wanted.Keys | Sort-Object)) { if ([string] (Get-ReadbackField -Object $p -Name $k) -ne [string] $wanted[$k]) { $k } })
        $assignOk = Test-IntuneAssignments -Assignments (Get-ReadbackField -Object $p -Name 'assignments') -AssignedGroupId $AssignedGroupId -TargetType $targetType
        $stillOn = @(foreach ($k in $(if ($isUpdates) { @() } else { $leftOut })) { if (-not (Test-ComplianceSettingOff -Value (Get-ReadbackField -Object $p -Name $k))) { $k } })
        $ok = ($diffs.Count -eq 0) -and ($stillOn.Count -eq 0) -and $assignOk
        if ($null -ne $WrongSettings) { foreach ($k in @($diffs) + @($stillOn)) { $WrongSettings.Add([string] $k) } }
        if ($ok) { $Readback.counts.intune_policies_ok++ } else { $Readback.counts.intune_policies_not_ok++ }
        $Readback.objects += , ([ordered]@{ id = [string] (Get-ReadbackField -Object $p -Name 'id'); type = 'intune-compliance'; state = $(if ($ok) { 'OK' } else { 'MISSING' }) })
        Write-StampLog "read-back compliance $((Get-ReadbackField -Object $p -Name 'id')): $($diffs.Count) setting(s) differ from data$(if ($diffs.Count -gt 0) { " ($($diffs -join ', '))" }); $($leftOut.Count) setting(s) left out for this profile, $($stillOn.Count) of them still on$(if ($stillOn.Count -gt 0) { " ($($stillOn -join ', '))" }); assignment $(if ($assignOk) { 'as expected' } else { 'NOT as expected' }) ($(@((Get-ReadbackField -Object $p -Name 'assignments') | Where-Object { $null -ne $_ }).Count) assignment(s))"
    }

    $catalogExpected = @{}
    foreach ($k in @($data.settings_catalog.policies.Keys)) { $catalogExpected["$prefix$($data.settings_catalog.policies[$k].name)"] = $data.settings_catalog.policies[$k] }
    $catalog = @($Graph.ListConfigurationPolicies() | Where-Object { Test-StampPolicyName -Kind 'intune-catalog' -Name (Get-ReadbackField -Object $_ -Name 'name') })
    foreach ($p in $catalog) {
        $name = [string] (Get-ReadbackField -Object $p -Name 'name')
        $diffs = @()
        if (-not $catalogExpected.ContainsKey($name)) { $diffs += 'no data policy with this name' } else {
            $want = @($catalogExpected[$name].settings)
            $have = @((Get-ReadbackField -Object $p -Name 'settings') | Where-Object { $null -ne $_ })
            if ($have.Count -ne $want.Count) { $diffs += "setting count $($have.Count) vs $($want.Count)" } else {
                for ($i = 0; $i -lt $want.Count; $i++) {
                    $inst = Get-ReadbackField -Object $have[$i] -Name 'settingInstance'
                    $id = if ($null -ne $inst) { [string] (Get-ReadbackField -Object $inst -Name 'settingDefinitionId') } else { '' }
                    $value = if ($null -eq $inst) { $null } elseif ($want[$i].kind -eq 'choice') { Get-ReadbackField -Object (Get-ReadbackField -Object $inst -Name 'choiceSettingValue') -Name 'value' } else { Get-ReadbackField -Object (Get-ReadbackField -Object $inst -Name 'simpleSettingValue') -Name 'value' }
                    if ($id -ne [string] $want[$i].setting_definition_id -or [string] $value -ne [string] $want[$i].value) { $diffs += "setting $i ($id)" }
                }
            }
        }
        $assignOk = Test-IntuneAssignments -Assignments (Get-ReadbackField -Object $p -Name 'assignments') -AssignedGroupId $AssignedGroupId -TargetType $targetType
        $ok = ($diffs.Count -eq 0) -and $assignOk
        if ($null -ne $WrongSettings) { foreach ($d in @($diffs)) { $WrongSettings.Add("$name`: $d") } }
        if ($ok) { $Readback.counts.intune_policies_ok++ } else { $Readback.counts.intune_policies_not_ok++ }
        $Readback.objects += , ([ordered]@{ id = [string] (Get-ReadbackField -Object $p -Name 'id'); type = 'intune-catalog'; state = $(if ($ok) { 'OK' } else { 'MISSING' }) })
        Write-StampLog "read-back catalog $((Get-ReadbackField -Object $p -Name 'id')): $($diffs.Count) difference(s) from data$(if ($diffs.Count -gt 0) { " ($($diffs -join '; '))" }); assignment $(if ($assignOk) { 'as expected' } else { 'NOT as expected' })"
    }
    Write-StampLog "read-back: $($compliance.Count) compliance and $($catalog.Count) settings-catalog polic$(if (($compliance.Count + $catalog.Count) -eq 1) { 'y' } else { 'ies' }); ok $($Readback.counts.intune_policies_ok); not ok $($Readback.counts.intune_policies_not_ok); expected assignment $(if ($AssignedGroupId) { "group $AssignedGroupId" } else { 'none (until stamp workstation)' })"
}
