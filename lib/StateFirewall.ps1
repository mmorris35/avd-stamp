# Per-run state-account network rule (design v1k section 3.4, W2 and [K]).
# Azure storage IP rules are {value, action} with no name, so the stamp owns a rule only through a write-once
# run record in <state_dir>/firewall/<run_id>.json, written BEFORE the rule is added. Cleanup removes exactly the
# addresses named in leftover records, and never an address the account already had before the run.
Set-StrictMode -Version Latest

function Get-FirewallRecordDir {
    param([Parameter(Mandatory)][string] $StateDir)
    return Join-Path $StateDir 'firewall'
}

function Get-RuleAddresses {
    param([Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account)
    return @(@($Storage.ListIpRules($Account)) | ForEach-Object { [string] $_.value })
}

function Remove-LeftoverStampRules {
    # For each leftover run record of this account: remove its address (unless it was preexisting), then the record.
    # An address named in no record is never touched [J2-1, B2].
    param([Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir)
    $dir = Get-FirewallRecordDir -StateDir $StateDir
    $removed = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File)) {
        $rec = $null
        try { $rec = Read-JsonFile $file.FullName } catch { Write-StampLog ([string] (Get-StampData 'files').record.lines.address_unread).Replace('{path}', $file.FullName); continue }   # undo has to go on
        if ([string] $rec.account -ne $Account) { continue }
        $ip = [string] $rec.ip
        if (-not $rec.preexisting -and ((Get-RuleAddresses -Storage $Storage -Account $Account) -ccontains $ip)) {
            $Storage.RemoveIpRule($Account, $ip)
            $removed.Add($ip)
            Write-StampLog "removed leftover rule for $ip (run $($rec.run_id) did not finish cleanly)"
        }
        Remove-Item -LiteralPath $file.FullName -Force
    }
    return @($removed)   # callers wrap in @(): a one-item array unrolls through the pipeline
}

function Invoke-WithStateFirewall {
    # R1: one run per state account at a time. A per-account lock file in <state_dir>/firewall/, opened exclusive
    # (FileShare.None), is taken BEFORE the leftover cleanup and held to the end, so a second run refuses by name
    # instead of treating the first run's live record as a leftover. A record counts as leftover only under the lock.
    param(
        [Parameter(Mandatory)] $Storage,
        [Parameter(Mandatory)] $Network,
        [Parameter(Mandatory)][string] $Account,
        [Parameter(Mandatory)][string] $RunId,
        [Parameter(Mandatory)][string] $StateDir,
        [Parameter(Mandatory)][scriptblock] $Body,
        [Parameter(Mandatory)] $Readback,
        [Parameter(Mandatory)] $Clock
    )
    $lock = Lock-StateAccount -Account $Account -StateDir $StateDir
    try {
        return Invoke-StateFirewallLocked -Storage $Storage -Network $Network -Account $Account -RunId $RunId -StateDir $StateDir -Body $Body -Readback $Readback -Clock $Clock
    } finally { $lock.Dispose() }
}

