# The live Terraform client (J8b): the last client behind lib/Clients.ps1, method for method with the fake
# (tests/pester/fakes/Clients.ps1: Plan, Apply, Destroy). Every verb, flag, environment entry, backend setting,
# root-variable mapping and summary rule is data/terraform.json; nothing here is tuned in code.
#
# How a run works (design v1m sections 1, 3.2 and 14; CLI docs cited in the data file):
# - the pinned CLI is checked once (`terraform version -json` must equal data cli.version), with -chdir=<repository
#   root> on every run and CHECKPOINT_DISABLE=1, TF_IN_AUTOMATION=1, TF_INPUT=0 in the child environment;
# - per method call, the 127.0.0.1 assertion endpoint (lib/assertion-endpoint) is started with the profile's signer and
#   stopped in finally; its URL and per-run token reach Terraform through the CHILD PROCESS environment only (NB7, review
#   N1): TF_VAR_oidc_request_url / TF_VAR_oidc_request_token for the providers and the backend's ARM_OIDC_* names for
#   state access. Never argv, never a second file, never $env: of the operator's session;
# - `init` runs once per client with the partial backend names, then each stage is `plan -out=<file>` in a private
#   per-run directory, `show -json <file>` for the summary (resource count and every Conditional Access policy whose
#   state would change, J7 owner N1), then `apply <file>`; the plan file is deleted with the run directory;
# - standard output is read line by line as it comes (C2): a line data progress.patterns matches becomes a resource event
#   in the progress file (stamp.ps1 -Progress), and the whole text is still returned;
# - exit codes are surfaced (a non-zero exit is the named refusal terraform-failed carrying the code); stdout and
#   stderr are scrubbed of the token and the URL before any line is logged or thrown.
# Tests pass -Runner (a script block that receives the ProcessStartInfo and answers {exit; stdout; stderr}) and
# -SignerSource (the test signer pair); the defaults are the real process and the profile's signer.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..' 'assertion-endpoint' 'AssertionEndpoint.ps1')

function Get-TerraformRules {
    # data/terraform.json, read once per process.
    if (-not (Get-Variable -Name TerraformRules -Scope Script -ErrorAction SilentlyContinue) -or $null -eq $script:TerraformRules) {
        $script:TerraformRules = Get-StampData 'terraform'
    }
    return $script:TerraformRules
}

function Get-TerraformRequiredValue {
    param([Parameter(Mandatory)][hashtable] $Values, [Parameter(Mandatory)][string] $Key, [string] $Where = 'data/terraform.json')
    if (-not $Values.ContainsKey($Key) -or $null -eq $Values[$Key] -or [string]::IsNullOrWhiteSpace([string] $Values[$Key])) {
        throw (New-Refusal 'values-missing-key' "refused: the values file has no '$Key' ($Where): Terraform cannot run without it")
    }
    return $Values[$Key]
}

function Get-TerraformBinary {
    # The CLI, by the one function for every tool and every verb (lib/clients/Tools.ps1 Get-StampToolPath): the values key
    # data cli.binary_values_key (a full path), then the stamp's own folder, then the data binary name on PATH. Never a guess.
    param([Parameter(Mandatory)][hashtable] $Values)
    $cli = (Get-TerraformRules).cli
    $at = Get-StampToolPath -Name 'terraform' -Values $Values
    if ($null -eq $at.path) { throw (New-Refusal 'terraform-missing' "refused: no '$($cli.binary_name)' in the stamp's own folder or on PATH, and the values file has no '$($cli.binary_values_key)'. Get Terraform $($cli.version) with stamp tools -Get (the page's Get them), or install it (versions.tf)") }
    return [string] $at.path
}

function ConvertTo-TerraformVariableValue {
    # A values-file value as TF_VAR_ text: strings as is, bools as true/false, lists and objects as JSON (valid HCL for TF_VAR_).
    param([AllowNull()] $Value, [Parameter(Mandatory)][string] $Kind, [Parameter(Mandatory)][string] $Name)
    switch ($Kind) {
        'string' { return [string] $Value }
        'bool' {
            if ($Value -is [string]) {
                if ($Value -eq 'true') { return 'true' }
                if ($Value -eq 'false') { return 'false' }
                throw (New-Refusal 'terraform-variable-value' "refused: values key for $Name must be true or false, not '$Value'")
            }
            return $(if ([bool] $Value) { 'true' } else { 'false' })
        }
        'list' { return (ConvertTo-Json -InputObject @($Value | Where-Object { $null -ne $_ }) -Compress -Depth 8) }
        'object' {
            if ($null -eq $Value) { return '{}' }
            return (ConvertTo-Json -InputObject $Value -Compress -Depth 8)
        }
        default { throw (New-Refusal 'terraform-variable-kind' "refused: data/terraform.json root_variables.$Name has kind '$Kind', not string, bool, list or object") }
    }
}

function Get-TerraformRootVariables {
    # TF_VAR_<name> for every root input data names, from the values file. A required key missing refuses by name BEFORE any
    # process starts. Callers wrap nothing: this is an ordered dictionary. -ForDestroy leaves out what data marks not_for_destroy.
    param([Parameter(Mandatory)][hashtable] $Values, [switch] $ForDestroy)
    $rules = (Get-TerraformRules).root_variables
    $out = [ordered]@{}
    foreach ($name in @($rules.variables.Keys | Sort-Object)) {
        $def = $rules.variables[$name]
        if ($ForDestroy -and $def.ContainsKey('not_for_destroy') -and [bool] $def.not_for_destroy) { continue }
        $key = [string] $def.values_key
        $present = $Values.ContainsKey($key) -and $null -ne $Values[$key] -and -not ($Values[$key] -is [string] -and [string]::IsNullOrWhiteSpace([string] $Values[$key]))
        if (-not $present) {
            if ([bool] $def.required) { throw (New-Refusal 'values-missing-key' "refused: the values file has no '$key' (data/terraform.json root_variables): Terraform cannot plan without it") }
            continue
        }
        $out["TF_VAR_$name"] = ConvertTo-TerraformVariableValue -Value $Values[$key] -Kind ([string] $def.kind) -Name $name
    }
    return $out
}

