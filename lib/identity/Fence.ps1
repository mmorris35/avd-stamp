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
        if (-not $octetsOk -or [int] $m.Groups[5].Value -gt [int] $rules.cidr_max_prefix) { throw (New-Refusal 'fence-range-shape' "refused: '$key' entry '$cidr' is not an IPv4 CIDR (a.b.c.d/n, n $($rules.cidr_min_prefix)-$($rules.cidr_max_prefix))") }
        if ([int] $m.Groups[5].Value -lt [int] $rules.cidr_min_prefix) { throw (New-Refusal 'fence-range-too-wide' "refused: '$key' entry '$cidr' is wider than /$($rules.cidr_min_prefix); a named location takes only longer prefixes (Learn: concept-assignment-network), and a range that wide fences nothing") }
    }
    return @($raw | Sort-Object -Unique)
}

function Test-RelaxedProfile { param([Parameter(Mandatory)][hashtable] $V) return ([string] $V['profile'] -ceq [string] (Get-StampData 'gates').fail_closed.relaxed_profile) }

function Get-FenceBootstrapRanges {
    # Bootstrap's read of the ranges, before any write. Missing ranges refuse, except for the relaxed profile, which goes on
    # without a fence and with the exception recorded, as stamp plan does for it. Malformed ranges always refuse. Callers wrap in @().
    param([Parameter(Mandatory)][hashtable] $V)
    try { return @(Get-FenceAllowedRanges -V $V) }
    catch [StampRefusal] { if ($_.Exception.Reason -ne 'fence-ranges-empty' -or -not (Test-RelaxedProfile -V $V)) { throw }; return @() }
}

