# The workload-identity location fence (J11 check 3; design v1m 11 V2, 14 "Workload-identity CA" and B3(c), 18.1). One named
# location from the values file's allowed_ip_ranges and ONE Conditional Access policy that targets exactly the stamp's service
# principal, every location except the named one, grant block, created report-only. Bootstrap (lib/identity/Bootstrap.ps1) is
# the one owner: it reads the licence first (B1), creates only what is missing when licensed, refuses drift by name (N1) and
# never corrects it. stamp plan (lib/gates/Gates.ps1) reads the same objects live and judges them with the same function
# (Get-FenceState), so the gate and the bootstrap can never disagree about what "ON" means. Every name, state and shape is
# data/identity-fence.json; the licence SKU list is data/fleet-identity.json workload_identity_licence (one owner).
#
# What this file reads, and who can edit it (rule 7):
#   data/identity-fence.json, data/fleet-identity.json, data/confirmations.json   reviewed pull request only
#   the operator's values file (allowed_ip_ranges)                               the operator
#   Graph /subscribedSkus, /identity/conditionalAccess/namedLocations, /identity/conditionalAccess/policies
#       bootstrap: the operator's delegated token; plan: the stamp identity (Policy.Read.All)
Set-StrictMode -Version Latest

function Get-FenceRules { return (Get-StampData 'identity-fence') }

function Get-FenceLicenceRules { return (Get-StampData 'fleet-identity').workload_identity_licence }

function Test-WorkloadIdentityLicence {
    # True when an enabled SKU with units carries one of the data skuPartNumbers (Learn: Workload Identities Premium is
    # required to create or modify Conditional Access policies scoped to service principals).
    param([AllowNull()] $Skus)
    $lic = Get-FenceLicenceRules
    foreach ($sku in @($Skus | Where-Object { $null -ne $_ })) {
        if (@($lic.sku_part_numbers) -cnotcontains [string] (Get-ReadbackField -Object $sku -Name 'skuPartNumber')) { continue }
        if ([string] (Get-ReadbackField -Object $sku -Name 'capabilityStatus') -cne [string] $lic.capability_status) { continue }
        $prepaid = Get-ReadbackField -Object $sku -Name 'prepaidUnits'
        if ($null -eq $prepaid -or [int] (Get-ReadbackField -Object $prepaid -Name 'enabled') -le 0) { continue }
        return $true
    }
    return $false
}

function Get-FenceAllowedRanges {
    # The values file's allowed_ip_ranges as a sorted, unique list of IPv4 CIDRs. Empty or malformed refuses by name.
    param([Parameter(Mandatory)][hashtable] $V)
    $rules = Get-FenceRules
    $key = [string] $rules.values_key
    $raw = @()
    if ($V.ContainsKey($key) -and $null -ne $V[$key]) { $raw = @($V[$key] | Where-Object { -not [string]::IsNullOrWhiteSpace([string] $_) } | ForEach-Object { ([string] $_).Trim() }) }
    if ($raw.Count -eq 0) { throw (New-Refusal 'fence-ranges-empty' "refused: the values file's '$key' is empty or missing; the identity location fence needs at least one public IPv4 range in CIDR form (design 14: the install site's public IP or named location)") }
    foreach ($cidr in $raw) {
        $m = [regex]::Match($cidr, [string] $rules.cidr_pattern)
        $octetsOk = $m.Success -and (@(1..4 | Where-Object { [int] $m.Groups[$_].Value -le 255 }).Count -eq 4)
        if (-not $octetsOk -or [int] $m.Groups[5].Value -gt [int] $rules.cidr_max_prefix) { throw (New-Refusal 'fence-range-shape' "refused: '$key' entry '$cidr' is not an IPv4 CIDR (a.b.c.d/n, n 0-$($rules.cidr_max_prefix))") }
    }
    return @($raw | Sort-Object -Unique)
}

