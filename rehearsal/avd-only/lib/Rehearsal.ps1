# Rehearsal helpers (job J5, brief checks 4 and 5). Dot-sourced by Start-Rehearsal.ps1, Stop-Rehearsal.ps1 and the
# tests. Refusals, JSON reading, the run log and the typed-line reader come from the wrapper's own lib (one copy).
# Every rule here (the group prefix, the tag key, the state file name, the wait cap, the session host pass rule, the
# network watcher names, the values keys) is read from data/avd.json "rehearsal".
Set-StrictMode -Version Latest

$script:RehearsalRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:RehearsalRepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
. (Join-Path $script:RehearsalRepoRoot 'lib' 'Common.ps1')
. (Join-Path $script:RehearsalRepoRoot 'lib' 'Confirm.ps1')

function Get-RehearsalRepoRoot { return $script:RehearsalRepoRoot }
function Get-RehearsalRoot { return $script:RehearsalRoot }

function Get-RehearsalRules {
    # The "rehearsal" section of data/avd.json.
    return (Read-JsonFile (Join-Path $script:RehearsalRepoRoot 'data' 'avd.json')).rehearsal
}

function Test-RehearsalGroupName {
    # Refuses by name a resource group that does not carry the rehearsal prefix (ordinal, case-sensitive), or that
    # is the bare prefix. Both scripts call this before anything else, so teardown can only target a rehearsal group.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Name, [Parameter(Mandatory)] $Rules)
    $prefix = [string] $Rules.resource_group_prefix
    if ([string]::IsNullOrWhiteSpace($prefix)) { throw (New-Refusal 'rehearsal-prefix-undefined' 'data/avd.json rehearsal.resource_group_prefix is empty') }
    if (-not $Name.StartsWith($prefix, [System.StringComparison]::Ordinal) -or $Name.Length -le $prefix.Length) {
        throw (New-Refusal 'rehearsal-group-prefix' "refused: resource group '$Name' does not start with the rehearsal prefix '$prefix' (plus a suffix)")
    }
    return $true
}

function Read-RehearsalValues {
    # The operator's values file: exactly the keys named in data (rehearsal.values_keys), the subscription a lowercase
    # GUID, the group carrying the rehearsal prefix. state_dir is resolved separately (Resolve-RehearsalStateDir).
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)] $Rules)
    $v = Read-JsonFile $Path
    $allowed = @($Rules.values_keys)
    foreach ($k in @($v.Keys)) { if ($allowed -cnotcontains $k) { throw (New-Refusal 'values-key-unknown' "refused: values file key '$k' is not one of: $($allowed -join ', ')") } }
    foreach ($k in 'subscription_id', 'resource_group_name', 'state_dir') {
        if (-not $v.ContainsKey($k) -or [string]::IsNullOrWhiteSpace([string] $v[$k])) { throw (New-Refusal 'values-key-missing' "refused: values file lacks '$k'") }
    }
    $sub = [string] $v.subscription_id
    if ($sub -cnotmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { throw (New-Refusal 'subscription-id-shape' 'refused: subscription_id must be a lowercase GUID') }
    Test-RehearsalGroupName -Name ([string] $v.resource_group_name) -Rules $Rules | Out-Null
    # The default region and the allowed list are data (rehearsal.default_location, regions.allowed); the module's
    # precondition refuses an unlisted region too, but only at plan time.
    if (-not $v.ContainsKey('location')) { $v.location = [string] $Rules.default_location }
    $regions = @((Read-JsonFile (Join-Path $script:RehearsalRepoRoot 'data' 'avd.json')).regions.allowed)
    if ($regions -cnotcontains [string] $v.location) { throw (New-Refusal 'location-not-allowed' "refused: location '$($v.location)' is not on data/avd.json regions.allowed") }
    if ($v.ContainsKey('use_existing_group') -and $v.use_existing_group -isnot [bool]) {
        throw (New-Refusal 'values-use-existing-group' 'refused: use_existing_group must be true or false (JSON boolean)')
    }
    return $v
}

