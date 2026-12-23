# J11 check 3: the workload-identity location fence (lib/identity/Fence.ps1). Unit: Get-FenceState over Graph-shaped rows.
# End-to-end on the fakes: stamp bootstrap reads the licence first, creates the named location and the report-only policy only
# when licensed, is idempotent, refuses drift and empty ranges by name; stamp bootstrap -EnableFence is the typed switch-on.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Rules = Get-StampData 'identity-fence'
    $script:Sp = '0e0e0e0e-0000-4000-8000-00000000000e'
    $script:Loc = 'ab1ab1ab-0000-4000-8000-000000000001'
    function New-Loc { param([string[]] $Ranges = @('203.0.113.0/24'), [string] $Name = $script:Rules.named_location_display_name) [ordered]@{ id = $script:Loc; displayName = $Name; isTrusted = $false; ipRanges = @($Ranges | ForEach-Object { @{ '@odata.type' = '#microsoft.graph.iPv4CidrRange'; cidrAddress = $_ } }) } }
    function New-Pol { param([string] $State = 'enabledForReportingButNotEnforced', [string[]] $Targets = @($script:Sp), [string[]] $Exclude = @($script:Loc), [string[]] $Grant = @('block'), [string] $Name = $script:Rules.policy_display_name)
        [ordered]@{ id = 'cafe0000-0000-4000-8000-000000000001'; displayName = $Name; state = $State; conditions = @{ applications = @{ includeApplications = @('All') }; clientApplications = @{ includeServicePrincipals = @($Targets) }; locations = @{ includeLocations = @('All'); excludeLocations = @($Exclude) } }; grantControls = @{ operator = 'OR'; builtInControls = @($Grant) } } }
    function Invoke-Bootstrap { param([Parameter(Mandatory)] $World, [string[]] $Typed = @(), [string[]] $ExtraArgs = @()) Invoke-Stamp -Verb 'bootstrap' -Values $World.values -Typed $Typed -ExtraArgs $ExtraArgs }
    function Get-FakeFence { $s = Read-FakeState; [ordered]@{ policies = @($s.ca_policies | Where-Object { $_.displayName -eq $script:Rules.policy_display_name }); locations = @($s.named_locations | Where-Object { $_.displayName -eq $script:Rules.named_location_display_name }) } }
}

