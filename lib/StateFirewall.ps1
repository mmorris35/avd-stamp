# Per-run state-account network rule (design v1k section 3.4, W2 and [K]).
Set-StrictMode -Version Latest

function Get-StampRuleName {
    param([Parameter(Mandatory)][string] $RunId)
    $cfg = Get-StampData 'state-firewall'
    return "$($cfg.rule_name_prefix)$RunId"
}

function Remove-LeftoverStampRules {
    # Removes only rules carrying the stamp's prefix (data). Anything else on the account is left alone [J2-1].
    param([Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account)
    $cfg = Get-StampData 'state-firewall'
    $prefix = [string] $cfg.rule_name_prefix
    $removed = [System.Collections.Generic.List[string]]::new()
    foreach ($rule in @($Storage.ListIpRules($Account))) {
        if (([string] $rule.name).StartsWith($prefix, [System.StringComparison]::Ordinal)) {
            $Storage.RemoveIpRule($Account, $rule.name)
            $removed.Add([string] $rule.name)
            Write-StampLog "removed leftover rule $($rule.name) (an earlier run did not finish cleanly)"
        }
    }
    return @($removed)   # callers wrap in @(): a one-item array unrolls through the pipeline
}

function Invoke-WithStateFirewall {
    # Opens the state account to the operator's current egress address for the duration of $Body, then closes it again.
    param(
        [Parameter(Mandatory)] $Storage,
        [Parameter(Mandatory)] $Network,
        [Parameter(Mandatory)][string] $Account,
        [Parameter(Mandatory)][string] $RunId,
        [Parameter(Mandatory)][scriptblock] $Body,
        [Parameter(Mandatory)] $Readback
    )
    $cfg = Get-StampData 'state-firewall'
    $ruleName = Get-StampRuleName -RunId $RunId
    $leftovers = @(Remove-LeftoverStampRules -Storage $Storage -Account $Account)
    $Readback.state_network.leftover_rules_removed = $leftovers.Count

    $egress = [string] $Network.GetEgressAddress()
    if (-not ($egress -as [ipaddress])) { throw (New-Refusal 'egress-unreadable' "refused: could not read the operator's egress address ('$egress')") }
    $Storage.SetPublicNetworkAccess($Account, [string] $cfg.public_network_access_during_run)
    $Storage.AddIpRule($Account, $ruleName, $egress)
    Write-StampLog "state account $Account open to the operator's egress address for run $RunId"
    try {
        $probe = $Storage.ProbeBlob($Account, $egress)
        if ([int] $probe.status -ne 200) {
            throw (New-Refusal 'state-probe-failed' "refused: the state account answered $($probe.status) right after the rule was added")
        }
        $result = & $Body
        # Re-check the egress address: a mid-run change (mobile, CGNAT) is the 403 cause named in v1k section 3.4 [K].
        $again = [string] $Network.GetEgressAddress()
        if ($again -ne $egress) {
            throw (New-Refusal 'egress-changed' "the operator's egress address changed mid-run (rule holds the first address): the state account answers 403 to blob requests from the new address; re-run from a stable network")
        }
        return $result
    } finally {
        try { $Storage.RemoveIpRule($Account, $ruleName) } catch { Write-StampLog "WARNING: could not remove rule $ruleName`: $($_.Exception.Message)" }
        try { $Storage.SetPublicNetworkAccess($Account, [string] $cfg.public_network_access_between_runs) } catch { Write-StampLog "WARNING: could not restore public network access: $($_.Exception.Message)" }
        $remaining = @($Storage.ListIpRules($Account) | Where-Object { ([string] $_.name).StartsWith([string] $cfg.rule_name_prefix) })
        $Readback.state_network.public_network_access = [string] $Storage.GetPublicNetworkAccess($Account)
        $Readback.state_network.stamp_rules_remaining = $remaining.Count
        Write-StampLog "state account $Account closed (rule $ruleName removed, $($Readback.state_network.public_network_access))"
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
