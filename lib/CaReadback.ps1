# Conditional Access and authentication strength read-back (J4 check 12), under the stamp identity's Graph client.
# For every stamped policy: state is report-only, the emergency group is in excludeGroups and the platforms are the ones
# data gives for that state. For the strength: allowedCombinations equals data exactly. Counts and ids only.
Set-StrictMode -Version Latest

function Get-ExpectedStrengthCombinations {
    param([bool] $AllowDeviceBasedPush = $false)
    $data = Get-StampData 'auth-strength'
    $inputs = @{ allow_device_based_push = $AllowDeviceBasedPush }
    $optional = @(foreach ($name in $data.optional_combinations.Keys) { if ($inputs[[string] $data.optional_combinations[$name].input]) { $name } })
    return @($data.combinations) + $optional
}

function Test-CaPolicyPlatforms {
    # Whether a stamped policy leaves out exactly the platforms data/ca-templates.json says: while it only reports,
    # platforms_report_only where a template has it; once enforced, platforms, and without them no platform condition at all.
    param([Parameter(Mandatory)] $Policy, [Parameter(Mandatory)][bool] $Enforced)
    $prefix = [string] (Get-StampData 'gates').name_conflicts.policy_prefix
    $templates = (Get-StampData 'ca-templates').templates
    $name = [string] (Get-ReadbackField -Object $Policy -Name 'displayName')
    $template = @($templates.Values | Where-Object { "${prefix}: $($_.display_name)" -ceq $name })[0]
    $want = $(if (-not $Enforced -and $template.ContainsKey('platforms_report_only')) { $template.platforms_report_only } elseif ($template.ContainsKey('platforms')) { $template.platforms } else { @{} })
    $have = Get-ReadbackField -Object (Get-ReadbackField -Object $Policy -Name 'conditions') -Name 'platforms'
    foreach ($pair in @('include_platforms', 'includePlatforms'), @('exclude_platforms', 'excludePlatforms')) {
        $wanted = @($(if ($want.ContainsKey($pair[0])) { $want[$pair[0]] }) | Where-Object { $_ } | ForEach-Object { ([string] $_).ToLowerInvariant() } | Sort-Object)
        $found = @($(if ($null -ne $have) { Get-ReadbackField -Object $have -Name $pair[1] }) | Where-Object { $_ } | ForEach-Object { ([string] $_).ToLowerInvariant() } | Sort-Object)
        if (($wanted -join ' ') -cne ($found -join ' ')) { return $false }
    }
    return $true
}

function Invoke-CaReadback {
    # -ExpectedState (J7): after enforce the stamped policies are expected enabled; the default is report-only.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Readback, [bool] $AllowDeviceBasedPush = $false, [string] $ExpectedState = '')
    $bg = Get-StampData 'breakglass'
    $templates = Get-StampData 'ca-templates'
    $reportOnly = [string] $templates.state.report_only
    $expected = if ($ExpectedState) { $ExpectedState } else { $reportOnly }

    $groups = @($Graph.FindGroupByDisplayName([string] $bg.group_display_name))
    $emergencyId = if ($groups.Count -eq 1) { [string] $groups[0].id } else { $null }
    if (-not $emergencyId) { Write-StampLog "read-back: emergency group '$($bg.group_display_name)' not found ($($groups.Count) match(es)); every policy will show MISSING" }

    $policies = @($Graph.ListConditionalAccessPolicies() | Where-Object { Test-StampPolicyName -Kind 'conditional-access-policy' -Name $_.displayName })
    foreach ($p in $policies) {
        $isReportOnly = ([string] $p.state) -eq $reportOnly
        $isExpected = ([string] $p.state) -eq $expected
        $excluded = @($p.conditions.users.excludeGroups)
        $hasEmergency = $emergencyId -and ($excluded -contains $emergencyId)
        $platforms = Test-CaPolicyPlatforms -Policy $p -Enforced:($expected -cne $reportOnly)
        if ($isReportOnly) { $Readback.counts.ca_policies_report_only++ } else { $Readback.counts.ca_policies_not_report_only++ }
        if (-not $hasEmergency) { $Readback.counts.ca_policies_without_emergency_exclusion++ }
        $Readback.objects += , ([ordered]@{ id = [string] $p.id; type = 'ca-policy'; state = $(if ($isExpected -and $hasEmergency -and $platforms) { 'OK' } else { 'MISSING' }) })
        Write-StampLog "read-back policy $($p.id): state $($p.state); emergency exclusion $(if ($hasEmergency) { 'present' } else { 'ABSENT' }); platforms $(if ($platforms) { 'as in data' } else { 'DIFFER from data' })"
    }
    Write-StampLog "read-back: $($policies.Count) stamped polic$(if ($policies.Count -eq 1) { 'y' } else { 'ies' }); expected state $expected; report-only $($Readback.counts.ca_policies_report_only); not report-only $($Readback.counts.ca_policies_not_report_only); without emergency exclusion $($Readback.counts.ca_policies_without_emergency_exclusion)"

    $strengthData = Get-StampData 'auth-strength'
    $expected = @(Get-ExpectedStrengthCombinations -AllowDeviceBasedPush $AllowDeviceBasedPush)
    $strengths = @($Graph.ListAuthenticationStrengthPolicies() | Where-Object { [string] $_.displayName -eq [string] $strengthData.display_name })
    foreach ($s in $strengths) {
        $actual = @($s.allowedCombinations)
        $same = ($actual.Count -eq $expected.Count) -and (@(Compare-Object -ReferenceObject $expected -DifferenceObject $actual).Count -eq 0)
        $Readback.objects += , ([ordered]@{ id = [string] $s.id; type = 'auth-strength'; state = $(if ($same) { 'OK' } else { 'MISSING' }) })
        Write-StampLog "read-back strength $($s.id): allowedCombinations $(if ($same) { 'equal to data' } else { "DIFFER from data ($($actual.Count) vs $($expected.Count))" })"
    }
    if ($strengths.Count -eq 0) { Write-StampLog "read-back: no authentication strength named '$($strengthData.display_name)'" }
}