Describe 'Get-FenceState judges the fence from Graph rows (unit)' {
    It 'no policy and no location: missing (gap fence-missing), no drift' {
        $r = Get-FenceState -Policies @() -Locations @() -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')
        $r.status | Should -Be 'missing'; @($r.gaps) | Should -Be @('fence-missing'); @($r.drift).Count | Should -Be 0
    }
    It 'the data shape, report-only: status report-only (gap fence-report-only)' {
        $r = Get-FenceState -Policies @((New-Pol)) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')
        $r.status | Should -Be 'report-only'; @($r.gaps) | Should -Be @('fence-report-only'); @($r.drift).Count | Should -Be 0
    }
    It 'the data shape, enabled: ON, no gap' {
        $r = Get-FenceState -Policies @((New-Pol -State 'enabled')) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')
        $r.status | Should -Be 'on'; @($r.gaps).Count | Should -Be 0
    }
    It 'disabled: gap fence-disabled' {
        (Get-FenceState -Policies @((New-Pol -State 'disabled')) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')).gaps | Should -Be @('fence-disabled')
    }
    It 'drift (N1): another target, a second target, another location, different ranges, a non-block grant, two policies by name' {
        (Get-FenceState -Policies @((New-Pol -Targets @('0f0f0f0f-0000-4000-8000-00000000000f'))) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')).drift -join ' ' | Should -Match 'fence-target-differs'
        (Get-FenceState -Policies @((New-Pol -Targets @($Sp, '0f0f0f0f-0000-4000-8000-00000000000f'))) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')).drift -join ' ' | Should -Match 'fence-target-differs'
        (Get-FenceState -Policies @((New-Pol -Exclude @('ab1ab1ab-0000-4000-8000-000000000009'))) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')).drift -join ' ' | Should -Match 'fence-location-differs'
        (Get-FenceState -Policies @((New-Pol)) -Locations @((New-Loc -Ranges @('198.51.100.0/24'))) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')).drift -join ' ' | Should -Match 'fence-ranges-differ'
        (Get-FenceState -Policies @((New-Pol -Grant @('mfa'))) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')).drift -join ' ' | Should -Match 'fence-grant-differs'
        $two = Get-FenceState -Policies @((New-Pol), (New-Pol)) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')
        $two.status | Should -Be 'ambiguous'; $two.drift -join ' ' | Should -Match 'fence-ambiguous'
        { Assert-FenceNoDrift -State $two } | Should -Throw '*never corrected*'
    }
    It 'twin (B1): a policy that blocks less than it seems is never ON: <name>' -ForEach @(
        @{ name = 'only one app'; path = 'applications.includeApplications'; edit = { param($c) $c.applications.includeApplications = @('00000002-0000-0ff1-ce00-000000000000') } },
        @{ name = 'Microsoft Graph excluded'; path = 'applications.excludeApplications'; edit = { param($c) $c.applications['excludeApplications'] = @('00000003-0000-0000-c000-000000000000') } },
        @{ name = 'only at high service principal risk'; path = 'servicePrincipalRiskLevels'; edit = { param($c) $c['servicePrincipalRiskLevels'] = @('high') } },
        @{ name = 'the stamp''s own service principal excluded'; path = 'clientApplications.excludeServicePrincipals'; edit = { param($c) $c.clientApplications['excludeServicePrincipals'] = @('0e0e0e0e-0000-4000-8000-00000000000e') } },
        @{ name = 'a condition this code has never heard of'; path = 'somethingNew.mode'; edit = { param($c) $c['somethingNew'] = @{ mode = 'x' } } },
        @{ name = 'only browser clients'; path = 'clientAppTypes'; edit = { param($c) $c['clientAppTypes'] = @('browser') } }
    ) {
        $p = New-Pol -State 'enabled'; & $edit $p.conditions
        $r = Get-FenceState -Policies @($p) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')
        $r.status | Should -Be 'drift'
        $r.drift -join ' ' | Should -Match ([regex]::Escape("fence-conditions-differ: the policy's conditions differ from the ones bootstrap writes at $path"))
    }
    It 'what Graph adds by itself is not drift: nulls, empty lists, @odata annotations and the documented defaults' {
        $p = New-Pol -State 'enabled'
        $p.conditions['clientAppTypes'] = @('all'); $p.conditions['platforms'] = $null; $p.conditions['signInRiskLevels'] = @(); $p.conditions['devices'] = @{}
        $p.conditions['users'] = @{ includeUsers = @('None'); excludeUsers = @() }; $p.conditions.applications['excludeApplications'] = @(); $p.conditions.applications['applicationFilter'] = $null
        $p.conditions.clientApplications['excludeServicePrincipals@odata.type'] = '#Collection(String)'
        (Get-FenceState -Policies @(($p | ConvertTo-Json -Depth 10 | ConvertFrom-Json)) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')).status | Should -Be 'on'
    }
    It 'W2: a range wider than Learn allows refuses by name' {
        foreach ($c in '203.0.113.0/0', '198.51.100.0/8') { ({ Get-FenceAllowedRanges -V @{ allowed_ip_ranges = @($c) } } | Should -Throw -PassThru).Exception.Reason | Should -Be 'fence-range-too-wide' }   # documentation addresses only (Hygiene.Tests)
        Get-FenceAllowedRanges -V @{ allowed_ip_ranges = @('198.51.100.0/9') } | Should -Be @('198.51.100.0/9')
    }
    It 'Test-AddressInRanges: inside, the edges, and outside' {
        Test-AddressInRanges -Address '203.0.113.255' -Ranges @('198.51.100.7/32', '203.0.113.0/24') | Should -BeTrue
        Test-AddressInRanges -Address '198.51.100.7' -Ranges @('198.51.100.7/32') | Should -BeTrue
        Test-AddressInRanges -Address '198.51.100.1' -Ranges @('203.0.113.0/24') | Should -BeFalse
        Test-AddressInRanges -Address '198.51.100.8' -Ranges @('198.51.100.7/32') | Should -BeFalse
    }
    It 'a policy by another name is not the fence (missing), and the range order does not matter' {
        (Get-FenceState -Policies @((New-Pol -Name 'something else')) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')).status | Should -Be 'missing'
        (Get-FenceState -Policies @((New-Pol -State 'enabled')) -Locations @((New-Loc -Ranges @('203.0.113.0/24', '198.51.100.7/32'))) -ServicePrincipalId $Sp -AllowedRanges @('198.51.100.7/32', '203.0.113.0/24')).status | Should -Be 'on'
    }
    It 'Get-FenceAllowedRanges: sorted unique CIDRs; empty, missing and malformed refuse by name' {
        Get-FenceAllowedRanges -V @{ allowed_ip_ranges = @('203.0.113.0/24', '198.51.100.7/32', '203.0.113.0/24') } | Should -Be @('198.51.100.7/32', '203.0.113.0/24')
        ({ Get-FenceAllowedRanges -V @{} } | Should -Throw -PassThru).Exception.Reason | Should -Be 'fence-ranges-empty'
        ({ Get-FenceAllowedRanges -V @{ allowed_ip_ranges = @() } } | Should -Throw -PassThru).Exception.Reason | Should -Be 'fence-ranges-empty'
        ({ Get-FenceAllowedRanges -V @{ allowed_ip_ranges = @('203.0.113.0') } } | Should -Throw -PassThru).Exception.Reason | Should -Be 'fence-range-shape'
        ({ Get-FenceAllowedRanges -V @{ allowed_ip_ranges = @('203.0.113.0/33') } } | Should -Throw -PassThru).Exception.Reason | Should -Be 'fence-range-shape'
        ({ Get-FenceAllowedRanges -V @{ allowed_ip_ranges = @('203.0.113.999/24') } } | Should -Throw -PassThru).Exception.Reason | Should -Be 'fence-range-shape'
    }
    It 'Test-WorkloadIdentityLicence: the data skuPartNumber, Enabled, with units; not a suspended SKU, not one without units, not another SKU' {
        $wid = (Get-StampData 'fleet-identity').workload_identity_licence
        $ok = @{ skuPartNumber = [string] $wid.sku_part_numbers[0]; capabilityStatus = 'Enabled'; prepaidUnits = @{ enabled = 1 } }
        Test-WorkloadIdentityLicence -Skus @($ok) | Should -BeTrue
        Test-WorkloadIdentityLicence -Skus @(@{ skuPartNumber = [string] $wid.sku_part_numbers[0]; capabilityStatus = 'Suspended'; prepaidUnits = @{ enabled = 1 } }) | Should -BeFalse
        Test-WorkloadIdentityLicence -Skus @(@{ skuPartNumber = [string] $wid.sku_part_numbers[0]; capabilityStatus = 'Enabled'; prepaidUnits = @{ enabled = 0 } }) | Should -BeFalse
        Test-WorkloadIdentityLicence -Skus @(@{ skuPartNumber = 'EXAMPLE_E5'; capabilityStatus = 'Enabled'; prepaidUnits = @{ enabled = 5 } }) | Should -BeFalse
        Test-WorkloadIdentityLicence -Skus @() | Should -BeFalse
    }
    It 'the policy body is the Learn shape: all resources, exactly the one service principal, every location except the named one, block, report-only' {
        $b = New-FencePolicyBody -ServicePrincipalId $Sp -NamedLocationId $Loc
        $b.state | Should -Be $Rules.states.report_only
        @($b.conditions.clientApplications.includeServicePrincipals) | Should -Be @($Sp)
        @($b.conditions.applications.includeApplications) | Should -Be @('All')
        @($b.conditions.locations.includeLocations) | Should -Be @('All')
        @($b.conditions.locations.excludeLocations) | Should -Be @($Loc)
        @($b.grantControls.builtInControls) | Should -Be @('block')
        $row = [ordered]@{ id = 'x' }; foreach ($k in $b.Keys) { $row[$k] = $b[$k] }
        (Get-FenceState -Policies @($row) -Locations @((New-Loc)) -ServicePrincipalId $Sp -AllowedRanges @('203.0.113.0/24')).status | Should -Be 'report-only'
        $l = New-FenceLocationBody -Ranges @('203.0.113.0/24')
        $l.'@odata.type' | Should -Be '#microsoft.graph.ipNamedLocation'
        $l.isTrusted | Should -BeFalse
        $l.ipRanges[0].cidrAddress | Should -Be '203.0.113.0/24'
    }
}

Describe 'stamp bootstrap builds the fence, licence first (end-to-end on the fakes)' {
    It 'licensed tenant: ONE named location from allowed_ip_ranges and ONE report-only policy targeting exactly the stamp SP (2 fence writes); a second run sends 0' {
        $w = New-TestWorld   # Add-FakeStampTenant seeds the Workload ID SKU and the identity
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        $rb.counts.fence_writes_sent | Should -Be 2
        $f = Get-FakeFence
        @($f.locations).Count | Should -Be 1
        @($f.locations[0].ipRanges | ForEach-Object { $_.cidrAddress }) | Should -Be @('203.0.113.0/24')
        @($f.policies).Count | Should -Be 1
        $f.policies[0].state | Should -Be $Rules.states.report_only
        @($f.policies[0].conditions.clientApplications.includeServicePrincipals) | Should -Be @((Read-FakeState).sps[0].id)
        @($f.policies[0].conditions.locations.excludeLocations) | Should -Be @($f.locations[0].id)
        @($f.policies[0].grantControls.builtInControls) | Should -Be @('block')
        @($rb.objects | Where-Object { $_.type -eq 'identity-fence-policy' -and $_.state -eq 'report-only' }).Count | Should -Be 1
        @($rb.objects | Where-Object { $_.type -eq 'identity-fence-location' }).Count | Should -Be 1
        @($rb.exceptions) | Should -Be @('fence-report-only')
        $r.output | Should -Match 'EXCEPTIONS \(1\): fence-report-only'
        $r.output | Should -Match 'switch-on is a separate typed step'
        $again = Invoke-Bootstrap -World $w
        $again.exit | Should -Be 0 -Because $again.output
        (Get-LatestReadback $w).counts.fence_writes_sent | Should -Be 0
        @((Get-FakeFence).policies).Count | Should -Be 1
    }
    It 'twin (B1): without the Workload ID Premium SKU, 0 fence writes, the NOT AVAILABLE (licence) line and the licence exception; the identity itself is still made' {
        $w = New-TestWorld
        $wid = (Get-StampData 'fleet-identity').workload_identity_licence
        Edit-FakeState { param($s) $s.subscribed_skus = @($s.subscribed_skus | Where-Object { $_.skuPartNumber -notin @($wid.sku_part_numbers) }) }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'workload-identity CA: NOT AVAILABLE \(licence\)'
        $rb = Get-LatestReadback $w
        $rb.counts.fence_writes_sent | Should -Be 0
        @($rb.exceptions) | Should -Be @($Rules.licence.exception)
        $f = Get-FakeFence; @($f.policies).Count | Should -Be 0; @($f.locations).Count | Should -Be 0
    }
    It 'without allowed_ip_ranges the relaxed profile bootstraps with no fence and the exception recorded, as plan does for it' {
        $w = New-TestWorld
        Set-TestValues $w @{ allowed_ip_ranges = $null }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        @((Get-LatestReadback $w).exceptions) | Should -Be @('fence-ranges-empty')
        (Get-LatestReadback $w).counts.fence_writes_sent | Should -Be 0
        @((Get-FakeFence).policies).Count | Should -Be 0
    }
    It 'twin: every other profile without allowed_ip_ranges refuses by name BEFORE any write (0 writes)' {
        $w = New-TestWorld -Bare
        Set-TestValues $w @{ allowed_ip_ranges = @(); client_id = $null; profile = 'customer-enclave' }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fence-ranges-empty'
        [int] (Read-FakeState).bootstrap_writes | Should -Be 0
        @((Read-FakeState).apps).Count | Should -Be 0
    }
    It 'twin (N1): a fence policy that targets another service principal refuses by name with no fence write and nothing corrected' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.named_locations = @((New-Loc)); $s.ca_policies = @($s.ca_policies) + @((New-Pol -Targets @('0f0f0f0f-0000-4000-8000-00000000000f'))) }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fence-target-differs'
        @((Get-FakeFence).policies[0].conditions.clientApplications.includeServicePrincipals) | Should -Be @('0f0f0f0f-0000-4000-8000-00000000000f') -Because 'never corrected'
        @((Read-FakeState).calls | Where-Object { $_ -like 'POST conditionalAccess/policies*' -or $_ -like 'POST namedLocations*' }).Count | Should -Be 0
    }
    It 'twin (N1): a named location by the data name with other ranges refuses by name (fence-ranges-differ), nothing written for the fence' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.named_locations = @((New-Loc -Ranges @('198.51.100.0/24'))) }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fence-ranges-differ'
        @((Read-FakeState).calls | Where-Object { $_ -like 'POST conditionalAccess/policies*' -or $_ -like 'POST namedLocations*' }).Count | Should -Be 0
    }
    It 'twin (B2): an app that already holds this signer''s certificate AND another one bootstraps, reports identity-extra-credential and removes nothing' {
        $w = New-TestWorld
        Edit-FakeState { param($s) foreach ($a in $s.apps) { $a.keyCredentials = @($a.keyCredentials) + @([ordered]@{ customKeyIdentifier = '52ED9B5038A47B9E2E2190715CC238359D4F8F73'; keyId = [guid]::NewGuid().ToString(); type = 'AsymmetricX509Cert'; usage = 'Verify'; displayName = 'leftover'; key = $null }) } }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        $rb.counts.identity_extra_credentials | Should -Be 1
        @($rb.exceptions) | Should -Contain 'identity-extra-credential'
        $r.output | Should -Match 'bootstrap removes nothing'
        @((Read-FakeState).apps[0].keyCredentials).Count | Should -Be 2
    }
}

Describe 'stamp bootstrap -EnableFence: the separate typed switch-on (end-to-end on the fakes)' {
    BeforeEach {
        $script:w = New-TestWorld
        (Invoke-Bootstrap -World $script:w).exit | Should -Be 0
        $script:phrase = (Get-StampData 'confirmations').phrases[[string] $Rules.enable.phrase_name]
    }
    It 'with the typed phrase: the policy reads back enabled (1 write); a second run says no change' {
        $r = Invoke-Bootstrap -World $w -Typed @($phrase) -ExtraArgs @('-EnableFence')
        $r.exit | Should -Be 0 -Because $r.output
        (Get-FakeFence).policies[0].state | Should -Be 'enabled'
        $rb = Get-LatestReadback $w
        $rb.counts.fence_writes_sent | Should -Be 1
        @($rb.objects | Where-Object { $_.type -eq 'identity-fence-policy' -and $_.state -eq 'enabled' }).Count | Should -Be 1
        $again = Invoke-Bootstrap -World $w -Typed @($phrase) -ExtraArgs @('-EnableFence')
        $again.exit | Should -Be 0
        $again.output | Should -Match 'already enabled; no change'
        # The fence now reads ON at plan: no fence gap for the relaxed profile.
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $prb = Get-LatestReadback $w
        $prb.counts.fence_status_on | Should -Be 1
        @($prb.exceptions) | Should -Not -Contain 'fence-report-only'
    }
    It 'twin: a wrong phrase refuses by name and the policy stays report-only' {
        $r = Invoke-Bootstrap -World $w -Typed @('enable it') -ExtraArgs @('-EnableFence')
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-phrase-mismatch'
        (Get-FakeFence).policies[0].state | Should -Be $Rules.states.report_only
    }
    It 'twin: no phrase typed (stdin ends) refuses by name' {
        $r = Invoke-Bootstrap -World $w -ExtraArgs @('-EnableFence')
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-phrase-empty'
        (Get-FakeFence).policies[0].state | Should -Be $Rules.states.report_only
    }
    It 'twin (W3): from an address outside the ranges the switch refuses by name before the phrase; the policy stays report-only' {
        Edit-FakeState { param($s) $s.egress = '192.0.2.50' }
        $r = Invoke-Bootstrap -World $w -Typed @($phrase) -ExtraArgs @('-EnableFence')
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fence-would-lock-out'
        (Get-FakeFence).policies[0].state | Should -Be $Rules.states.report_only
    }
    It 'twin (N1): a drifted fence (another target) refuses by name before the phrase is even asked' {
        Edit-FakeState { param($s) foreach ($p in $s.ca_policies) { if ($p.displayName -eq $Rules.policy_display_name) { $p.conditions.clientApplications.includeServicePrincipals = @('0f0f0f0f-0000-4000-8000-00000000000f') } } }
        $r = Invoke-Bootstrap -World $w -Typed @($phrase) -ExtraArgs @('-EnableFence')
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fence-target-differs'
    }
    It 'twin (B1): without the licence the switch refuses by name (fence-not-available-licence) and writes nothing' {
        $wid = (Get-StampData 'fleet-identity').workload_identity_licence
        Edit-FakeState { param($s) $s.subscribed_skus = @($s.subscribed_skus | Where-Object { $_.skuPartNumber -notin @($wid.sku_part_numbers) }) }
        $before = [int] (Read-FakeState).bootstrap_writes
        $r = Invoke-Bootstrap -World $w -Typed @($phrase) -ExtraArgs @('-EnableFence')
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fence-not-available-licence'
        [int] (Read-FakeState).bootstrap_writes | Should -Be $before
    }
    It 'twin: without a fence to switch on, refuses by name (fence-missing)' {
        Edit-FakeState { param($s) $s.ca_policies = @($s.ca_policies | Where-Object { $_.displayName -ne $Rules.policy_display_name }); $s.named_locations = @() }
        $r = Invoke-Bootstrap -World $w -Typed @($phrase) -ExtraArgs @('-EnableFence')
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fence-missing'
    }
}