function Get-FenceRangeSet {
    # The cidrAddress values of a named location, sorted and unique, for comparison with the values file.
    param([AllowNull()] $Location)
    $out = @()
    foreach ($r in @(Get-ReadbackField -Object $Location -Name 'ipRanges' | Where-Object { $null -ne $_ })) {
        $c = [string] (Get-ReadbackField -Object $r -Name 'cidrAddress')
        if ($c) { $out += $c.Trim() }
    }
    return @($out | Sort-Object -Unique)
}

function Test-StringSetsEqual {
    param([AllowNull()] $A, [AllowNull()] $B)
    $x = @($A | Where-Object { $null -ne $_ } | ForEach-Object { [string] $_ } | Sort-Object -Unique)
    $y = @($B | Where-Object { $null -ne $_ } | ForEach-Object { [string] $_ } | Sort-Object -Unique)
    return (($x -join "`n") -ceq ($y -join "`n"))
}

function Get-FenceState {
    <#
      .SYNOPSIS
      Judges the fence from the objects read (the Conditional Access policies and the named locations of the tenant), the
      stamp's service principal id and the values file's ranges. Returns @{ status; gaps; drift; policy; location; state }.
      status: on | report-only | disabled | missing | drift | ambiguous. gaps: the fail-closed gap codes (data/gates.json
      fail_closed) when the fence is not ON. drift: the N1 refusal codes (a fence that exists but differs from data), which
      refuse for every profile. Nothing here calls anything.
    #>
    param([AllowNull()] $Policies, [AllowNull()] $Locations, [Parameter(Mandatory)][string] $ServicePrincipalId, [AllowNull()][string[]] $AllowedRanges)
    $rules = Get-FenceRules
    $states = $rules.states
    $policies = @($Policies | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'displayName') -ceq [string] $rules.policy_display_name })
    $locations = @($Locations | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'displayName') -ceq [string] $rules.named_location_display_name })
    $r = [ordered]@{ status = 'missing'; gaps = @(); drift = @(); policy = $null; location = $null; state = $null }
    if ($policies.Count -gt 1) { $r.status = 'ambiguous'; $r.drift += "fence-ambiguous: $($policies.Count) Conditional Access policies carry the fence's display name"; return $r }
    if ($locations.Count -gt 1) { $r.status = 'ambiguous'; $r.drift += "fence-ambiguous: $($locations.Count) named locations carry the fence location's display name"; return $r }
    if ($locations.Count -eq 1) {
        $r.location = $locations[0]
        if ($null -ne $AllowedRanges -and -not (Test-StringSetsEqual -A (Get-FenceRangeSet -Location $locations[0]) -B $AllowedRanges)) {
            $r.drift += "fence-ranges-differ: the named location holds $(@(Get-FenceRangeSet -Location $locations[0]).Count) range(s) and the values file's $($rules.values_key) holds $(@($AllowedRanges).Count); the sets differ"
        }
    }
    if ($policies.Count -eq 0) { $r.gaps += 'fence-missing'; if ($r.drift.Count -gt 0) { $r.status = 'drift' }; return $r }
    $p = $policies[0]
    $r.policy = $p
    $conditions = Get-ReadbackField -Object $p -Name 'conditions'
    $targets = @(Get-ReadbackField -Object (Get-ReadbackField -Object $conditions -Name 'clientApplications') -Name 'includeServicePrincipals' | Where-Object { $null -ne $_ } | ForEach-Object { [string] $_ })
    if ($targets.Count -ne 1 -or $targets[0] -cne $ServicePrincipalId) { $r.drift += "fence-target-differs: the policy targets $($targets.Count) service principal(s), not exactly the stamp's" }
    $loc = Get-ReadbackField -Object $conditions -Name 'locations'
    $include = @(Get-ReadbackField -Object $loc -Name 'includeLocations' | Where-Object { $null -ne $_ } | ForEach-Object { [string] $_ })
    $exclude = @(Get-ReadbackField -Object $loc -Name 'excludeLocations' | Where-Object { $null -ne $_ } | ForEach-Object { [string] $_ })
    $locationId = if ($null -ne $r.location) { [string] (Get-ReadbackField -Object $r.location -Name 'id') } else { '' }
    if (-not (Test-StringSetsEqual -A $include -B @($rules.include_locations)) -or $exclude.Count -ne 1 -or -not $locationId -or $exclude[0] -cne $locationId) {
        $r.drift += "fence-location-differs: the policy includes $($include.Count) location(s) and excludes $($exclude.Count), not every location except the data named location$(if (-not $locationId) { ' (which does not exist)' })"
    }
    $grant = Get-ReadbackField -Object (Get-ReadbackField -Object $p -Name 'grantControls') -Name 'builtInControls'
    if (-not (Test-StringSetsEqual -A @($grant) -B @($rules.grant_controls))) { $r.drift += "fence-grant-differs: the policy grants [$(@($grant) -join ', ')], not [$(@($rules.grant_controls) -join ', ')]" }
    $state = [string] (Get-ReadbackField -Object $p -Name 'state')
    $r.state = $state
    if ($r.drift.Count -gt 0) { $r.status = 'drift'; return $r }
    if ($state -ceq [string] $states.enabled) { $r.status = 'on'; return $r }
    if ($state -ceq [string] $states.report_only) { $r.status = 'report-only'; $r.gaps += 'fence-report-only'; return $r }
    if ($state -ceq [string] $states.disabled) { $r.status = 'disabled'; $r.gaps += 'fence-disabled'; return $r }
    $r.status = 'drift'; $r.drift += "fence-state-unknown: the policy state reads '$state'"
    return $r
}