function Test-RehearsalExistingGroup {
    # Fleet identity design v2 section 6: existing-group mode. The group was made (and is owned) by someone else, for
    # example the fleet-test identity's bootstrap, which holds its only role assignment there: the rehearsal deploys
    # into it and Stop KEEPS it. Default false.
    param([Parameter(Mandatory)][hashtable] $Values)
    return ($Values.ContainsKey('use_existing_group') -and $Values.use_existing_group -eq $true)
}

function Test-PrivateDirectory {
    <#
      .SYNOPSIS
      True when the directory is reachable by the current OS user only: POSIX mode 0700 with the current user as
      owner, or a protected Windows ACL whose every rule names the current user's SID. The directory twin of
      lib/assertion-endpoint Test-PrivateFile (which checks files only and is J3 code, left untouched).
    #>
    param([Parameter(Mandatory)][string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    if ($IsWindows) {
        $acl = [System.IO.FileSystemAclExtensions]::GetAccessControl([System.IO.DirectoryInfo]::new($Path))
        if (-not $acl.AreAccessRulesProtected) { return $false }
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
        if ($rules.Count -lt 1) { return $false }
        foreach ($rule in $rules) {
            if ($rule.IdentityReference.Value -ne $me) { return $false }
            if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { return $false }
        }
        return $true
    }
    $mode = [System.IO.File]::GetUnixFileMode($Path)
    $expected = [System.IO.UnixFileMode] 'UserRead, UserWrite, UserExecute'
    if ($mode -ne $expected) { return $false }
    $owner = [string] (Get-Item -LiteralPath $Path).User
    return ($owner -eq [Environment]::UserName)
}

function Resolve-RehearsalStateDir {
    # [R1] State holds the registration token and the admin password in plain text, so the state directory must exist,
    # lie OUTSIDE the repository working tree, and be private to the current user (0700, or an own-user-only ACL).
    param([Parameter(Mandatory)][string] $Path, [string] $RepoRoot = $script:RehearsalRepoRoot)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw (New-Refusal 'state-dir-missing' "refused: state_dir '$Path' is not an existing directory (create it yourself, mode 0700)")
    }
    $full = (Resolve-Path -LiteralPath $Path).Path.TrimEnd([System.IO.Path]::DirectorySeparatorChar)
    $repo = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd([System.IO.Path]::DirectorySeparatorChar)
    $cmp = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    if ($full.Equals($repo, $cmp) -or $full.StartsWith($repo + [System.IO.Path]::DirectorySeparatorChar, $cmp)) {
        throw (New-Refusal 'state-dir-in-repo' "refused: state_dir '$full' is inside the repository working tree '$repo'")
    }
    if (-not (Test-PrivateDirectory -Path $full)) {
        throw (New-Refusal 'state-dir-mode' "refused: state_dir '$full' must be mode 0700 and owned by the current user (on Windows: an ACL naming only the current user)")
    }
    return $full
}

function Get-RehearsalStatePaths {
    param([Parameter(Mandatory)][string] $StateDir, [Parameter(Mandatory)] $Rules)
    $state = Join-Path $StateDir ([string] $Rules.state_file_name)
    return [ordered]@{
        state   = $state
        backup  = "$state.backup"
        varfile = (Join-Path $StateDir 'rehearsal.tfvars.json')
    }
}

function Write-RehearsalVarFile {
    # The Terraform inputs, written inside the private state directory (never in the repo; *.tfvars.json is gitignored
    # and refused by the repo gate anyway). No entra_join key exists: the root passes the literal false [R3].
    param([Parameter(Mandatory)][hashtable] $Values, [Parameter(Mandatory)][string] $Path)
    $tf = [ordered]@{
        subscription_id     = [string] $Values.subscription_id
        resource_group_name = [string] $Values.resource_group_name
        location            = [string] $Values.location
    }
    if ($Values.ContainsKey('vm_size')) { $tf.vm_size = [string] $Values.vm_size }
    if ($Values.ContainsKey('use_existing_group')) { $tf.use_existing_group = [bool] $Values.use_existing_group }
    Write-JsonFile -Path $Path -Value $tf
    return $Path
}

function Test-DesktopVirtualizationProvider {
    # The Microsoft.DesktopVirtualization resource provider must be registered on the subscription (AVD prerequisites).
    # $Az.ProviderShow stands for `az provider show --namespace <ns>` (field registrationState).
    param([Parameter(Mandatory)] $Az)
    $ns = 'Microsoft.DesktopVirtualization'
    $p = $Az.ProviderShow($ns)
    $state = if ($null -ne $p -and $p.ContainsKey('registrationState')) { [string] $p.registrationState } else { '' }
    if ($state -cne 'Registered') {
        throw (New-Refusal 'provider-not-registered' "refused: resource provider $ns is '$state', not Registered (az provider register --namespace $ns, then wait for Registered)")
    }
    return $true
}

function Show-RehearsalSubscription {
    # [S3] Prints the subscription NAME and id from `az account show` (fields name, id) and refuses by name when the
    # signed-in subscription is not the one in the values file.
    param([Parameter(Mandatory)] $Az, [Parameter(Mandatory)][string] $ExpectedId)
    $acct = $Az.AccountShow()
    if ($null -eq $acct -or -not $acct.ContainsKey('id') -or -not (Test-Guid ([string] $acct.id))) {
        throw (New-Refusal 'subscription-unreadable' 'refused: az account show returned no subscription id (sign in with az login first)')
    }
    $id = ([string] $acct.id).ToLowerInvariant()
    $name = if ($acct.ContainsKey('name')) { [string] $acct.name } else { '(no name)' }
    Write-StampLog "subscription: $name ($id)"
    if ($id -cne $ExpectedId) {
        throw (New-Refusal 'subscription-mismatch' "refused: the signed-in subscription $id is not the values file's $ExpectedId")
    }
    return [ordered]@{ id = $id; name = $name }
}

function Confirm-RehearsalSubscriptionId {
    # The typed confirmation of the subscription id (design v1k section 3: a deliberate gate before apply).
    param([Parameter(Mandatory)][string] $ExpectedId, [scriptblock] $Reader)
    $typed = (Read-TypedLine -Prompt 'Type the subscription id to apply into' -Reader $Reader).Trim()
    if ([string]::IsNullOrWhiteSpace($typed)) { throw (New-Refusal 'confirm-subscription-empty' 'refused: no subscription id was typed') }
    if ($typed -cne $ExpectedId) { throw (New-Refusal 'confirm-subscription-mismatch' 'refused: the typed subscription id does not match the signed-in subscription') }
    return $true
}

function Invoke-RehearsalTerraform {
    # Runs one terraform command in the rehearsal root and logs every output line. Callers never ask for
    # `output -json` or `show`: those print sensitive outputs in clear, and the run log must hold no secret [R2].
    param([Parameter(Mandatory)] $Tf, [Parameter(Mandatory)][string[]] $Arguments, [switch] $Quiet)
    if ($Arguments[0] -ceq 'output' -and ($Arguments -ccontains '-json')) { throw (New-Refusal 'terraform-output-json' 'refused: terraform output -json would print sensitive outputs into the run log') }
    if ($Arguments[0] -ceq 'show') { throw (New-Refusal 'terraform-show' 'refused: terraform show would print state (token and password) into the run log') }
    $r = $Tf.Run($Arguments)
    if (-not $Quiet) { foreach ($line in @($r.lines)) { Write-StampLog "terraform: $line" } }
    return $r
}

function Get-RehearsalOutput {
    # One non-sensitive output by name through `terraform output -raw <name>`; the names a caller may ask for are
    # fixed here, so a sensitive output added later cannot be read into the log by mistake.
    param([Parameter(Mandatory)] $Tf, [Parameter(Mandatory)][string] $Name)
    $allowed = @('resource_group_name', 'host_pool_name', 'host_pool_id', 'session_host_name', 'desktop_object_id', 'entra_join_extension_count')
    if ($allowed -cnotcontains $Name) { throw (New-Refusal 'output-not-allowed' "refused: output '$Name' is not one the rehearsal reads back") }
    $r = Invoke-RehearsalTerraform -Tf $Tf -Arguments @('output', '-no-color', '-raw', $Name) -Quiet
    if ($r.exit -ne 0) { throw (New-Refusal 'output-unreadable' "refused: terraform output -raw $Name exited $($r.exit)") }
    return ([string] (@($r.lines) -join "`n")).Trim()
}

function Get-SessionHostsUrl {
    param([Parameter(Mandatory)][string] $SubscriptionId, [Parameter(Mandatory)][string] $ResourceGroup, [Parameter(Mandatory)][string] $HostPool, [Parameter(Mandatory)][string] $ApiVersion)
    return "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.DesktopVirtualization/hostPools/$HostPool/sessionHosts?api-version=$ApiVersion"
}

function Test-SessionHostPass {
    # [S1, B1 of review 3855cbfa] One session host against data rehearsal.session_host_pass. Pass = the status is one of
    # accepted_statuses, lastHeartBeat is at or after $Since (the moment apply began: an unjoined host's lastHeartBeat is set
    # once, at registration, and does not advance; see Wait-RehearsalSessionHost), every required_succeeded check reports succeeded_result,
    # and every other reported check either succeeded or is one of expected_failures (the domain checks an unjoined host
    # fails). Returns state 'pass' or 'wait' with the reasons, by check name; never a host name. Field names are the ARM
    # SessionHost's: properties.status, properties.lastHeartBeat, properties.sessionHostHealthCheckResults[].healthCheckName
    # and .healthCheckResult.
    param([Parameter(Mandatory)] $SessionHost, [Parameter(Mandatory)] $Pass, [Parameter(Mandatory)][datetime] $Since)
    $reasons = [System.Collections.Generic.List[string]]::new()
    $p = if ($SessionHost.ContainsKey('properties')) { $SessionHost.properties } else { @{} }
    $status = if ($p.ContainsKey('status')) { [string] $p.status } else { '' }
    if (@($Pass.accepted_statuses) -cnotcontains $status) { $reasons.Add("status '$status' is not one of: $(@($Pass.accepted_statuses) -join ', ')") }
    $beat = $null
    if ($p.ContainsKey('lastHeartBeat') -and -not [string]::IsNullOrWhiteSpace([string] $p.lastHeartBeat)) {
        try { $beat = [System.DateTimeOffset]::Parse([string] $p.lastHeartBeat, [System.Globalization.CultureInfo]::InvariantCulture).UtcDateTime } catch { $beat = $null }
    }
    if ($null -eq $beat -or $beat -lt $Since.ToUniversalTime()) { $reasons.Add('no heartbeat since the apply began') }
    $ok = [string] $Pass.succeeded_result
    $results = @{}
    $reported = @(if ($p.ContainsKey('sessionHostHealthCheckResults')) { $p.sessionHostHealthCheckResults })
    foreach ($r in $reported) { $results[[string] $r.healthCheckName] = [string] $r.healthCheckResult }
    $expectedSeen = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($results.Keys | Sort-Object)) {
        if (@($Pass.expected_failures) -ccontains $name) { if ($results[$name] -cne $ok) { $expectedSeen.Add($name) }; continue }
        if ($results[$name] -cne $ok) { $reasons.Add("$name $($results[$name])") }
    }
    foreach ($name in @($Pass.required_succeeded)) {
        if (-not $results.ContainsKey($name)) { $reasons.Add("$name not reported yet") }
    }
    return [ordered]@{ state = $(if ($reasons.Count -eq 0) { 'pass' } else { 'wait' }); status = $status; reasons = @($reasons); expected_failed = @($expectedSeen) }
}

