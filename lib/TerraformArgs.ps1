# The wrapper's Terraform argument lists. Check 10 (J4): Conditional Access and authentication strength writes are rate
# limited, so those two modules are applied first, as their own stage, at the parallelism data names. Every value
# comes from data/ca-templates.json 'apply'; nothing here is tuned in code.
Set-StrictMode -Version Latest

function Get-TerraformApplyStages {
    # Returns the ordered stages: @{ name; arguments }. Callers wrap the result in @().
    $apply = (Get-StampData 'ca-templates').apply
    $parallelism = [int] $apply.parallelism
    if ($parallelism -lt 1) { throw (New-Refusal 'apply-parallelism' "data/ca-templates.json apply.parallelism must be at least 1 (got $parallelism)") }
    $caArgs = @('apply', '-input=false', '-auto-approve', "-parallelism=$parallelism") + @($apply.targets | ForEach-Object { "-target=$_" })
    return @(
        [ordered]@{ name = 'ca'; arguments = $caArgs; reason = [string] $apply.reason },
        [ordered]@{ name = 'all'; arguments = @('apply', '-input=false', '-auto-approve'); reason = 'everything else at the default parallelism' }
    )
}

# Review B1 (fix round): Terraform is the ONLY writer of Conditional Access state. The three functions below are the one
# place the wrapper turns the recorded flag into Terraform input (data/gates.json enforce.ca_enforced_variable), read by
# stamp apply (every run), enforce (true) and undo (false).

function Test-StampEnforced {
    # The persisted flag: the stamp's current record (state_dir/current.json) says 'enforced' after a passing enforce; every apply
    # carries it forward and undo clears it. $false with no record.
    param([AllowNull()] $Current)
    return ($null -ne $Current -and $Current.ContainsKey('enforced') -and [bool] $Current.enforced)
}

function Get-CaEnforcedTerraformVariables {
    # TF_VAR_<ca_enforced_variable> = true|false, passed on EVERY terraform run (plan, apply, the enforce stages, the undo CA
    # stage): a -target on module.tenant_singletons pulls module.ca in as a dependency, so a run without it would revert the policies.
    param([Parameter(Mandatory)][bool] $Enforced)
    $name = [string] (Get-StampData 'gates').enforce.ca_enforced_variable
    if ([string]::IsNullOrWhiteSpace($name)) { throw (New-Refusal 'ca-enforced-variable' 'data/gates.json enforce.ca_enforced_variable is missing') }
    return [ordered]@{ "TF_VAR_$name" = $(if ($Enforced) { 'true' } else { 'false' }) }
}

function Get-CaStateStage {
    # The stage enforce and undo apply to change CA state: the same first stage stamp apply runs (module.authstrength and
    # module.ca at the data parallelism), so there is one definition of how the CA module is applied. Callers wrap in @().
    return @(Get-TerraformApplyStages)[0]
}

function Get-CaStateChangeLines {
    # J7 owner N1: the plan summary lines naming every Conditional Access policy whose state the apply would change, from the
    # rows Plan returns (fake and live alike: id, display_name, from, to). Wording per target state is data/terraform.json
    # summary.wording; no change is the data none_line. Callers wrap the result in @().
    param([AllowNull()] $Changes)
    $rules = (Get-StampData 'terraform').summary
    $rows = @($Changes | Where-Object { $null -ne $_ })
    if ($rows.Count -eq 0) { return @([string] $rules.none_line) }
    $byState = [ordered]@{}
    foreach ($r in $rows) {
        $to = [string] (Get-ReadbackField -Object $r -Name 'to')
        $name = [string] (Get-ReadbackField -Object $r -Name 'display_name')
        if (-not $name) { $name = [string] (Get-ReadbackField -Object $r -Name 'id') }
        if (-not $byState.Contains($to)) { $byState[$to] = [System.Collections.Generic.List[string]]::new() }
        $byState[$to].Add("$name (from $([string] (Get-ReadbackField -Object $r -Name 'from')))")
    }
    $lines = @()
    foreach ($to in @($byState.Keys)) {
        $wording = $(if ($rules.wording.ContainsKey($to)) { [string] $rules.wording[$to] } else { "$([string] $rules.wording.other) to '$to'" })
        $lines += "$wording`: $(@($byState[$to]) -join ', ')"
    }
    return @($lines)
}