function Assert-FenceNoDrift {
    # N1: a fence that exists but differs from data refuses by name, for every profile and every verb. Never corrected.
    param([Parameter(Mandatory)] $State)
    if (@($State.drift).Count -eq 0) { return }
    $first = ([string] $State.drift[0] -split ':')[0]
    throw (New-Refusal $first "refused: the identity location fence exists but differs from data/identity-fence.json and is never corrected silently (design 14, N1): $(@($State.drift) -join '; '). Fix or remove it by hand, then run again")
}

function New-FenceLocationBody {
    param([Parameter(Mandatory)][string[]] $Ranges)
    $rules = Get-FenceRules
    return [ordered]@{
        '@odata.type' = [string] $rules.named_location_odata_type
        displayName   = [string] $rules.named_location_display_name
        isTrusted     = [bool] $rules.is_trusted
        ipRanges      = @(foreach ($c in $Ranges) { [ordered]@{ '@odata.type' = [string] $rules.ip_range_odata_type; cidrAddress = $c } })
    }
}

function New-FencePolicyBody {
    # Learn conditional-access/workload-identity: all resources, the one service principal, every location except the named
    # one, block; report-only. The same shape as ops/fleet-identity (New-FleetPolicyBody), proven live 2026-12-21.
    param([Parameter(Mandatory)][string] $ServicePrincipalId, [Parameter(Mandatory)][string] $NamedLocationId)
    $rules = Get-FenceRules
    return [ordered]@{
        displayName   = [string] $rules.policy_display_name
        state         = [string] $rules.states.report_only
        conditions    = [ordered]@{
            applications       = [ordered]@{ includeApplications = @($rules.include_applications) }
            clientApplications = [ordered]@{ includeServicePrincipals = @($ServicePrincipalId) }
            locations          = [ordered]@{ includeLocations = @($rules.include_locations); excludeLocations = @($NamedLocationId) }
        }
        grantControls = [ordered]@{ operator = [string] $rules.grant_operator; builtInControls = @($rules.grant_controls) }
    }
}