function ConvertTo-TerraformStageArguments {
    <#
      .SYNOPSIS
      Turns a wrapper stage (data/ca-templates.json apply, data/gates.json undo destroy_stages: 'apply'|'destroy', flags,
      -target=...) into the CLI's two-step form: -For plan keeps the planning flags and adds -out=<file> (and -destroy for a
      destroy stage); -For apply keeps only the apply flags and ends with the plan file (saved plan mode takes no planning
      options; -auto-approve is dropped because the plan file is the approval). An unknown flag refuses by name.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]] $StageArguments, [Parameter(Mandatory)][string] $PlanFile, [Parameter(Mandatory)][ValidateSet('plan', 'apply')][string] $For)
    $c = (Get-TerraformRules).commands
    if ($StageArguments.Count -eq 0) { throw (New-Refusal 'terraform-stage-arguments' 'refused: a stage with no arguments') }
    $verb = [string] $StageArguments[0]
    if ($verb -notin @('apply', 'destroy')) { throw (New-Refusal 'terraform-stage-arguments' "refused: a stage must start with apply or destroy, not '$verb'") }
    $base = @($(if ($For -eq 'plan') { $c.plan_arguments } else { $c.apply_arguments }) | ForEach-Object { [string] $_ })
    $kept = @($(if ($For -eq 'plan') { $c.stage_flags_kept_for_plan } else { $c.stage_flags_kept_for_apply }) | ForEach-Object { [string] $_ })
    $dropped = @($c.stage_flags_dropped | ForEach-Object { [string] $_ })
    $extra = @()
    foreach ($a in @($StageArguments | Select-Object -Skip 1)) {
        $arg = [string] $a
        if ($arg -in $dropped) { continue }
        $prefix = $null
        foreach ($k in $kept) { if ($arg.StartsWith($k, [System.StringComparison]::Ordinal)) { $prefix = $k; break } }
        if ($null -eq $prefix) {
            $known = $false
            foreach ($k in @($c.stage_flags_kept_for_plan | ForEach-Object { [string] $_ })) { if ($arg.StartsWith($k, [System.StringComparison]::Ordinal)) { $known = $true } }
            if ($known) { continue }   # a planning flag on the apply side: carried by the saved plan
            throw (New-Refusal 'terraform-stage-arguments' "refused: stage flag '$arg' is not one data/terraform.json commands allows")
        }
        if (@($base | Where-Object { $_.StartsWith($prefix, [System.StringComparison]::Ordinal) }).Count -gt 0) { continue }   # already in the base list
        $extra += $arg
    }
    if ($For -eq 'plan') {
        $tail = @()
        if ($verb -eq 'destroy') { $tail += [string] $c.plan_destroy_flag }
        return @($base + $tail + $extra + @("$($c.plan_out_flag)=$PlanFile"))
    }
    return @($base + $extra + @($PlanFile))
}

function Get-JsonMember {
    # A member of a JSON object as it was written, or $null when it is not there. No list is unrolled and no time is read as one.
    param([AllowNull()] $Element, [Parameter(Mandatory)][string] $Name)
    $found = [System.Text.Json.JsonElement]::new()
    if ($null -ne $Element -and $Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Object -and $Element.TryGetProperty($Name, [ref] $found)) { return , $found }
    return $null
}

function Test-UnknownAnywhere {
    # Whether an after_unknown value marks anything in it as not known yet.
    param([AllowNull()] $Value)
    if ($null -eq $Value) { return $false }
    if ($Value.ValueKind -eq [System.Text.Json.JsonValueKind]::True) { return $true }
    if ($Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) { foreach ($p in $Value.EnumerateObject()) { if (Test-UnknownAnywhere -Value $p.Value) { return $true } } }
    elseif ($Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) { foreach ($v in $Value.EnumerateArray()) { if (Test-UnknownAnywhere -Value $v) { return $true } } }
    return $false
}

function Get-ChangedAttributeNames {
    # The NAMES of what differs between before and after (data/terraform.json summary.attributes_comment). Values are compared
    # here, as the JSON text Terraform wrote, and go nowhere else. Callers wrap in @().
    param([AllowNull()] $Before, [AllowNull()] $After, [AllowNull()] $Unknown, [int] $Depth = 0, [string] $Prefix = '')
    $rules = (Get-TerraformRules).summary
    $refused = @((Get-StampData 'gates').bundle.forbidden_patterns)
    $object = [System.Text.Json.JsonValueKind]::Object
    $keys = @(foreach ($e in $Before, $After, $Unknown) { if ($null -ne $e -and $e.ValueKind -eq $object) { foreach ($p in $e.EnumerateObject()) { $p.Name } } }) | Sort-Object -Unique -CaseSensitive
    foreach ($key in $keys) {
        $was = Get-JsonMember $Before $key
        $will = Get-JsonMember $After $key
        $unknownHere = Get-JsonMember $Unknown $key
        $open = Test-UnknownAnywhere -Value $unknownHere
        if (-not $open -and ($null -eq $was) -eq ($null -eq $will) -and ($null -eq $was -or $was.GetRawText() -ceq $will.GetRawText())) { continue }
        $name = "$Prefix$key"
        if ($key -cnotmatch [string] $rules.name_pattern -or @($refused | Where-Object { $name -match $_ }).Count -gt 0) { [string] $rules.name_left_out; continue }
        $inside = ($Depth -gt 0 -or $key -cin @($rules.nested_attributes)) -and $Depth -lt [int] $rules.nested_depth -and $null -ne $was -and $was.ValueKind -eq $object -and $null -ne $will -and $will.ValueKind -eq $object
        if ($inside) { Get-ChangedAttributeNames -Before $was -After $will -Unknown $unknownHere -Depth ($Depth + 1) -Prefix "$name." }
        elseif ($open) { "$name $([string] $rules.unknown_state_label)" }
        else { $name }
    }
}