function Test-AddressInRanges {
    # Whether an IPv4 address is inside any of the CIDR ranges.
    param([Parameter(Mandatory)][string] $Address, [Parameter(Mandatory)][string[]] $Ranges)
    $number = { param([string] $Ip) $b = ([ipaddress] $Ip).GetAddressBytes(); [Array]::Reverse($b); [BitConverter]::ToUInt32($b, 0) }
    $ip = & $number $Address
    foreach ($r in $Ranges) {
        $net, $bits = $r -split '/'
        $size = [uint64] [math]::Pow(2, 32 - [int] $bits)
        if ([math]::Floor($ip / $size) -eq [math]::Floor((& $number $net) / $size)) { return $true }
    }
    return $false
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

function Get-FlatConditions {
    # A conditions object as {dotted path -> sorted values}. Null, empty strings, empty arrays, empty objects and @odata
    # annotations carry no condition and are dropped, so what is left is what the policy really says.
    param([AllowNull()] $Object, [string] $Path = '', [hashtable] $Into = @{})
    if ($null -eq $Object -or ($Object -is [string] -and $Object -eq '')) { return $Into }
    if ($Object -is [string] -or $Object -is [ValueType]) { $Into[$Path] = @($Into[$Path] | Where-Object { $null -ne $_ }) + @([string] $Object); return $Into }
    if ($Object -is [System.Collections.IDictionary] -or $Object -is [pscustomobject]) {
        $names = if ($Object -is [System.Collections.IDictionary]) { @($Object.Keys) } else { @($Object.PSObject.Properties | ForEach-Object { $_.Name }) }   # an empty object has no .Name to enumerate under strict mode (pwsh 7.5)
        foreach ($n in $names) { if (-not ([string] $n).Contains('@')) { $null = Get-FlatConditions -Object $Object.$n -Path $(if ($Path) { "$Path.$n" } else { [string] $n }) -Into $Into } }
        return $Into
    }
    foreach ($item in $Object) { $null = Get-FlatConditions -Object $item -Path $Path -Into $Into }
    return $Into
}

function Get-FenceConditionDiffs {
    # B1: the paths where a policy's conditions are not EXACTLY the ones bootstrap writes (New-FencePolicyBody). A condition
    # this code has never heard of is a difference too, so one Graph adds later refuses instead of passing. Graph's documented
    # defaults (data/identity-fence.json condition_defaults) are not differences. Callers wrap in @().
    param([AllowNull()] $Conditions, [Parameter(Mandatory)] $Want)
    $defaults = (Get-FenceRules).condition_defaults.values
    $got = Get-FlatConditions -Object $Conditions
    $expected = Get-FlatConditions -Object $Want
    $out = @()
    foreach ($path in @(@($got.Keys) + @($expected.Keys) | Sort-Object -Unique)) {
        if (Test-StringSetsEqual -A $got[$path] -B $expected[$path]) { continue }
        if (-not $expected.ContainsKey($path) -and $defaults.ContainsKey($path) -and (Test-StringSetsEqual -A $got[$path] -B $defaults[$path])) { continue }
        $out += $path
    }
    return $out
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
    # Every other condition: the target and the locations have their own codes above.
    $want = (New-FencePolicyBody -ServicePrincipalId $ServicePrincipalId -NamedLocationId $(if ($locationId) { $locationId } else { '(none)' })).conditions
    $others = @(Get-FenceConditionDiffs -Conditions $conditions -Want $want | Where-Object { $_ -notin 'clientApplications.includeServicePrincipals', 'locations.includeLocations', 'locations.excludeLocations' })
    if ($others.Count -gt 0) { $r.drift += "fence-conditions-differ: the policy's conditions differ from the ones bootstrap writes at $($others -join ', '), so it may not block every sign-in from outside the ranges" }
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
    throw (New-Refusal $first "refused: the identity location fence exists but differs from data/identity-fence.json and is never corrected silently (design 14, N1): $(@($State.drift) -join '; '). Fix or remove it by hand, then run again. If it was created moments ago, Graph's listing may lag: running again is enough")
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

function Assert-FenceScopes {
    # J12 check 4: the operator's own sign-in must carry the data scopes for what is about to happen (read or write), by exact
    # name against scp; a missing one is the named refusal scope-missing, before the call. A token may carry more.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][ValidateSet('read', 'write')][string] $Mode)
    $rules = Get-FenceRules
    $required = @($rules.delegated_scopes.$Mode | ForEach-Object { [string] (Get-ReadbackField -Object $_ -Name 'scope') })
    $have = @($Client.GetScopes("$script:BootstrapGraph$($rules.graph.policies.path)"))
    $missing = @($required | Where-Object { $_ -cnotin $have })
    if ($missing.Count -gt 0) { throw (New-Refusal 'scope-missing' "refused: the operator's Graph sign-in lacks delegated scope(s) $($missing -join ', ') (data/identity-fence.json delegated_scopes.$Mode); the fence is not $(if ($Mode -eq 'read') { 'read' } else { 'written' })") }
}

function Read-IdentityFence {
    <#
      .SYNOPSIS
      Bootstrap, the READ half, before any write: the licence (subscribedSkus, B1), the named locations and the Conditional
      Access policies under the operator's delegated token; drift refuses here with nothing written. Returns the snapshot
      Complete-IdentityFence completes: @{ licensed; ranges; state }.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string[]] $Ranges, [Parameter(Mandatory)][string] $ServicePrincipalId)
    $rules = Get-FenceRules
    $skus = @($Client.List("$script:BootstrapGraph/subscribedSkus") | Where-Object { $null -ne $_ })
    $licensed = Test-WorkloadIdentityLicence -Skus $skus
    if (-not $licensed) {
        # J12: the Conditional Access reads need the operator's own sign-in; a tenant without the licence gets no fence, so
        # nothing is read and no browser opens (B1: NOT AVAILABLE, the exception recorded by Complete-IdentityFence).
        Write-StampLog "fence: workload-identity CA licence ABSENT ($($skus.Count) SKU(s) read; data/fleet-identity.json workload_identity_licence); the fence is not read and nothing is created; $($Ranges.Count) allowed range(s) in the values file"
        return [ordered]@{ licensed = $false; ranges = $Ranges; state = $null; skus = $skus.Count }
    }
    Assert-FenceScopes -Client $Client -Mode 'read'
    $locations = @($Client.List("$script:BootstrapGraph$($rules.graph.named_locations.path)") | Where-Object { $null -ne $_ })
    $policies = @($Client.List("$script:BootstrapGraph$($rules.graph.policies.path)") | Where-Object { $null -ne $_ })
    $state = Get-FenceState -Policies $policies -Locations $locations -ServicePrincipalId $ServicePrincipalId -AllowedRanges $Ranges
    Assert-FenceNoDrift -State $state
    Write-StampLog "fence: workload-identity CA licence $(if ($licensed) { 'present' } else { 'ABSENT' }) ($($skus.Count) SKU(s) read; data/fleet-identity.json workload_identity_licence); fence reads '$($state.status)'; $($Ranges.Count) allowed range(s) in the values file"
    return [ordered]@{ licensed = $licensed; ranges = $Ranges; state = $state; skus = $skus.Count }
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
        $exceptions += [string] $rules.licence.exception
        Write-StampLog "fence: workload-identity CA: NOT AVAILABLE (licence); nothing created for the fence (Learn: Workload Identities Premium is required to create or modify Conditional Access policies scoped to service principals). EXCEPTION $($rules.licence.exception)"
    }
    else {
        $location = $state.location
        if ($null -eq $location -or $null -eq $state.policy) { Assert-FenceScopes -Client $Client -Mode 'write' }   # J12 check 4: before the first write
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
        if ($state.status -notin @('on', 'report-only')) { throw (New-Refusal 'fence-readback' "refused: the fence read back '$($state.status)' after bootstrap. Graph's listing can lag a new policy: run bootstrap again, it goes on from here") }
        $Readback.objects = @($Readback.objects) + @(
            [ordered]@{ id = $locationId; type = 'identity-fence-location'; state = 'OK' },
            [ordered]@{ id = [string] (Get-ReadbackField -Object $state.policy -Name 'id'); type = 'identity-fence-policy'; state = $(if ($state.status -eq 'on') { 'enabled' } else { 'report-only' }) }
        )
        foreach ($g in @($state.gaps)) { $exceptions += [string] $g }
        Write-StampLog "fence: read-back: policy $($state.status) (switch-on is a separate typed step: stamp bootstrap -EnableFence, after a sign-in from inside the range is proven); $writes write(s)"
    }
    $Readback.counts.fence_writes_sent = $writes
    return [ordered]@{ writes = $writes; status = $(if ($null -ne $state) { $state.status } else { 'not-read' }); exceptions = @($exceptions) }
}