function Wait-RehearsalSessionHost {
    # [S1] Reads the host pool's session hosts back (ARM GET .../hostPools/{name}/sessionHosts, data rehearsal.session_hosts_source;
    # $Az.RestGet stands for `az rest --method get --url <url>`, body value[] of SessionHost) until one passes
    # Test-SessionHostPass, with the wait cap from data. The rehearsal host joins nothing, so "pass" means registered and
    # healthy except the expected domain checks, never "a user can connect". Anything else at the cap is a named failure
    # naming the checks; the state stays, so Stop-Rehearsal can still clean up. Counts only: the hosts' names are not logged.
    # -Since is the moment the apply began. The heartbeat must be at or after it, not after the wait began: an unjoined host's
    # lastHeartBeat is written once, at registration (during the apply's run command), and does not advance afterwards even
    # while the agent is connected to the broker and running its health checks (live rehearsal 2026-12-21: lastHeartBeat
    # unchanged for 24 minutes with the agent live; a restart of RDAgentBootLoader moved updateState, not lastHeartBeat).
    param([Parameter(Mandatory)] $Az, [Parameter(Mandatory)] $Clock, [Parameter(Mandatory)][string] $SubscriptionId,
        [Parameter(Mandatory)][string] $ResourceGroup, [Parameter(Mandatory)][string] $HostPool, [Parameter(Mandatory)] $Rules,
        [Parameter(Mandatory)][datetime] $Since)
    $url = Get-SessionHostsUrl -SubscriptionId $SubscriptionId -ResourceGroup $ResourceGroup -HostPool $HostPool -ApiVersion ([string] $Rules.session_hosts_api_version)
    $pass = $Rules.session_host_pass
    $cap = [timespan]::FromMinutes([double] $Rules.session_host_wait_minutes)
    $poll = [int] $Rules.session_host_poll_seconds
    $start = [datetime] $Clock.Now()
    $polls = 0
    $lastCount = 0
    $lastReasons = @()
    while ($true) {
        $polls++
        $body = $Az.RestGet($url)
        $hosts = @()
        if ($null -ne $body -and $body.ContainsKey('value')) { $hosts = @($body.value) }
        $lastCount = $hosts.Count
        $checked = @(foreach ($h in $hosts) { Test-SessionHostPass -SessionHost $h -Pass $pass -Since $Since })
        $passed = @($checked | Where-Object { $_.state -ceq 'pass' })
        if ($passed.Count -gt 0) {
            $exp = if (@($passed[0].expected_failed).Count -gt 0) { @($passed[0].expected_failed) -join ', ' } else { 'none' }
            Write-StampLog "session hosts registered: $lastCount; healthy except the expected unjoined checks: $exp; status: $($passed[0].status) (after $polls poll(s))"
            return [ordered]@{ registered = $lastCount; status = $passed[0].status; expected_failed = @($passed[0].expected_failed); polls = $polls }
        }
        $lastReasons = @(if ($checked.Count -gt 0) { $checked[0].reasons })   # @() keeps one reason an array (StrictMode .Count)
        $elapsed = ([datetime] $Clock.Now()) - $start
        if ($elapsed -ge $cap) { break }
        $why = if ($lastReasons.Count -gt 0) { $lastReasons -join '; ' } else { 'no session host yet' }
        Write-StampLog "session hosts registered: $lastCount; not yet: $why; waiting (poll $polls, $([int] $elapsed.TotalSeconds) s of $([int] $cap.TotalSeconds) s)"
        $Clock.Sleep($poll)
    }
    if ($lastCount -eq 0) { throw (New-Refusal 'session-host-not-registered' "failed: no session host registered in host pool after $([int] $cap.TotalMinutes) minutes; run Stop-Rehearsal to clean up") }
    throw (New-Refusal 'session-host-not-healthy' "failed: after $([int] $cap.TotalMinutes) minutes the session host is not healthy: $($lastReasons -join '; '); run Stop-Rehearsal to clean up")
}