function Get-CaSwitchedOffNote {
    # The sentence about stamped policies that somebody switched off and a build puts back into report-only; nothing when there is none.
    param([AllowEmptyCollection()][string[]] $Names)
    if (@($Names).Count -gt 0) { return ([string] (Get-StampData 'gates').enforce.ca_switched_off_line).Replace('{names}', (@($Names | ForEach-Object { "'$_'" }) -join ', ')) }
}

function Get-CaSwitchedOffNames {
    # From the plan's rows (Get-CaStateChangeLines): the policies that go from switched off to report-only. Callers wrap in @().
    param([AllowNull()] $Changes)
    $off = [string] (Get-StampData 'gates').enforce.ca_switched_off_state; $reportOnly = [string] (Get-StampData 'ca-templates').state.report_only
    foreach ($r in @($Changes | Where-Object { $null -ne $_ })) {
        if ([string] (Get-ReadbackField -Object $r -Name 'from') -ceq $off -and [string] (Get-ReadbackField -Object $r -Name 'to') -ceq $reportOnly) { [string] (Get-ReadbackField -Object $r -Name 'display_name') }
    }
}

# D2 and D3: what a stage changes, by Terraform address and action, and the names of the changed attributes; never a value.

function New-ChangeRow {
    # One row of a list of changes, as the plan record keeps it. attributes is there only when the change has names to give.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Stage, [Parameter(Mandatory)] $Change)
    $row = [ordered]@{ stage = $Stage; address = [string] (Get-ReadbackField -Object $Change -Name 'address'); action = [string] (Get-ReadbackField -Object $Change -Name 'action') }
    $names = @(Get-ReadbackField -Object $Change -Name 'attributes' | Where-Object { $_ })
    if ($names.Count -gt 0) { $row['attributes'] = $names }
    return $row
}

function Get-TerraformChangeLines {
    # One line per resource a stage changes: the stage, the address and the action (create, update, delete, replace). The rows
    # are @{ stage; address; action } as Plan, Apply and Destroy return them (fake and live alike). Wording is
    # data/terraform.json summary.change_line. A row with attributes gets a second line, attributes_line: names only. A row
    # carries no attribute value, so no line can. Callers wrap in @().
    param([AllowNull()] $Changes)
    $rules = (Get-StampData 'terraform').summary
    $template = [string] $rules.change_line
    return @(foreach ($c in @($Changes | Where-Object { $null -ne $_ })) {
            $template.Replace('{stage}', [string] (Get-ReadbackField -Object $c -Name 'stage')).Replace('{address}', [string] (Get-ReadbackField -Object $c -Name 'address')).Replace('{action}', [string] (Get-ReadbackField -Object $c -Name 'action'))
            $names = @(Get-ReadbackField -Object $c -Name 'attributes' | Where-Object { $_ })
            if ($names.Count -gt 0) { ([string] $rules.attributes_line).Replace('{stage}', [string] (Get-ReadbackField -Object $c -Name 'stage')).Replace('{address}', [string] (Get-ReadbackField -Object $c -Name 'address')).Replace('{names}', ($names -join ', ')) }
        })
}

function Assert-SizeAndRegionListed {
    # A size or a region of the values file that is on no list (any more): our own words, before Terraform's.
    param([Parameter(Mandatory)][hashtable] $V)
    $rules = (Get-StampData 'terraform').summary
    $avd = Get-StampData 'avd'
    $size = [string] $V['vm_size']; $region = [string] $V['location']
    if ($size -and $size -cnotin @($avd.vm_sizes.allowed)) { throw (New-Refusal 'desktop-size-unlisted' ([string] $rules.size_unlisted).Replace('{value}', $size)) }
    if ($region -and $region -cnotin @($avd.regions.allowed)) { throw (New-Refusal 'desktop-region-unlisted' ([string] $rules.region_unlisted).Replace('{value}', $region)) }
}

function Get-DesktopSizeLine {
    # What it means when a plan changes the size of a desktop that exists (data summary.size_line), or nothing. Callers wrap in @().
    param([AllowNull()] $Changes)
    $rules = (Get-StampData 'terraform').summary
    $row = @(@($Changes) | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'address') -ceq [string] $rules.size_address -and [string] (Get-ReadbackField -Object $_ -Name 'action') -ceq [string] $rules.action_names.update -and @(Get-ReadbackField -Object $_ -Name 'attributes') -ccontains [string] $rules.size_attribute })
    if ($row.Count -gt 0) { [string] $rules.size_line }
}