function Read-IdentityFence {
    <#
      .SYNOPSIS
      Bootstrap, the READ half, before any write: the licence (subscribedSkus, B1), the named locations and the Conditional
      Access policies under the operator's delegated token; drift refuses here with nothing written. Returns the snapshot
      Complete-IdentityFence completes: @{ licensed; ranges; state }.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][string] $ServicePrincipalId)
    $rules = Get-FenceRules
    $ranges = @(Get-FenceAllowedRanges -V $V)
    $skus = @($Client.List("$script:BootstrapGraph/subscribedSkus") | Where-Object { $null -ne $_ })
    $licensed = Test-WorkloadIdentityLicence -Skus $skus
    $locations = @($Client.List("$script:BootstrapGraph$($rules.graph.named_locations.path)") | Where-Object { $null -ne $_ })
    $policies = @($Client.List("$script:BootstrapGraph$($rules.graph.policies.path)") | Where-Object { $null -ne $_ })
    $state = Get-FenceState -Policies $policies -Locations $locations -ServicePrincipalId $ServicePrincipalId -AllowedRanges $ranges
    Assert-FenceNoDrift -State $state
    Write-StampLog "fence: workload-identity CA licence $(if ($licensed) { 'present' } else { 'ABSENT' }) ($($skus.Count) SKU(s) read; data/fleet-identity.json workload_identity_licence); fence reads '$($state.status)'; $(@($ranges).Count) allowed range(s) in the values file"
    return [ordered]@{ licensed = $licensed; ranges = $ranges; state = $state; skus = $skus.Count }
}

function Complete-IdentityFence {
    <#
      .SYNOPSIS
      Bootstrap, the WRITE half: with the licence, creates the named location and the report-only policy that are missing
      and reads both back; without it creates NOTHING and records the licence exception (B1). An existing policy's state is
      never changed here (the switch-on is -EnableFence). Returns @{ writes; status; exceptions }.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Snapshot, [Parameter(Mandatory)][string] $ServicePrincipalId, [Parameter(Mandatory)] $Readback)
    $rules = Get-FenceRules
    $writes = 0
    $exceptions = @()
    $state = $Snapshot.state
    if (-not $Snapshot.licensed) {
        if ($state.status -eq 'missing') {
            $exceptions += [string] $rules.licence.exception
            Write-StampLog "fence: workload-identity CA: NOT AVAILABLE (licence); nothing created for the fence (Learn: Workload Identities Premium is required to create or modify Conditional Access policies scoped to service principals). EXCEPTION $($rules.licence.exception)"
        }
        else { Write-StampLog "fence: workload-identity CA licence ABSENT but a fence exists ('$($state.status)'); left as it is (existing policies continue to function; nothing is modified)" }
    }
    else {
        $location = $state.location
        if ($null -eq $location) {
            $location = $Client.Invoke('POST', "$script:BootstrapGraph$($rules.graph.named_locations.path)", ((New-FenceLocationBody -Ranges @($Snapshot.ranges)) | ConvertTo-Json -Depth 6 -Compress))
            $writes++
            Write-StampLog "fence: named location created ($(@($Snapshot.ranges).Count) range(s))"
        }
        $locationId = [string] (Get-ReadbackField -Object $location -Name 'id')
        if (-not $locationId) { throw (New-Refusal 'fence-location-shape' 'refused: the named location has no id') }
        if ($null -eq $state.policy) {
            $null = $Client.Invoke('POST', "$script:BootstrapGraph$($rules.graph.policies.path)", ((New-FencePolicyBody -ServicePrincipalId $ServicePrincipalId -NamedLocationId $locationId) | ConvertTo-Json -Depth 8 -Compress))
            $writes++
            Write-StampLog "fence: Conditional Access policy created $($rules.states.report_only), targeting exactly the stamp service principal, every location except the named one, grant block"
        }
        # Read back and judge again with the same function.
        $locations = @($Client.List("$script:BootstrapGraph$($rules.graph.named_locations.path)") | Where-Object { $null -ne $_ })
        $policies = @($Client.List("$script:BootstrapGraph$($rules.graph.policies.path)") | Where-Object { $null -ne $_ })
        $state = Get-FenceState -Policies $policies -Locations $locations -ServicePrincipalId $ServicePrincipalId -AllowedRanges @($Snapshot.ranges)
        Assert-FenceNoDrift -State $state
        if ($state.status -notin @('on', 'report-only')) { throw (New-Refusal 'fence-readback' "refused: the fence read back '$($state.status)' after bootstrap") }
        $Readback.objects = @($Readback.objects) + @(
            [ordered]@{ id = $locationId; type = 'identity-fence-location'; state = 'OK' },
            [ordered]@{ id = [string] (Get-ReadbackField -Object $state.policy -Name 'id'); type = 'identity-fence-policy'; state = $(if ($state.status -eq 'on') { 'enabled' } else { 'report-only' }) }
        )
        foreach ($g in @($state.gaps)) { $exceptions += [string] $g }
        Write-StampLog "fence: read-back: policy $($state.status) (switch-on is a separate typed step: stamp bootstrap -EnableFence, after a sign-in from inside the range is proven); $writes write(s)"
    }
    $Readback.counts.fence_writes_sent = $writes
    return [ordered]@{ writes = $writes; status = $state.status; exceptions = @($exceptions) }
}

