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