function Get-TerraformPlanSummary {
    <#
      .SYNOPSIS
      The plan summary from `terraform show -json <planfile>` (JSON output format, plan representation): resources_planned
      (rows whose actions are not exactly [no-op]) and ca_state_changes, one row per Conditional Access policy whose state
      differs between before and after (id, display_name, from, to), and changes, one row per counted resource (address,
      action: create, update, delete or replace, data summary.action_names; an update or a replace also has attributes, the
      names of what changes, never a value). Callers wrap the two lists in @().
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string] $ShowJson)
    $rules = (Get-TerraformRules).summary
    if ([string]::IsNullOrWhiteSpace($ShowJson)) { throw (New-Refusal 'terraform-show-shape' 'refused: terraform show -json returned nothing') }
    try { $plan = $ShowJson | ConvertFrom-Json -Depth 64 } catch { throw (New-Refusal 'terraform-show-shape' 'refused: terraform show -json returned a body that is not JSON') }
    $noOp = [string] $rules.no_op_action
    $count = 0
    $ca = [System.Collections.Generic.List[object]]::new()
    $changes = [System.Collections.Generic.List[object]]::new()
    # The same rows once more as the text Terraform wrote: ConvertFrom-Json reads a time as a time and makes two of them equal.
    $rows = Get-JsonMember ([System.Text.Json.JsonDocument]::Parse($ShowJson).RootElement) 'resource_changes'
    $written = @($(if ($null -ne $rows -and $rows.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) { $rows.EnumerateArray() | Where-Object { $_.ValueKind -ne [System.Text.Json.JsonValueKind]::Null } }))
    $index = -1
    foreach ($rc in @(Get-LiveField $plan 'resource_changes' | Where-Object { $null -ne $_ })) {
        $index++
        $change = Get-LiveField $rc 'change'
        $actions = @(Get-LiveField $change 'actions' | Where-Object { $null -ne $_ } | ForEach-Object { [string] $_ })
        if ($actions.Count -eq 0 -or ($actions.Count -eq 1 -and $actions[0] -eq $noOp)) { continue }
        if ($actions.Count -eq 1 -and $actions[0] -eq [string] $rules.read_action) { continue }
        $count++
        # D2: the address, the action and the names of what changes. change.before and change.after are never copied into a
        # row, so no attribute value (and so no secret) can reach a log line or the plan record through this list.
        $actionKey = $actions -join ','
        $row = [ordered]@{ address = [string] (Get-LiveField $rc 'address'); action = $(if ($rules.action_names.ContainsKey($actionKey)) { [string] $rules.action_names[$actionKey] } else { [string] $rules.action_names.other }) }
        if ($null -ne (Get-LiveField $change 'before') -and $null -ne (Get-LiveField $change 'after')) {
            $raw = Get-JsonMember $written[$index] 'change'
            $names = @(Get-ChangedAttributeNames -Before (Get-JsonMember $raw 'before') -After (Get-JsonMember $raw 'after') -Unknown (Get-JsonMember $raw 'after_unknown'))
            $row['attributes'] = @($(if ($names.Count -gt 0) { $names } else { [string] $rules.no_name_found }))   # never silent: that is the update nobody can explain
        }
        $changes.Add($row)
        if ([string] (Get-LiveField $rc 'type') -ne [string] $rules.ca_policy_resource_type) { continue }
        $before = Get-LiveField $change 'before'
        $after = Get-LiveField $change 'after'
        if ($null -eq $before -or $null -eq $after) { continue }   # a create or a delete: no existing policy changes state
        $from = [string] (Get-LiveField $before ([string] $rules.state_field))
        $to = $null
        if (Test-LiveField $after ([string] $rules.state_field)) { $to = [string] (Get-LiveField $after ([string] $rules.state_field)) }
        else {
            $unknown = Get-LiveField (Get-LiveField $change 'after_unknown') ([string] $rules.state_field)
            $to = $(if ($unknown) { [string] $rules.unknown_state_label } else { '' })
        }
        if ($from -eq $to) { continue }
        $name = [string] (Get-LiveField $after ([string] $rules.name_field))
        if (-not $name) { $name = [string] (Get-LiveField $before ([string] $rules.name_field)) }
        $ca.Add([ordered]@{ id = [string] (Get-LiveField $before ([string] $rules.id_field)); display_name = $name; from = $from; to = $to })
    }
    return [ordered]@{ resources_planned = $count; ca_state_changes = @($ca.ToArray()); changes = @($changes.ToArray()) }
}

function Remove-TerraformSecret {
    # Every secret (the per-run token, the endpoint URL) replaced in the text before it is logged or thrown.
    param([AllowNull()][AllowEmptyString()][string] $Text, [AllowEmptyCollection()][string[]] $Secrets)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $replacement = [string] (Get-TerraformRules).oidc.scrub_replacement
    foreach ($s in @($Secrets | Where-Object { -not [string]::IsNullOrEmpty($_) })) { $Text = $Text.Replace($s, $replacement) }
    return $Text
}