function Invoke-BootstrapFence {
    # Bootstrap's fence step: read, then complete. With no ranges (the relaxed profile only) nothing is read or created.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Ranges, [Parameter(Mandatory)][string] $ServicePrincipalId, [Parameter(Mandatory)] $Readback)
    if ($Ranges.Count -eq 0) {
        Write-StampLog "fence: the values file has no $((Get-FenceRules).values_key); no location fence is made. EXCEPTION fence-ranges-empty"
        $Readback.counts.fence_writes_sent = 0
        return [ordered]@{ writes = 0; status = 'missing'; exceptions = @('fence-ranges-empty') }
    }
    $snapshot = Read-IdentityFence -Client $Client -Ranges $Ranges -ServicePrincipalId $ServicePrincipalId
    return (Complete-IdentityFence -Client $Client -Snapshot $snapshot -ServicePrincipalId $ServicePrincipalId -Readback $Readback)
}

function Enable-IdentityFence {
    <#
      .SYNOPSIS
      stamp bootstrap -EnableFence (design 14; data/identity-fence.json enable): after the account guard and the tenant
      check, the typed phrase; refuses unless exactly one fence policy exists, it is report-only and is what bootstrap writes, the
      named location's ranges equal the values file, and this machine's own egress address is inside them; then PATCH state to enabled and read it back.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Network, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][string] $ServicePrincipalId, [Parameter(Mandatory)] $Readback, [scriptblock] $Reader)
    $rules = Get-FenceRules
    $snap = Read-IdentityFence -Client $Client -Ranges @(Get-FenceAllowedRanges -V $V) -ServicePrincipalId $ServicePrincipalId
    if (-not $snap.licensed) { throw (New-Refusal 'fence-not-available-licence' 'refused: Workload Identities Premium is required to modify a Conditional Access policy scoped to a service principal (Learn); the fence stays report-only') }
    $state = $snap.state
    if ($state.status -eq 'missing') { throw (New-Refusal 'fence-missing' 'refused: no identity location fence exists to switch on; run stamp bootstrap first (with the Workload ID Premium licence present)') }
    if ($state.status -eq 'on') { Write-StampLog 'fence: already enabled; no change'; $Readback.counts.fence_writes_sent = 0; return [ordered]@{ writes = 0; status = 'on' } }
    if ($state.status -ne 'report-only') { throw (New-Refusal "fence-$($state.status)" "refused: the fence policy reads '$($state.state)', not report-only; -EnableFence switches report-only to enabled only") }
    $egress = [string] $Network.GetEgressAddress()
    if (-not (Test-AddressInRanges -Address $egress -Ranges @($snap.ranges))) { throw (New-Refusal 'fence-would-lock-out' "refused: this machine's egress address $egress is outside $($rules.values_key); switching the fence on would block the stamp from here. Fix the ranges or run from the install site") }
    Confirm-TypedPhrase -Name ([string] $rules.enable.phrase_name) -Reader $Reader | Out-Null
    Assert-FenceScopes -Client $Client -Mode 'write'   # J12 check 4: before the PATCH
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