function Test-RehearsalClean {
    # Stop's VERIFY: the rehearsal group is gone (`az group exists --name`, a bare true/false), no resource anywhere in
    # the subscription still carries the rehearsal tag (`az resource list --tag <key>=<group>`, fields id/type), and
    # [S2] NetworkWatcherRG / NetworkWatcher_<region> are named as Azure's own, left in place. Counts only.
    # -KeepGroup (existing-group mode, design v2 section 6): the group is not the rehearsal's to delete, so its presence
    # is expected and not verified away; the tagged-leftover check below is the whole verify. No path here deletes a group.
    # The tag listing is the subscription-wide ARM resource list, which is eventually consistent: live rehearsal 2026-12-21,
    # it still listed the virtual network 4 seconds after terraform reported it destroyed (a direct GET already said not
    # found). So the listing is polled until it is empty or the cap from data (leftover_wait_minutes, leftover_poll_seconds)
    # is reached; the rule itself is unchanged: 0 leftovers, or a named refusal with the count.
    param([Parameter(Mandatory)] $Az, [Parameter(Mandatory)] $Clock, [Parameter(Mandatory)][string] $ResourceGroup, [Parameter(Mandatory)][string] $Location, [Parameter(Mandatory)] $Rules, [switch] $KeepGroup)
    $exists = [bool] $Az.GroupExists($ResourceGroup)
    if ($KeepGroup) {
        Write-StampLog "verify: existing-group mode: resource group '$ResourceGroup' kept (exists: $($exists.ToString().ToLowerInvariant()))"
    } else {
        if ($exists) { throw (New-Refusal 'rehearsal-group-still-exists' "refused: resource group '$ResourceGroup' still exists after destroy; state kept") }
        Write-StampLog "verify: resource group '$ResourceGroup' exists: false"
    }
    $cap = [timespan]::FromMinutes([double] $Rules.leftover_wait_minutes)
    $poll = [int] $Rules.leftover_poll_seconds
    $began = [datetime] $Clock.Now()
    $polls = 0
    while ($true) {
        $polls++
        $leftovers = @($Az.ResourceListByTag([string] $Rules.tag_key, $ResourceGroup))
        Write-StampLog "verify: resources tagged $($Rules.tag_key)=$ResourceGroup : $($leftovers.Count) (poll $polls)"
        if ($leftovers.Count -eq 0) { break }
        $elapsed = ([datetime] $Clock.Now()) - $began
        if ($elapsed -ge $cap) { break }
        Write-StampLog "verify: the resource list is eventually consistent; waiting $poll s ($([int] $elapsed.TotalSeconds) s of $([int] $cap.TotalSeconds) s)"
        $Clock.Sleep($poll)
    }
    if ($leftovers.Count -gt 0) {
        foreach ($l in $leftovers) { Write-StampLog "  leftover: $($l.type) $($l.id)" }
        throw (New-Refusal 'rehearsal-leftovers' "refused: $($leftovers.Count) resource(s) still carry the rehearsal tag after $([int] $cap.TotalMinutes) minutes; state kept")
    }
    $nwRg = [string] $Rules.network_watcher_resource_group
    $nwName = "$($Rules.network_watcher_name_prefix)$Location"
    $watchers = 0
    if ([bool] $Az.GroupExists($nwRg)) {
        $watchers = @($Az.NetworkWatcherList() | Where-Object { $_.resourceGroup -eq $nwRg -and $_.name -eq $nwName }).Count
        Write-StampLog "note: $nwRg present with $watchers $nwName : created by Azure automatically, not by the rehearsal; left in place"
    }
    return [ordered]@{ group_exists = $exists; leftovers = 0; network_watchers = $watchers }
}