function Enable-IdentityFence {
    <#
      .SYNOPSIS
      stamp bootstrap -EnableFence (design 14; data/identity-fence.json enable): after the account guard and the typed tenant
      pair, the typed phrase; refuses unless exactly one fence policy exists, it is report-only, it targets exactly the stamp's
      service principal and the named location's ranges equal the values file; then PATCH state to enabled and read it back.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][string] $ServicePrincipalId, [Parameter(Mandatory)] $Readback, [scriptblock] $Reader)
    $rules = Get-FenceRules
    $snap = Read-IdentityFence -Client $Client -V $V -ServicePrincipalId $ServicePrincipalId
    $state = $snap.state
    if ($state.status -eq 'missing') { throw (New-Refusal 'fence-missing' 'refused: no identity location fence exists to switch on; run stamp bootstrap first (with the Workload ID Premium licence present)') }
    if ($state.status -eq 'on') { Write-StampLog 'fence: already enabled; no change'; $Readback.counts.fence_writes_sent = 0; return [ordered]@{ writes = 0; status = 'on' } }
    if ($state.status -ne 'report-only') { throw (New-Refusal "fence-$($state.status)" "refused: the fence policy reads '$($state.state)', not report-only; -EnableFence switches report-only to enabled only") }
    if (-not $snap.licensed) { throw (New-Refusal 'fence-not-available-licence' 'refused: Workload Identities Premium is required to modify a Conditional Access policy scoped to a service principal (Learn); the fence stays report-only') }
    Confirm-TypedPhrase -Name ([string] $rules.enable.phrase_name) -Reader $Reader | Out-Null
    $id = [string] (Get-ReadbackField -Object $state.policy -Name 'id')
    $null = $Client.Invoke('PATCH', "$script:BootstrapGraph$($rules.graph.policies.path)/$id", ([ordered]@{ state = [string] $rules.states.enabled } | ConvertTo-Json -Compress))
    $after = $Client.Invoke('GET', "$script:BootstrapGraph$($rules.graph.policies.path)/$id", $null)
    $got = [string] (Get-ReadbackField -Object $after -Name 'state')
    if ($got -cne [string] $rules.states.enabled) { throw (New-Refusal 'fence-not-enabled' "refused: the fence policy reads back '$got' after the switch") }
    $Readback.counts.fence_writes_sent = 1
    $Readback.objects = @($Readback.objects) + @([ordered]@{ id = $id; type = 'identity-fence-policy'; state = 'enabled' })
    Write-StampLog "fence: Conditional Access policy switched on and read back '$got'; the stamp identity now signs in from the allowed ranges only"
    return [ordered]@{ writes = 1; status = 'on' }
}