function Get-StampVersionLine {
    # Which copy of Stamp this is, and which one built the desktop (the current record's stamp_commit).
    param([Parameter(Mandatory)][ValidateSet('version_line', 'version_apply_line')][string] $Line, [AllowNull()] $Current)
    $rules = (Get-StampData 'terraform').summary
    $name = { param([AllowNull()][string] $Commit) if ($Commit) { $Commit } else { [string] $rules.version_unknown } }
    $built = $(if ($null -ne $Current -and $Current.Contains('stamp_commit')) { [string] $Current['stamp_commit'] } else { '' })
    return ([string] $rules[$Line]).Replace('{commit}', (& $name (Get-StampCommit))).Replace('{built}', (& $name $built))
}

function Get-ChangesNotInPlan {
    # D3: the addresses an apply changed that the recorded plan did not list, each once (an address in two stages counts once),
    # as the rows of their first appearance. Callers wrap in @().
    param([AllowNull()] $Applied, [AllowNull()] $Planned)
    $known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($c in @($Planned | Where-Object { $null -ne $_ })) { $null = $known.Add([string] (Get-ReadbackField -Object $c -Name 'address')) }
    return @(foreach ($c in @($Applied | Where-Object { $null -ne $_ })) { if ($known.Add([string] (Get-ReadbackField -Object $c -Name 'address'))) { $c } })
}

function Get-DestructiveChanges {
    # The rows of a list of changes that delete or replace something (data summary.destructive_actions). Callers wrap in @().
    param([AllowNull()] $Changes)
    $actions = @((Get-StampData 'terraform').summary.destructive_actions)
    return @(@($Changes) | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'action') -cin $actions })
}

function Test-DesktopLost {
    # Whether a recorded plan deletes or replaces the desktop itself or its pool (data summary.desktop_addresses).
    param([AllowNull()] $Changes)
    $addresses = @((Get-StampData 'terraform').summary.desktop_addresses)
    return (@(Get-DestructiveChanges -Changes $Changes | Where-Object { [string] (Get-ReadbackField -Object $_ -Name 'address') -cin $addresses }).Count -gt 0)
}

function Assert-DestructionPlanned {
    # Between a stage's fresh plan and its apply, in the live client and the fake: every delete or replace must be in -Planned
    # with the same address and action, or the stage is refused (plan-changed) before anything of it is done. -Planned is the
    # list the caller allows; $null means that the caller gave none, which refuses too, so that no caller can forget it.
    param([Parameter(Mandatory)][string] $Stage, [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()] $Changes, [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()] $Planned)
    if ($null -eq $Planned) { throw (New-Refusal 'plan-changed' 'refused: Apply was given no list of the changes that were planned (an empty list allows no delete or replace)') }
    $key = { param($Row) "$([string] (Get-ReadbackField -Object $Row -Name 'action')) $([string] (Get-ReadbackField -Object $Row -Name 'address'))" }
    $listed = @(@($Planned) | Where-Object { $null -ne $_ } | ForEach-Object { & $key $_ })
    foreach ($row in @(Get-DestructiveChanges -Changes $Changes)) {
        if ((& $key $row) -cin $listed) { continue }
        throw (New-Refusal 'plan-changed' ([string] (Get-StampData 'terraform').summary.plan_changed_line).Replace('{action}', [string] $row.action).Replace('{address}', [string] $row.address).Replace('{stage}', $Stage))
    }
}

function Set-FailedStageName {
    # Marks an error with the stage it stopped in (Exception.Data), so the caller can say which stage stopped without reading
    # the error text. Used by the Terraform clients' staged calls, live and fake.
    param([Parameter(Mandatory)][System.Exception] $Exception, [Parameter(Mandatory)][string] $Stage)
    $Exception.Data['stamp_stage'] = $Stage
}

function Get-FailedStageName {
    # The stage an error was marked with, from the error itself or any inner error (a client method wraps what it throws).
    param([AllowNull()][System.Exception] $Exception)
    $ex = $Exception
    while ($null -ne $ex) {
        if ($ex.Data.Contains('stamp_stage')) { return [string] $ex.Data['stamp_stage'] }
        $ex = $ex.InnerException
    }
    return '(not named)'
}