function Remove-RehearsalState {
    # Only after the verify passed: the state file AND terraform.tfstate.backup (the backup still holds the last token
    # and password), plus the var file. Returns the number of files removed.
    param([Parameter(Mandatory)] $Paths)
    $removed = 0
    foreach ($p in @($Paths.state, $Paths.backup, $Paths.varfile)) {
        if (Test-Path -LiteralPath $p -PathType Leaf) { Remove-Item -LiteralPath $p -Force; $removed++ }
    }
    return $removed
}

function New-RehearsalClients {
    # Real clients: the Azure CLI (the operator's own sign-in) and the Terraform CLI, plus the wall clock.
    # The offline harness replaces this function (tests/pester/fakes/RehearsalClients.ps1).
    param([Parameter(Mandatory)][string] $WorkingDirectory)
    $az = [pscustomobject]@{}
    $az | Add-Member -MemberType ScriptMethod -Name AccountShow -Value { return (& az account show --output json 2>$null | ConvertFrom-Json -AsHashtable) }
    $az | Add-Member -MemberType ScriptMethod -Name ProviderShow -Value { param($Namespace) return (& az provider show --namespace $Namespace --output json 2>$null | ConvertFrom-Json -AsHashtable) }
    $az | Add-Member -MemberType ScriptMethod -Name GroupExists -Value { param($Name) return ([string] (& az group exists --name $Name --output tsv)).Trim() -eq 'true' }
    $az | Add-Member -MemberType ScriptMethod -Name RestGet -Value { param($Url) return (& az rest --method get --url $Url --output json | ConvertFrom-Json -AsHashtable) }
    $az | Add-Member -MemberType ScriptMethod -Name ResourceListByTag -Value { param($Key, $Value) return @(& az resource list --tag "$Key=$Value" --output json | ConvertFrom-Json -AsHashtable) }
    $az | Add-Member -MemberType ScriptMethod -Name NetworkWatcherList -Value { return @(& az network watcher list --output json | ConvertFrom-Json -AsHashtable) }
    $tf = [pscustomobject]@{ WorkingDirectory = $WorkingDirectory }
    $tf | Add-Member -MemberType ScriptMethod -Name Run -Value {
        param([string[]] $Arguments)
        $env:CHECKPOINT_DISABLE = '1'
        Push-Location $this.WorkingDirectory
        try {
            $lines = @(& terraform @Arguments 2>&1 | ForEach-Object { "$_" })
            $code = $LASTEXITCODE
        } finally { Pop-Location }
        return [ordered]@{ exit = $code; lines = $lines }
    }
    $clock = [pscustomobject]@{}
    $clock | Add-Member -MemberType ScriptMethod -Name Now -Value { return (Get-Date).ToUniversalTime() }
    $clock | Add-Member -MemberType ScriptMethod -Name Sleep -Value { param([int] $Seconds) Start-Sleep -Seconds $Seconds }
    return [ordered]@{ az = $az; terraform = $tf; clock = $clock; kind = 'real' }
}

function Initialize-RehearsalRun {
    # Shared by both scripts: values, rules, the state directory and its paths, the clients. Refuses before any call.
    param([Parameter(Mandatory)][string] $ValuesPath)
    $rules = Get-RehearsalRules
    $values = Read-RehearsalValues -Path $ValuesPath -Rules $rules
    $stateDir = Resolve-RehearsalStateDir -Path ([string] $values.state_dir)
    $paths = Get-RehearsalStatePaths -StateDir $stateDir -Rules $rules
    $clients = New-RehearsalClients -WorkingDirectory $script:RehearsalRoot
    Write-StampLog "clients = $($clients.kind); state = $($paths.state)"
    return [ordered]@{ rules = $rules; values = $values; stateDir = $stateDir; paths = $paths; clients = $clients; backendArgs = @("-backend-config=path=$($paths.state)") }
}