function Invoke-WithRunLock {
    # The same lock for a step that needs no state account: stop, start and the workstation step never overlap a plan, an apply
    # or an undo, whether each was started in a terminal or by the page.
    param([Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir, [Parameter(Mandatory)][scriptblock] $Body)
    $lock = Lock-StateAccount -Account $Account -StateDir $StateDir
    try { return & $Body } finally { $lock.Dispose() }
}

function Lock-StateAccount {
    param([Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir)
    $dir = Get-FirewallRecordDir -StateDir $StateDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $path = Join-Path $dir "$Account.lock"
    $lock = $null
    try {
        $lock = [System.IO.File]::Open($path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    } catch [System.IO.IOException] {
        throw (New-Refusal 'state-run-in-progress' "refused: another stamp run holds the lock for state account $Account ($path); wait for it to finish")
    }
    try { Assert-RecordAsRead -StateDir $StateDir } catch { $lock.Dispose(); throw }   # from here on nobody else writes the record
    return $lock
}

function Invoke-StateFirewallLocked {
    # Opens the state account to the operator's current egress address for the duration of $Body, then closes it again.
    # Called only by Invoke-WithStateFirewall, under the account lock.
    param(
        [Parameter(Mandatory)] $Storage,
        [Parameter(Mandatory)] $Network,
        [Parameter(Mandatory)][string] $Account,
        [Parameter(Mandatory)][string] $RunId,
        [Parameter(Mandatory)][string] $StateDir,
        [Parameter(Mandatory)][scriptblock] $Body,
        [Parameter(Mandatory)] $Readback,
        [Parameter(Mandatory)] $Clock
    )
    $cfg = Get-StampData 'state-firewall'
    $leftovers = @(Remove-LeftoverStampRules -Storage $Storage -Account $Account -StateDir $StateDir)
    $Readback.state_network.leftover_rules_removed = $leftovers.Count

    $egress = [string] $Network.GetEgressAddress()
    if (-not ($egress -as [ipaddress])) { throw (New-Refusal 'egress-unreadable' "refused: could not read the operator's egress address ('$egress')") }
    $preexisting = (Get-RuleAddresses -Storage $Storage -Account $Account) -ccontains $egress
    $recordDir = Get-FirewallRecordDir -StateDir $StateDir
    $recordPath = Join-Path $recordDir "$RunId.json"
    $recorded = $false
    $added = $false
    try {
        # The record comes first: a process killed after the add still leaves the next run a record to clean up.
        if (-not (Test-Path -LiteralPath $recordDir)) { New-Item -ItemType Directory -Path $recordDir -Force | Out-Null }
        $stream = [System.IO.File]::Open($recordPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)
        try {
            $rec = [ordered]@{ run_id = $RunId; account = $Account; ip = $egress; preexisting = $preexisting; added_at = (Get-Date).ToUniversalTime().ToString('o') }
            $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes(($rec | ConvertTo-Json) + "`n")
            $stream.Write($bytes, 0, $bytes.Length)
        } finally { $stream.Dispose() }
        $recorded = $true

        # Inside the try [B3]: if either call throws, the finally still restores the between-runs setting.
        $Storage.SetPublicNetworkAccess($Account, [string] $cfg.public_network_access_during_run)
        if ($preexisting) {
            Write-StampLog "the account already allows $egress; the stamp adds nothing and will not remove it"
        } else {
            $Storage.AddIpRule($Account, $egress)
            $added = $true
        }
        Write-StampLog "state account $Account open to the operator's egress address for run $RunId"
        Wait-StateAccountOpen -Storage $Storage -Account $Account -Egress $egress -Clock $Clock -Rules $cfg.probe
        $result = & $Body
        # Re-check the egress address: a mid-run change (mobile, CGNAT) is the 403 cause named in v1k section 3.4 [K].
        $again = [string] $Network.GetEgressAddress()
        if ($again -ne $egress) {
            throw (New-Refusal 'egress-changed' "the operator's egress address changed mid-run (rule holds the first address): the state account answers 403 to blob requests from the new address; re-run from a stable network")
        }
        return $result
    } finally {
        $removedOk = $true
        if ($recorded -and -not $preexisting) {
            try {
                if ((Get-RuleAddresses -Storage $Storage -Account $Account) -ccontains $egress) { $Storage.RemoveIpRule($Account, $egress) }
            } catch {
                $removedOk = $false
                Write-StampLog "WARNING: could not remove the rule for $egress (the run record stays, so the next run removes it): $($_.Exception.Message)"
            }
        }
        try { $Storage.SetPublicNetworkAccess($Account, [string] $cfg.public_network_access_between_runs) } catch { Write-StampLog "WARNING: could not restore public network access: $($_.Exception.Message)" }
        if ($recorded -and $removedOk) { Remove-Item -LiteralPath $recordPath -Force -ErrorAction SilentlyContinue }
        $ours = if ($preexisting) { 0 } else { @((Get-RuleAddresses -Storage $Storage -Account $Account) | Where-Object { $_ -ceq $egress }).Count }
        $Readback.state_network.public_network_access = [string] $Storage.GetPublicNetworkAccess($Account)
        $Readback.state_network.stamp_rules_remaining = $ours
        Write-StampLog "state account $Account closed (run $RunId, added: $added, $($Readback.state_network.public_network_access))"
    }
}

function Wait-StateAccountOpen {
    # Asks the blob endpoint until it answers 200 (data/state-firewall.json probe): a new rule, and a data role bootstrap has
    # just assigned, take time to reach the data plane. Only a 403 is waited on.
    param([Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $Egress, [Parameter(Mandatory)] $Clock, [Parameter(Mandatory)] $Rules)
    $attempts = [int] $Rules.attempts
    for ($i = 1; ; $i++) {
        $probe = $Storage.ProbeBlob($Account, $Egress)
        $status = [int] $probe.status
        if ($status -eq 200) { return }
        $code = if ($probe.Contains('code')) { " ($($probe.code))" } else { '' }
        if ($status -ne 403 -or $i -ge $attempts) {
            throw (New-Refusal 'state-probe-failed' "refused: the state account answered $status$code to blob requests after $i attempt(s) with the rule in place")
        }
        Write-StampLog "state account $Account answers 403$code; the rule or the data role has not reached it yet, asking again in $($Rules.wait_seconds) s ($i of $attempts)"
        $Clock.Sleep([int] $Rules.wait_seconds)
    }
}

function ConvertTo-NamedStorageError {
    # Turns a 403 from the blob endpoint into the named cause (v1k section 3.4 [K]).
    param([Parameter(Mandatory)][int] $Status, [Parameter(Mandatory)][string] $ExpectedEgress, [Parameter(Mandatory)][string] $CurrentEgress)
    if ($Status -eq 403 -and $ExpectedEgress -ne $CurrentEgress) {
        return New-Refusal 'egress-changed' "state account returned 403: the operator's egress address changed from $ExpectedEgress to $CurrentEgress during the run (the per-run rule holds the first one)"
    }
    if ($Status -eq 403) {
        return New-Refusal 'state-forbidden' 'state account returned 403 with the egress address unchanged: check the account RBAC and that the per-run rule exists'
    }
    return New-Refusal 'state-error' "state account returned $Status"
}