function New-TerraformStartInfo {
    # The child process: -chdir=<root> first, then the arguments; the environment entries on ProcessStartInfo.Environment
    # (the child's copy), never on argv and never on this session's $env:.
    # -DataDir: Terraform's own working folder (providers, modules, the backend's settings). Without TF_DATA_DIR it is
    # `.terraform` beside stamp.ps1, and the program's folder may be one a person can't write to (Program Files) and must stay
    # as it was installed; so every run gets a folder under the state folder (data cli.data_dir).
    param([Parameter(Mandatory)][string] $Binary, [Parameter(Mandatory)][string] $RootDir, [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Arguments, [Parameter(Mandatory)] $Environment, [Parameter(Mandatory)][string] $DataDir)
    $si = [System.Diagnostics.ProcessStartInfo]::new($Binary)
    $si.UseShellExecute = $false
    $si.RedirectStandardOutput = $true
    $si.RedirectStandardError = $true
    $si.RedirectStandardInput = $true
    $si.CreateNoWindow = $true
    $si.WorkingDirectory = $RootDir
    $si.ArgumentList.Add("-chdir=$RootDir")
    foreach ($a in $Arguments) { $si.ArgumentList.Add([string] $a) }
    foreach ($k in @($Environment.Keys)) { $si.Environment[[string] $k] = [string] $Environment[$k] }
    $si.Environment[[string] (Get-TerraformRules).cli.data_dir_variable] = $DataDir
    return $si
}

function ConvertTo-TerraformProgressEvent {
    # C2: one line of terraform's standard output as a resource event (id = the resource address, action, state, seconds), or
    # $null. The patterns are data/terraform.json progress.patterns, tried in order. Only the address (a fixed set of
    # characters, from the start of the line), the pattern's own action and state, and the elapsed time are taken: nothing
    # else on the line (an id in brackets, an attribute value) can reach an event. A line that matches nothing is $null.
    param([AllowNull()][AllowEmptyString()][string] $Line)
    $p = (Get-TerraformRules).progress
    if ([string]::IsNullOrEmpty($Line) -or $Line.Length -gt [int] $p.max_line_length) { return $null }
    foreach ($row in @($p.patterns)) {
        $m = [regex]::Match($Line, [string] $row.pattern)
        if (-not $m.Success) { continue }
        $seconds = 0
        foreach ($unit in @($p.duration_groups.Keys)) { if ($m.Groups[[string] $unit].Success) { $seconds += [int] $m.Groups[[string] $unit].Value * [int] $p.duration_groups[$unit] } }
        return [ordered]@{ id = [string] $m.Groups[[string] $p.address_group].Value; action = [string] $row.action; state = [string] $row.state; seconds = $seconds }
    }
    return $null
}

function Write-TerraformProgressLine {
    # The default line handler of Invoke-TerraformProcess: a matching line becomes one resource event. Never throws.
    param([AllowNull()][AllowEmptyString()][string] $Line)
    if (-not (Test-StampProgress)) { return }
    $e = ConvertTo-TerraformProgressEvent -Line $Line
    if ($null -eq $e) { return }
    Write-StampProgress -Kind ([string] (Get-TerraformRules).progress.resource_kind) -Id ([string] $e.id) -State ([string] $e.state) -Seconds ([double] $e.seconds) -More ([ordered]@{ action = [string] $e.action })
}

function Send-TerraformOutputLine {
    # One finished line of standard output to the handler, then the buffer emptied. A line past the cap is dropped; an error
    # in the handler never reaches the run.
    param([Parameter(Mandatory)][System.Text.StringBuilder] $Pending, [Parameter(Mandatory)][int] $Max, [Parameter(Mandatory)][scriptblock] $OnLine)
    if ($Pending.Length -gt 0 -and $Pending.Length -le $Max) { try { & $OnLine ($Pending.ToString().TrimEnd("`r")) } catch { Write-Debug "progress line handler: $($_.Exception.Message)" } }
    $null = $Pending.Clear()
}

function Invoke-TerraformProcess {
    # The default runner: one process. Standard output is read AS IT COMES and each finished line goes to -OnLine (C2: the
    # progress events), while the whole text is still returned unchanged; stderr is read to the end beside it; then the exit
    # code. A line longer than data progress.max_line_length is not handed on (show -json is one very long line). An error
    # in the handler never reaches the run. Returns {exit; stdout; stderr}.
    param([Parameter(Mandatory)][System.Diagnostics.ProcessStartInfo] $StartInfo, [scriptblock] $OnLine = { param($Line) Write-TerraformProgressLine -Line $Line })
    $max = [int] (Get-TerraformRules).progress.max_line_length
    $p = [System.Diagnostics.Process]::new()
    $p.StartInfo = $StartInfo
    try {
        $null = $p.Start()
        $p.StandardInput.Close()
        $err = $p.StandardError.ReadToEndAsync()
        $text = [System.Text.StringBuilder]::new()
        $pending = [System.Text.StringBuilder]::new()
        $buffer = [char[]]::new(8192)
        while (($n = $p.StandardOutput.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = [string]::new($buffer, 0, $n)
            $null = $text.Append($chunk)
            $at = 0
            while ($at -lt $chunk.Length) {
                $nl = $chunk.IndexOf([char] 10, $at)
                $end = $(if ($nl -lt 0) { $chunk.Length } else { $nl })
                if ($pending.Length -le $max) { $null = $pending.Append($chunk, $at, $end - $at) }   # past the cap it only waits for its line end
                if ($nl -lt 0) { break }
                Send-TerraformOutputLine -Pending $pending -Max $max -OnLine $OnLine
                $at = $nl + 1
            }
        }
        Send-TerraformOutputLine -Pending $pending -Max $max -OnLine $OnLine
        $p.WaitForExit()
        return [ordered]@{ exit = [int] $p.ExitCode; stdout = $text.ToString(); stderr = [string] $err.GetAwaiter().GetResult() }
    } finally { $p.Dispose() }
}

function Invoke-TerraformRun {
    # One CLI run through the client's runner. The exit code is surfaced: non-zero is the named refusal terraform-failed
    # carrying the code and the first (scrubbed) error line; up to data output_lines_logged scrubbed stderr lines are logged.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Arguments, [Parameter(Mandatory)] $Environment, [Parameter(Mandatory)][string] $What, [AllowEmptyCollection()][string[]] $Secrets = @())
    $si = New-TerraformStartInfo -Binary $Client.Binary -RootDir $Client.RootDir -Arguments $Arguments -Environment $Environment -DataDir (Get-TerraformClientDataDir -Client $Client)
    # C1: each CLI run is a stage event: started here, then done or failed with the seconds it took.
    $stageKind = [string] (Get-TerraformRules).progress.stage_kind
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    Write-StampProgress -Kind $stageKind -Id "terraform $What" -State started
    try { $r = & $Client.Runner $si }
    catch { Write-StampProgress -Kind $stageKind -Id "terraform $What" -State failed -Seconds $clock.Elapsed.TotalSeconds; throw (New-Refusal 'terraform-start-failed' "refused: terraform $What could not start: $($_.Exception.GetType().Name)") }
    finally { foreach ($k in @($Environment.Keys)) { $null = $si.Environment.Remove([string] $k) }; $si = $null }
    $exit = [int] $r.exit
    Write-StampProgress -Kind $stageKind -Id "terraform $What" -State $(if ($exit -eq 0) { 'done' } else { 'failed' }) -Seconds $clock.Elapsed.TotalSeconds
    $stdout = Remove-TerraformSecret -Text ([string] $r.stdout) -Secrets $Secrets
    $stderr = Remove-TerraformSecret -Text ([string] $r.stderr) -Secrets $Secrets
    $r = $null
    Write-StampLog "terraform $What`: exit $exit"
    if ($exit -ne 0) {
        # Not an error for the person: the stage settles it and plans again (Invoke-TerraformStage), so its text is not logged.
        if ($stderr.Contains([string] (Get-TerraformRules).cli.moves_error)) { throw (New-Refusal 'terraform-moves-pending' "refused: terraform $What`: the state still has old addresses of resources that moved in the code") }
        $max = [int] (Get-TerraformRules).cli.output_lines_logged
        $lines = @(($stderr -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        foreach ($l in @($lines | Select-Object -First $max)) { Write-StampLog "  terraform: $l" }
        $first = $(if ($lines.Count -gt 0) { $lines[0] } else { 'no error text' })
        if ($stderr.Contains([string] (Get-TerraformRules).cli.state_lock_error)) {
            throw (New-Refusal 'terraform-state-locked' "refused: terraform $What found the state locked by another run. If one is still going, let it finish. If the last run was killed, its lock is still held: Terraform changed nothing, and the lock has to be released before stamp undo or stamp apply can go on (the lock's id is in the terraform lines above)")
        }
        throw (New-Refusal 'terraform-failed' "refused: terraform $What exited $exit`: $first")
    }
    return [ordered]@{ exit = $exit; stdout = $stdout; stderr = $stderr }
}

function Get-TerraformDataDir {
    # Terraform's own working folder for this stamp: data cli.data_dir under the values file's state folder.
    param([Parameter(Mandatory)][hashtable] $Values)
    $stateDir = Resolve-PriorRecordsDir -Dir ([string] (Get-TerraformRequiredValue -Values $Values -Key 'state_dir'))
    return (Join-Path $stateDir ([string] (Get-TerraformRules).cli.data_dir))
}

function Get-TerraformClientDataDir {
    # The live client carries the values file (New-LiveTerraformClient), and its folder lies under the state folder.
    # A client made by hand around a root of its own, with no values (ci/staged_moves.ps1: a throwaway root in a
    # temporary folder), gets the place Terraform would take itself, said aloud: the root's own .terraform.
    param([Parameter(Mandatory)] $Client)
    if ($Client.PSObject.Properties['Values']) { return (Get-TerraformDataDir -Values $Client.Values) }
    return (Join-Path ([string] $Client.RootDir) '.terraform')
}

function Get-TerraformBaseEnvironment {
    $out = [ordered]@{}
    $env0 = (Get-TerraformRules).cli.environment
    foreach ($k in @($env0.Keys)) { $out[[string] $k] = [string] $env0[$k] }
    return $out
}

function Initialize-TerraformClient {
    # Once per client: the binary, then `version -json` against the pin. Refuses by name before any other run.
    param([Parameter(Mandatory)] $Client)
    if ($Client.Binary) { return }
    $cli = (Get-TerraformRules).cli
    $binary = Get-TerraformBinary -Values $Client.Values
    $Client.Binary = $binary
    try {
        $r = Invoke-TerraformRun -Client $Client -Arguments @($cli.version_arguments | ForEach-Object { [string] $_ }) -Environment (Get-TerraformBaseEnvironment) -What 'version'
        try { $j = ([string] $r.stdout) | ConvertFrom-Json -Depth 8 } catch { throw (New-Refusal 'terraform-version' "refused: terraform version -json at $binary returned a body that is not JSON") }
        $got = [string] (Get-LiveField $j ([string] $cli.version_field))
        if ($got -ne [string] $cli.version) { throw (New-Refusal 'terraform-version' "refused: terraform at $binary is version '$got'; this repository pins $($cli.version) (versions.tf; data/terraform.json cli.version)") }
        Write-StampLog "terraform $got at $binary (platform $([string] (Get-LiveField $j 'platform')))"
    } catch { $Client.Binary = $null; throw }
}

function Get-TerraformDefaultSignerPair {
    # The signer the profile may use (signers/Signer.ps1 Select-Signer holds that rule; nothing here reads it) and its key, found once.
    param([Parameter(Mandatory)][hashtable] $Values)
    $null = Get-TerraformRequiredValue -Values $Values -Key 'client_id'
    return (Get-StampSignerPair -Values $Values)   # lib/clients/Tokens.ps1: the one signer lookup (J10)
}

function Invoke-WithTerraformSession {
    <#
      .SYNOPSIS
      One method call's lifetime: the CLI checked, the assertion endpoint up in a private per-run directory under the
      operator's state_dir, the child environment built (base + the two provider variables + the backend names), init once
      per client, then the body with ($Environment, $Secrets, $RunDir); the endpoint stopped and the run directory (plan
      files, token file) removed however the body ends.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][scriptblock] $Body)
    Initialize-TerraformClient -Client $Client
    $rules = Get-TerraformRules
    $values = $Client.Values
    $tenant = [string] (Get-TerraformRequiredValue -Values $values -Key 'tenant_id')
    $clientId = [string] (Get-TerraformRequiredValue -Values $values -Key 'client_id')
    $stateDir = Resolve-PriorRecordsDir -Dir ([string] (Get-TerraformRequiredValue -Values $values -Key 'state_dir'))
    $pair = $(if ($null -eq $Client.SignerSource) { Get-TerraformDefaultSignerPair -Values $values } else { & $Client.SignerSource })
    $parent = New-PrivateDirectory -Path (Join-Path $stateDir ([string] $rules.oidc.run_dir))
    $runDir = Join-Path $parent ([guid]::NewGuid().ToString('N').Substring(0, 12))
    $endpoint = Start-AssertionEndpoint -Signer $pair.Signer -SignerInfo $pair.Info -ClientId $clientId -TenantId $tenant -RunDir $runDir
    $environment = $null
    try {
        $provider = Get-ProviderEnvironment -Endpoint $endpoint
        $url = [string] $provider[[string] $rules.oidc.provider_variables.url]
        $token = [string] $provider[[string] $rules.oidc.provider_variables.token]
        $environment = Get-TerraformBaseEnvironment
        $environment[[string] $rules.oidc.provider_variables.url] = $url
        $environment[[string] $rules.oidc.provider_variables.token] = $token
        $environment[[string] $rules.oidc.backend_environment.url] = $url
        $environment[[string] $rules.oidc.backend_environment.token] = $token
        foreach ($k in @($rules.backend.environment_fixed.Keys)) { $environment[[string] $k] = [string] $rules.backend.environment_fixed[$k] }
        foreach ($k in @($rules.backend.environment_from_values.Keys)) { $environment[[string] $k] = [string] (Get-TerraformRequiredValue -Values $values -Key ([string] $rules.backend.environment_from_values[$k])) }
        $secrets = @($token, $url)
        $provider = $null
        if (-not $Client.Initialized) {
            $args0 = @($rules.backend.init_arguments | ForEach-Object { [string] $_ })
            foreach ($k in @($rules.backend.config_from_values.Keys | Sort-Object)) { $args0 += "-backend-config=$k=$([string] (Get-TerraformRequiredValue -Values $values -Key ([string] $rules.backend.config_from_values[$k])))" }
            foreach ($k in @($rules.backend.config_fixed.Keys | Sort-Object)) { $args0 += "-backend-config=$k=$([string] $rules.backend.config_fixed[$k])" }
            $null = Invoke-TerraformRun -Client $Client -Arguments $args0 -Environment $environment -What 'init' -Secrets $secrets
            $Client.Initialized = $true
        }
        return (& $Body $environment $secrets $endpoint.RunDir)
    } finally {
        if ($null -ne $environment) { foreach ($k in @($environment.Keys)) { $environment[$k] = $null }; $environment = $null }
        Stop-AssertionEndpoint -Endpoint $endpoint
        if (Test-Path -LiteralPath $runDir) { Remove-Item -LiteralPath $runDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Get-TerraformMoves {
    # The moves a plan reports (terraform show -json, previous_address in resource_changes and in resource_drift, each once):
    # @{ from; to } rows, ordered so that no move goes to an address that another one still has to leave. A ring of moves
    # refuses. Callers wrap in @().
    param([Parameter(Mandatory)][AllowEmptyString()][string] $ShowJson)
    try { $plan = $ShowJson | ConvertFrom-Json -Depth 64 } catch { throw (New-Refusal 'terraform-show-shape' 'refused: terraform show -json returned a body that is not JSON') }
    $left = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($rc in @(@(Get-LiveField $plan 'resource_changes') + @(Get-LiveField $plan 'resource_drift') | Where-Object { $null -ne $_ })) {
        $from = [string] (Get-LiveField $rc 'previous_address'); $to = [string] (Get-LiveField $rc 'address')
        if ($from -and $to -and $from -cne $to -and $seen.Add($from)) { $left.Add([ordered]@{ from = $from; to = $to }) }
    }
    while ($left.Count -gt 0) {
        $free = @($left | Where-Object { $to = $_.to; @($left | Where-Object { $_.from -ceq $to }).Count -eq 0 })
        if ($free.Count -eq 0) { throw (New-Refusal 'terraform-moves-ring' "refused: $($left.Count) moved resources wait for each other's address; nothing was written") }
        foreach ($m in $free) { $m; $null = $left.Remove($m) }
    }
}

function Invoke-TerraformSettleMoves {
    # Writes the new addresses of moved resources into the state (data commands.settle_comment), so that a targeted plan is
    # possible. The plan it makes is only read, never applied.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $StageName, [Parameter(Mandatory)] $Environment, [AllowEmptyCollection()][string[]] $Secrets, [Parameter(Mandatory)][string] $RunDir)
    $c = (Get-TerraformRules).commands
    Write-StampLog ([string] $c.settle_line).Replace('{stage}', $StageName)
    $planFile = Join-Path $RunDir "moves-$([string] $c.plan_file_name)"
    $listFailed = { param($Record)
        $ex = $Record.Exception
        while ($null -ne $ex -and $ex -isnot [StampRefusal]) { $ex = $ex.InnerException }
        if ($null -eq $ex -or $ex.Reason -cne 'terraform-failed') { throw $Record }
        throw (New-Refusal 'terraform-moves-list-failed' ([string] $c.moves_list_failed_line).Replace('{reason}', ($ex.Message -replace '^refused: ', '')).Replace('{stage}', $StageName))
    }
    $refused = $null; $shown = $null
    try {
        # A rule of the code (a precondition) may refuse this plan. Terraform writes the plan file all the same, marked errored,
        # and its rows still name the moves; the stage's own plan, made again after this, is what decides. With no file, or no
        # move in it, the refusal of this plan is the answer.
        try { $null = Invoke-TerraformRun -Client $Client -Arguments (@($c.plan_arguments | ForEach-Object { [string] $_ }) + @("$($c.plan_out_flag)=$planFile")) -Environment $Environment -What 'plan (moves)' -Secrets $Secrets }
        catch { $refused = $_; if (-not (Test-Path -LiteralPath $planFile)) { & $listFailed $refused } }
        try { $shown = Invoke-TerraformRun -Client $Client -Arguments (@($c.show_arguments | ForEach-Object { [string] $_ }) + @($planFile)) -Environment $Environment -What 'show (moves)' -Secrets $Secrets }
        catch { & $listFailed $(if ($null -ne $refused) { $refused } else { $_ }) }
    } finally { if (Test-Path -LiteralPath $planFile) { Remove-Item -LiteralPath $planFile -Force -ErrorAction SilentlyContinue } }
    $moves = @(Get-TerraformMoves -ShowJson ([string] $shown.stdout))
    if ($null -ne $refused -and $moves.Count -eq 0) { & $listFailed $refused }
    foreach ($m in $moves) { $null = Invoke-TerraformRun -Client $Client -Arguments (@($c.settle_move_arguments | ForEach-Object { [string] $_ }) + @([string] $m.from, [string] $m.to)) -Environment $Environment -What 'state mv' -Secrets $Secrets }
    Write-StampLog ([string] $c.settled_line).Replace('{stage}', $StageName).Replace('{count}', [string] $moves.Count)
}

function Invoke-TerraformStage {
    # One stage: plan -out, show -json (the summary, logged), then apply <planfile> when -ApplyIt. Returns the summary.
    # Before the apply, a delete or replace that -Planned does not list refuses (Assert-DestructionPlanned); -Destroying is
    # Destroy's own call, where deleting is the point.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $StageName, [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $StageArguments, [Parameter(Mandatory)] $Environment, [AllowEmptyCollection()][string[]] $Secrets, [Parameter(Mandatory)][string] $RunDir, [switch] $ApplyIt, [switch] $Destroying, [AllowNull()][AllowEmptyCollection()] $Planned = $null)
    $c = (Get-TerraformRules).commands
    $planFile = Join-Path $RunDir "$StageName-$([string] $c.plan_file_name)"
    try {
        $plan = { $null = Invoke-TerraformRun -Client $Client -Arguments (ConvertTo-TerraformStageArguments -StageArguments $StageArguments -PlanFile $planFile -For plan) -Environment $Environment -What "plan ($StageName)" -Secrets $Secrets }
        try { & $plan }
        catch {
            $ex = $_.Exception
            while ($null -ne $ex -and $ex -isnot [StampRefusal]) { $ex = $ex.InnerException }
            if ($null -eq $ex -or $ex.Reason -cne 'terraform-moves-pending') { throw }
            Invoke-TerraformSettleMoves -Client $Client -StageName $StageName -Environment $Environment -Secrets $Secrets -RunDir $RunDir
            & $plan   # once: a second refusal is the run's
        }
        $shown = Invoke-TerraformRun -Client $Client -Arguments (@($c.show_arguments | ForEach-Object { [string] $_ }) + @($planFile)) -Environment $Environment -What "show ($StageName)" -Secrets $Secrets
        $summary = Get-TerraformPlanSummary -ShowJson ([string] $shown.stdout)
        Write-StampLog "terraform plan ($StageName): $($summary.resources_planned) resource change(s); $(@(Get-CaStateChangeLines -Changes @($summary.ca_state_changes)) -join '; ')"
        $summary.changes = @(foreach ($c in @($summary.changes)) { New-ChangeRow -Stage $StageName -Change $c })
        foreach ($line in @(Get-TerraformChangeLines -Changes @($summary.changes))) { Write-StampLog $line }
        if ($ApplyIt) {
            if (-not $Destroying) { Assert-DestructionPlanned -Stage $StageName -Changes $summary.changes -Planned $Planned }
            $null = Invoke-TerraformRun -Client $Client -Arguments (ConvertTo-TerraformStageArguments -StageArguments $StageArguments -PlanFile $planFile -For apply) -Environment $Environment -What "apply ($StageName)" -Secrets $Secrets
        }
        return $summary
    } finally { if (Test-Path -LiteralPath $planFile) { Remove-Item -LiteralPath $planFile -Force -ErrorAction SilentlyContinue } }
}

function New-LiveTerraformClient {
    <#
      .SYNOPSIS
      The live Terraform client. Plan($values, $variables) -> @{ resources_planned; ca_state_changes; changes }; Apply($planId, $stages,
      $variables, $plannedChanges) -> @{ resources_changed; changes }; Destroy($stages) -> @{ resources_changed; changes }: the fake's surface. changes
      is one row @{ stage; address; action; attributes (names, on an update or a replace) } per resource a stage changes. Construction touches
      nothing (no binary lookup, no process), so the harness can inspect the surface offline.
    #>
    param([hashtable] $Values, [scriptblock] $Runner, [scriptblock] $SignerSource, [string] $RootDir)
    if ($null -eq $Values) { $Values = @{} }
    if (-not $Runner) { $Runner = { param($StartInfo) Invoke-TerraformProcess -StartInfo $StartInfo } }
    if (-not $RootDir) { $RootDir = Get-RepoRoot }
    $client = [pscustomobject]@{ kind = 'live'; name = 'Terraform'; Values = $Values; Runner = $Runner; SignerSource = $SignerSource; RootDir = $RootDir; Binary = $null; Initialized = $false }
    $client | Add-Member -MemberType ScriptMethod -Name Plan -Value {
        param($values, $variables)
        $self = $this
        if ($values -is [hashtable] -and $values.Count -gt 0) { $self.Values = $values }
        $rootVars = Get-TerraformRootVariables -Values $self.Values
        $perCall = $variables
        $full = @('apply', '-input=false')   # the whole root, no target: the stage the summary before confirmation describes
        return (Invoke-WithTerraformSession -Client $self -Body {
            param($Environment, $Secrets, $RunDir)
            $e = [ordered]@{}
            foreach ($k in @($Environment.Keys)) { $e[[string] $k] = $Environment[$k] }
            foreach ($k in @($rootVars.Keys)) { $e[[string] $k] = $rootVars[$k] }
            if ($null -ne $perCall) { foreach ($k in @($perCall.Keys)) { $e[[string] $k] = [string] $perCall[$k] } }
            $summary = Invoke-TerraformStage -Client $self -StageName 'plan' -StageArguments $full -Environment $e -Secrets $Secrets -RunDir $RunDir
            return [ordered]@{ resources_planned = [int] $summary.resources_planned; ca_state_changes = @($summary.ca_state_changes); changes = @($summary.changes) }
        })
    }
    $client | Add-Member -MemberType ScriptMethod -Name Apply -Value {
        param($planId, $stages, $variables, $plannedChanges)
        $self = $this
        $allowed = $plannedChanges
        if ($null -eq $allowed) { Assert-DestructionPlanned -Stage '(none)' -Changes @() -Planned $null }   # before any process
        $rootVars = Get-TerraformRootVariables -Values $self.Values
        $perCall = $variables
        $planName = [string] $planId
        $list = @($stages | Where-Object { $null -ne $_ })
        if ($list.Count -eq 0) { throw (New-Refusal 'terraform-stage-arguments' 'refused: Apply was given no stages') }
        return (Invoke-WithTerraformSession -Client $self -Body {
            param($Environment, $Secrets, $RunDir)
            $e = [ordered]@{}
            foreach ($k in @($Environment.Keys)) { $e[[string] $k] = $Environment[$k] }
            foreach ($k in @($rootVars.Keys)) { $e[[string] $k] = $rootVars[$k] }
            if ($null -ne $perCall) { foreach ($k in @($perCall.Keys)) { $e[[string] $k] = [string] $perCall[$k] } }
            $changed = 0
            $changes = @()
            foreach ($st in $list) {
                $summary = Invoke-TerraformStage -Client $self -StageName ([string] $st.name) -StageArguments @($st.arguments | ForEach-Object { [string] $_ }) -Environment $e -Secrets $Secrets -RunDir $RunDir -ApplyIt -Planned $allowed
                $changed += [int] $summary.resources_planned
                $changes += @($summary.changes)
            }
            Write-StampLog "terraform apply (plan $planName): $($list.Count) stage(s), $changed resource change(s)"
            return [ordered]@{ resources_changed = $changed; changes = @($changes) }
        })
    }
    $client | Add-Member -MemberType ScriptMethod -Name Destroy -Value {
        param($stages)
        $self = $this
        $rootVars = Get-TerraformRootVariables -Values $self.Values -ForDestroy
        $list = @($stages | Where-Object { $null -ne $_ })
        if ($list.Count -eq 0) { throw (New-Refusal 'terraform-stage-arguments' 'refused: Destroy was given no stages') }
        return (Invoke-WithTerraformSession -Client $self -Body {
            param($Environment, $Secrets, $RunDir)
            $e = [ordered]@{}
            foreach ($k in @($Environment.Keys)) { $e[[string] $k] = $Environment[$k] }
            foreach ($k in @($rootVars.Keys)) { $e[[string] $k] = $rootVars[$k] }
            $changed = 0
            $changes = @()
            foreach ($st in $list) {
                $last = [object]::ReferenceEquals($st, $list[-1])
                # B: an error is marked with the stage it stopped in, so undo can say which one without reading the text.
                try { $summary = Invoke-TerraformStage -Client $self -StageName ([string] $st.name) -StageArguments @($st.arguments | ForEach-Object { [string] $_ }) -Environment $e -Secrets $Secrets -RunDir $RunDir -ApplyIt -Destroying }
                catch {
                    # The list of moved addresses comes from a normal plan, and what stops that plan, or leaves the list
                    # short, must not stop undo: this stage is left out, and the last one, which has no target, removes
                    # everything (Terraform allows that with moves pending, and still goes by its own dependencies).
                    $ex = $_.Exception
                    while ($null -ne $ex -and $ex -isnot [StampRefusal]) { $ex = $ex.InnerException }
                    if (-not $last -and $null -ne $ex -and $ex.Reason -cin 'terraform-moves-list-failed', 'terraform-moves-pending') { Write-StampLog ([string] (Get-TerraformRules).commands.destroy_without_order_line).Replace('{stage}', [string] $st.name); continue }
                    Set-FailedStageName -Exception $_.Exception -Stage ([string] $st.name); throw
                }
                $changed += [int] $summary.resources_planned
                $changes += @($summary.changes)
            }
            Write-StampLog "terraform destroy: $($list.Count) stage(s), $changed resource change(s)"
            return [ordered]@{ resources_changed = $changed; changes = @($changes) }
        })
    }
    return $client
}
