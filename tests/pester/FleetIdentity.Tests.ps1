# Fleet-test identity tools (fleet identity design v2 sections 2 to 5), offline: the runner, the read-back, the policy
# switch and the remover against tests/pester/fakes/FleetIdentityAzure.ps1; the sudo wrapper checked statically. No
# Azure, Graph or az call.
BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    . (Join-Path (Get-RepoRoot) 'ops' 'fleet-identity' 'lib' 'FleetIdentity.ps1')
    . (Join-Path $PSScriptRoot 'fakes' 'FleetIdentityAzure.ps1')
    $script:Ops = Join-Path (Get-RepoRoot) 'ops' 'fleet-identity'
    $script:Pair = New-TestSignerPair
    $script:FleetRules = Get-FleetIdentityRules

    function New-FleetWorld {
        # A temp dir outside the repo: the private values file (naming the fake's tenant and subscription), the public
        # .cer, and the fake.
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ('fleet-id-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $root | Out-Null
        $fake = New-FakeFleetAzure
        $values = [ordered]@{
            tenant_id              = $fake.State.account.tenantId
            subscription_id        = $fake.State.account.id
            resource_group_name    = 'stamp-rehearsal-fleettest'
            location               = 'westus2'
            display_name           = 'stamp-fleet-test-example'
            named_location_name    = 'fleet-egress'
            egress_cidr            = '203.0.113.10/32'
            ca_policy_display_name = 'stamp: fleet-test identity only from fleet-egress'
        }
        $valuesPath = Join-Path $root 'values.json'
        $values | ConvertTo-Json | Set-Content -LiteralPath $valuesPath -Encoding utf8
        $cer = Join-Path $root 'fleet.cer'
        [System.IO.File]::WriteAllBytes($cer, $script:Pair.Info.Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert))
        return [pscustomobject]@{ root = $root; fake = $fake; values = $valuesPath; valuesObject = $values; cer = $cer }
    }
    function Set-FleetValues {
        param([Parameter(Mandatory)] $World, [Parameter(Mandatory)][hashtable] $Changes)
        $v = Get-Content -LiteralPath $World.values -Raw | ConvertFrom-Json -AsHashtable
        foreach ($k in $Changes.Keys) { $v[$k] = $Changes[$k] }
        $v | ConvertTo-Json | Set-Content -LiteralPath $World.values -Encoding utf8
    }
    function Get-RefusalReason {
        # The named refusal's reason (StampRefusal) or the 'refused: <id>' message; '(none)' when nothing was refused.
        param([Parameter(Mandatory)][scriptblock] $Do)
        try { & $Do | Out-Null; return '(none)' } catch {
            $e = $_.Exception
            if ($e.PSObject.Properties['Reason']) { return [string] $e.Reason }
            if ($e.Message -match '^refused: ([a-z0-9-]+):') { return $Matches[1] }
            return $e.Message
        }
    }
    function Invoke-FleetBootstrapInWorld {
        param([Parameter(Mandatory)] $World)
        return (Invoke-FleetIdentityBootstrap -Client $World.fake -ValuesPath $World.values -CertificatePath $World.cer)
    }
    function New-FakeClock {
        $c = [pscustomobject]@{ T = [datetime]::new(2026, 12, 21, 12, 0, 0, [System.DateTimeKind]::Utc); Sleeps = 0 }
        $c | Add-Member -MemberType ScriptMethod -Name Now -Value { return $this.T }
        $c | Add-Member -MemberType ScriptMethod -Name Sleep -Value { param([int] $Seconds) $this.Sleeps++; $this.T = $this.T.AddSeconds($Seconds) }
        return $c
    }
    function Get-Writes { param($Fake) return @($Fake.Requests | Where-Object { $_.Method -ne 'GET' }) }
}

Describe 'the runner (design v2 section 4, fake Graph and ARM)' {
    BeforeEach { $script:w = New-FleetWorld; Start-StampLogCapture }
    It 'prints the S2 line first, then builds everything and reads it back: 4 Graph roles, 2 Azure assignments, 0 secrets, 1 certificate, report-only' {
        $s = Invoke-FleetBootstrapInWorld -World $w
        $lines = @(Get-StampLogLines)
        $lines[0] | Should -Match "S2: the device-code sign-in page must have shown the app 'Microsoft Azure CLI'"
        $s.graph_roles | Should -Be 4
        $s.azure_assignments | Should -Be 2
        $s.secrets | Should -Be 0
        $s.certificates | Should -Be 1
        $s.policy_state | Should -BeExactly 'enabledForReportingButNotEnforced'
        $s.sp_id | Should -Be $w.fake.State.sps[0].id
        $w.fake.AccountCalls | Should -Be 1
    }
    It 'the group is created in the values region with the rehearsal tag, before the plan' {
        $null = Invoke-FleetBootstrapInWorld -World $w
        $rg = @($w.fake.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Url.Contains('/resourcegroups/stamp-rehearsal-fleettest?api-version=') })
        $rg.Count | Should -Be 1
        $body = $rg[0].BodyJson | ConvertFrom-Json
        $body.location | Should -Be 'westus2'
        $body.tags.'stamp-rehearsal' | Should -Be 'stamp-rehearsal-fleettest'
        $order = @($w.fake.Requests | ForEach-Object Url)
        [array]::IndexOf($order, $rg[0].Url) | Should -BeLessThan ([array]::IndexOf($order, @($order | Where-Object { $_ -like '*/applications' })[0]))
    }
    It 'the named location holds the egress /32, and the policy blocks the one service principal everywhere but there, report-only' {
        $null = Invoke-FleetBootstrapInWorld -World $w
        $loc = $w.fake.State.namedLocations[0]
        $loc.displayName | Should -Be 'fleet-egress'
        $loc.ipRanges[0].cidrAddress | Should -Be '203.0.113.10/32'
        @($w.fake.State.policies).Count | Should -Be 1
        $p = @($w.fake.Requests | Where-Object { $_.Method -eq 'POST' -and $_.Url -like '*/conditionalAccess/policies' })[0].BodyJson | ConvertFrom-Json
        $p.state | Should -BeExactly 'enabledForReportingButNotEnforced'
        @($p.conditions.clientApplications.includeServicePrincipals) | Should -Be @($w.fake.State.sps[0].id)
        @($p.conditions.applications.includeApplications) | Should -Be @('All')
        @($p.conditions.locations.includeLocations) | Should -Be @('All')
        @($p.conditions.locations.excludeLocations) | Should -Be @($loc.id)
        @($p.grantControls.builtInControls) | Should -Be @('block')
        $p.conditions.PSObject.Properties['users'] | Should -BeNullOrEmpty
    }
    It 'twin: refuses a wrong tenant before any request, after the S2 line' {
        $w.fake.State.account.tenantId = '0c0c0c0c-0000-4000-8000-00000000000c'
        Get-RefusalReason { Invoke-FleetBootstrapInWorld -World $w } | Should -Be 'fleet-tenant-mismatch'
        $w.fake.Requests.Count | Should -Be 0
        @(Get-StampLogLines)[0] | Should -Match 'Microsoft Azure CLI'
    }
    It 'twin: refuses a wrong subscription before any request' {
        $w.fake.State.account.id = '0d0d0d0d-0000-4000-8000-00000000000d'
        Get-RefusalReason { Invoke-FleetBootstrapInWorld -World $w } | Should -Be 'fleet-subscription-mismatch'
        $w.fake.Requests.Count | Should -Be 0
    }
    It 'twin: refuses without a Workload ID licence (or with one not Enabled), writing nothing' {
        $w.fake.State.skus[0].capabilityStatus = 'Suspended'
        Get-RefusalReason { Invoke-FleetBootstrapInWorld -World $w } | Should -Be 'fleet-licence-missing'
        @(Get-Writes $w.fake).Count | Should -Be 0
    }
    It 'twin: refuses when an application with the display name exists, writing nothing' {
        $w.fake.State.apps.Add([ordered]@{ id = 'x1'; appId = 'x2'; displayName = 'stamp-fleet-test-example'; passwordCredentials = @(); keyCredentials = @() })
        Get-RefusalReason { Invoke-FleetBootstrapInWorld -World $w } | Should -Be 'fleet-app-exists'
        @(Get-Writes $w.fake).Count | Should -Be 0
    }
    It 'twin: refuses when the group exists, writing nothing' {
        $w.fake.State.groups.Add([ordered]@{ name = 'stamp-rehearsal-fleettest'; tags = @{} })
        Get-RefusalReason { Invoke-FleetBootstrapInWorld -World $w } | Should -Be 'fleet-group-exists'
        @(Get-Writes $w.fake).Count | Should -Be 0
    }
    It 'refuses anything but a public .cer: another extension, a private key block' {
        $pfx = Join-Path $w.root 'fleet.pfx'
        Copy-Item -LiteralPath $w.cer -Destination $pfx
        Get-RefusalReason { Invoke-FleetIdentityBootstrap -Client $w.fake -ValuesPath $w.values -CertificatePath $pfx } | Should -Be 'fleet-certificate-not-cer'
        $bad = Join-Path $w.root 'bad.cer'
        Set-Content -LiteralPath $bad -Value ("-----BEGIN " + "PRIVATE KEY-----`nAAAA`n-----END " + "PRIVATE KEY-----")
        Get-RefusalReason { Invoke-FleetIdentityBootstrap -Client $w.fake -ValuesPath $w.values -CertificatePath $bad } | Should -Be 'fleet-certificate-has-key'
        @(Get-Writes $w.fake).Count | Should -Be 0
    }
    It 'values: refuses an unknown key, a group without the rehearsal prefix, and an egress range wider than /32, before any request' {
        Set-FleetValues -World $w -Changes @{ extra = 'x' }
        Get-RefusalReason { Invoke-FleetBootstrapInWorld -World $w } | Should -Be 'fleet-values-key-unknown'
        $w2 = New-FleetWorld
        Set-FleetValues -World $w2 -Changes @{ resource_group_name = 'rg-production' }
        Get-RefusalReason { Invoke-FleetBootstrapInWorld -World $w2 } | Should -Be 'fleet-values-group'
        $w3 = New-FleetWorld
        Set-FleetValues -World $w3 -Changes @{ egress_cidr = '203.0.113.0/24' }
        Get-RefusalReason { Invoke-FleetBootstrapInWorld -World $w3 } | Should -Be 'fleet-values-egress'
        foreach ($x in $w, $w2, $w3) { $x.fake.Requests.Count | Should -Be 0; $x.fake.AccountCalls | Should -Be 0 }
    }
    It 'the example values file has exactly the data keys and passes the rules (placeholder values only)' {
        $ex = Read-FleetIdentityValues -Path (Join-Path $Ops 'values.example.json') -Rules $FleetRules
        @($ex.Keys | Sort-Object) | Should -Be @($FleetRules.values_keys | Sort-Object)
        $ex.tenant_id | Should -Be '00000000-0000-0000-0000-000000000000'
    }
}

Describe 'the section 2 read-back (twins: each must refuse its mutant)' {
    BeforeAll {
        $script:rw = New-FleetWorld
        $null = Invoke-FleetIdentityBootstrap -Client $rw.fake -ValuesPath $rw.values -CertificatePath $rw.cer
        $script:RbValues = Read-FleetIdentityValues -Path $rw.values -Rules $FleetRules
        function Invoke-Readback {
            Assert-FleetIdentityReadback -Client $rw.fake -Values $RbValues -Rules $FleetRules -ServicePrincipalId $rw.fake.State.sps[0].id -ApplicationObjectId $rw.fake.State.apps[0].id -GraphServicePrincipalId $rw.fake.State.graphSpId
        }
        $script:Perm = Get-IdentityPermissions
    }
    It 'the untouched identity passes' { Get-RefusalReason { Invoke-Readback } | Should -Be '(none)' }
    It 'an extra ReadWrite Graph grant is refused' {
        $id = @($Perm.graph_application_permissions | Where-Object name -eq 'Policy.ReadWrite.ConditionalAccess')[0].id
        $a = [ordered]@{ id = 'extra-grant'; principalId = $rw.fake.State.sps[0].id; resourceId = $rw.fake.State.graphSpId; appRoleId = $id }
        $rw.fake.State.appRoleAssignments.Add($a)
        try { Get-RefusalReason { Invoke-Readback } | Should -Be 'readback-graph-readwrite' } finally { $null = $rw.fake.State.appRoleAssignments.Remove($a) }
    }
    It 'a grant missing from the set is refused' {
        $a = $rw.fake.State.appRoleAssignments[0]
        $null = $rw.fake.State.appRoleAssignments.Remove($a)
        try { Get-RefusalReason { Invoke-Readback } | Should -Be 'readback-graph-set' } finally { $rw.fake.State.appRoleAssignments.Insert(0, $a) }
    }
    It 'a custom role with an extra action is refused' {
        $perm = $rw.fake.State.roleDefinitions[0].properties.permissions[0]
        $before = @($perm.actions)
        $perm.actions = @($before + 'Microsoft.Resources/subscriptions/resourceGroups/write')
        try { Get-RefusalReason { Invoke-Readback } | Should -Be 'readback-custom-role-actions' } finally { $perm.actions = $before }
    }
    It 'a custom role with a notAction is refused, and one assignable at a second scope too' {
        $props = $rw.fake.State.roleDefinitions[0].properties
        $props.permissions[0].notActions = @('Microsoft.Network/networkWatchers/read')
        try { Get-RefusalReason { Invoke-Readback } | Should -Be 'readback-custom-role-actions' } finally { $props.permissions[0].notActions = @() }
        $scopes = @($props.assignableScopes)
        $props.assignableScopes = @($scopes + '/subscriptions/0e0e0e0e-0000-4000-8000-00000000000e')
        try { Get-RefusalReason { Invoke-Readback } | Should -Be 'readback-custom-role-scope' } finally { $props.assignableScopes = $scopes }
    }
    It 'any other Azure role is refused (Owner on the subscription; Contributor on the subscription instead of the group)' {
        $owner = [ordered]@{ id = '/subscriptions/x/providers/Microsoft.Authorization/roleAssignments/extra'; name = 'extra'; properties = [ordered]@{ roleDefinitionId = '/subscriptions/x/providers/Microsoft.Authorization/roleDefinitions/8e3af657-a8ff-443c-a75c-2fe8c4bcb635'; principalId = $rw.fake.State.sps[0].id; scope = "/subscriptions/$($RbValues.subscription_id)" } }
        $rw.fake.State.roleAssignments.Add($owner)
        try { Get-RefusalReason { Invoke-Readback } | Should -Be 'readback-azure-role' } finally { $null = $rw.fake.State.roleAssignments.Remove($owner) }
        $contrib = @($rw.fake.State.roleAssignments | Where-Object { $_.properties.roleDefinitionId -like '*/b24988ac-6180-42a0-ab88-20f7382dd24c' })[0]
        $scope = $contrib.properties.scope
        $contrib.properties.scope = "/subscriptions/$($RbValues.subscription_id)"
        try { Get-RefusalReason { Invoke-Readback } | Should -Be 'readback-azure-role' } finally { $contrib.properties.scope = $scope }
    }
    It 'a password credential on the application is refused' {
        $app = $rw.fake.State.apps[0]
        $app.passwordCredentials = @([ordered]@{ keyId = 'k'; displayName = 'secret' })
        try { Get-RefusalReason { Invoke-Readback } | Should -Be 'readback-password-credential' } finally { $app.passwordCredentials = @() }
    }
    It 'the untouched identity still passes after the mutants were undone' { Get-RefusalReason { Invoke-Readback } | Should -Be '(none)' }
}

Describe 'switching the location policy on (-EnableLocationPolicy)' {
    BeforeEach {
        $script:ew = New-FleetWorld
        $null = Invoke-FleetIdentityBootstrap -Client $ew.fake -ValuesPath $ew.values -CertificatePath $ew.cer
    }
    It 'after the typed domain and tenant id, PATCHes state enabled and reads it back' {
        $tenant = $ew.valuesObject.tenant_id
        $q = [System.Collections.Queue]::new(@('example.invalid', $tenant))   # the domain prompt comes first, then the tenant id (lib/Confirm.ps1)
        $reader = { param($Prompt) Write-Debug "prompt: $Prompt"; $q.Dequeue() }.GetNewClosure()
        $r = Invoke-FleetIdentityBootstrap -Client $ew.fake -ValuesPath $ew.values -EnableLocationPolicy -Reader $reader
        $r.policy_state | Should -BeExactly 'enabled'
        $ew.fake.State.policies[0].state | Should -BeExactly 'enabled'
        @($ew.fake.Requests | Where-Object Method -eq 'PATCH').Count | Should -Be 1
    }
    It 'twin: a wrong typed tenant id refuses and nothing is PATCHed' {
        $q = [System.Collections.Queue]::new(@('example.invalid', '0f0f0f0f-0000-4000-8000-00000000000f'))
        $reader = { param($Prompt) Write-Debug "prompt: $Prompt"; $q.Dequeue() }.GetNewClosure()
        Get-RefusalReason { Invoke-FleetIdentityBootstrap -Client $ew.fake -ValuesPath $ew.values -EnableLocationPolicy -Reader $reader } | Should -Be 'confirm-tenant-id-mismatch'
        @($ew.fake.Requests | Where-Object Method -eq 'PATCH').Count | Should -Be 0
    }
    It 'twin: a policy that targets more than the identity is never switched on' {
        $ew.fake.State.policies[0].conditions.clientApplications.includeServicePrincipals = @($ew.fake.State.sps[0].id, 'ServicePrincipalsInMyTenant')
        Get-RefusalReason { Invoke-FleetIdentityBootstrap -Client $ew.fake -ValuesPath $ew.values -EnableLocationPolicy -Reader { 'x' } } | Should -Be 'fleet-policy-scope'
        @($ew.fake.Requests | Where-Object Method -eq 'PATCH').Count | Should -Be 0
    }
    It 'a policy that is already on is refused (the switch is one way, from report-only)' {
        $ew.fake.State.policies[0].state = 'enabled'
        Get-RefusalReason { Invoke-FleetIdentityBootstrap -Client $ew.fake -ValuesPath $ew.values -EnableLocationPolicy -Reader { 'x' } } | Should -Be 'fleet-policy-state'
    }
}

Describe 'the remover (design v2 section 5)' {
    BeforeEach {
        $script:xw = New-FleetWorld
        $null = Invoke-FleetIdentityBootstrap -Client $xw.fake -ValuesPath $xw.values -CertificatePath $xw.cer
        $xw.fake.State.resources.Add([ordered]@{ id = '/subscriptions/s/resourceGroups/stamp-rehearsal-fleettest/providers/Microsoft.Network/virtualNetworks/v'; type = 'Microsoft.Network/virtualNetworks'; resourceGroup = 'stamp-rehearsal-fleettest'; tags = [ordered]@{ 'stamp-rehearsal' = 'stamp-rehearsal-fleettest' } })
        $xw.fake.Requests.Clear()
        Start-StampLogCapture
    }
    It 'removes everything, hard-deletes from deletedItems, and verifies every count is 0' {
        $counts = Remove-FleetIdentity -Client $xw.fake -ValuesPath $xw.values -Clock (New-FakeClock)
        foreach ($k in @($counts.Keys)) { $counts[$k] | Should -Be 0 -Because $k }
        $s = $xw.fake.State
        foreach ($k in 'apps', 'sps', 'deleted', 'policies', 'namedLocations', 'roleAssignments', 'roleDefinitions', 'groups', 'resources', 'appRoleAssignments') { @($s[$k]).Count | Should -Be 0 -Because $k }
        @($xw.fake.Requests | Where-Object { $_.Method -eq 'DELETE' -and $_.Url -like '*/directory/deletedItems/*' }).Count | Should -Be 2
        @(Get-StampLogLines)[0] | Should -Match 'Microsoft Azure CLI'
        # The policy goes before the named location it references, the assignments before the role definition.
        $order = @($xw.fake.Requests | Where-Object Method -eq 'DELETE' | ForEach-Object Url)
        [array]::IndexOf($order, @($order | Where-Object { $_ -like '*/conditionalAccess/policies/*' })[0]) | Should -BeLessThan ([array]::IndexOf($order, @($order | Where-Object { $_ -like '*/namedLocations/*' })[0]))
        [array]::IndexOf($order, @($order | Where-Object { $_ -like '*/roleAssignments/*' })[0]) | Should -BeLessThan ([array]::IndexOf($order, @($order | Where-Object { $_ -like '*/roleDefinitions/*' })[0]))
    }
    It 'a second run finds nothing, deletes nothing and still verifies 0' {
        $null = Remove-FleetIdentity -Client $xw.fake -ValuesPath $xw.values -Clock (New-FakeClock)
        $xw.fake.Requests.Clear()
        $null = Remove-FleetIdentity -Client $xw.fake -ValuesPath $xw.values -Clock (New-FakeClock)
        @($xw.fake.Requests | Where-Object Method -eq 'DELETE').Count | Should -Be 0
    }
    It 'twin: a group holding a resource NOT tagged as the rehearsal''s is refused before anything is deleted' {
        $xw.fake.State.resources.Add([ordered]@{ id = '/subscriptions/s/resourceGroups/stamp-rehearsal-fleettest/providers/Microsoft.Storage/storageAccounts/st'; type = 'Microsoft.Storage/storageAccounts'; resourceGroup = 'stamp-rehearsal-fleettest'; tags = [ordered]@{} })
        Get-RefusalReason { Remove-FleetIdentity -Client $xw.fake -ValuesPath $xw.values -Clock (New-FakeClock) } | Should -Be 'fleet-group-untagged-resources'
        @(Get-Writes $xw.fake).Count | Should -Be 0
        @($xw.fake.State.apps).Count | Should -Be 1
        @($xw.fake.State.groups).Count | Should -Be 1
    }
    It 'twin: a resource tagged for ANOTHER rehearsal group counts as untagged' {
        $xw.fake.State.resources.Add([ordered]@{ id = 'x'; type = 'Microsoft.Compute/disks'; resourceGroup = 'stamp-rehearsal-fleettest'; tags = [ordered]@{ 'stamp-rehearsal' = 'stamp-rehearsal-other' } })
        Get-RefusalReason { Remove-FleetIdentity -Client $xw.fake -ValuesPath $xw.values -Clock (New-FakeClock) } | Should -Be 'fleet-group-untagged-resources'
        @(Get-Writes $xw.fake).Count | Should -Be 0
    }
    It 'twin: a group that does not carry the rehearsal tag is not ours, and nothing is deleted' {
        $xw.fake.State.groups[0].tags = [ordered]@{}
        Get-RefusalReason { Remove-FleetIdentity -Client $xw.fake -ValuesPath $xw.values -Clock (New-FakeClock) } | Should -Be 'fleet-group-not-ours'
        @(Get-Writes $xw.fake).Count | Should -Be 0
    }
    It 'refuses a wrong tenant before any request' {
        $xw.fake.State.account.tenantId = '0c0c0c0c-0000-4000-8000-00000000000c'
        Get-RefusalReason { Remove-FleetIdentity -Client $xw.fake -ValuesPath $xw.values -Clock (New-FakeClock) } | Should -Be 'fleet-tenant-mismatch'
        $xw.fake.Requests.Count | Should -Be 0
    }
}

Describe 'the scripts and lib never sign in or touch a token' {
    It 'no az login, no get-access-token, no Authorization header in ops/fleet-identity PowerShell code' {
        foreach ($f in Get-ChildItem -LiteralPath $Ops -Recurse -Filter '*.ps1') {
            $code = (Get-Content -LiteralPath $f.FullName | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
            $code | Should -Not -Match '(?i)\baz login|get-access-token|Connect-(Mg|Az)|Invoke-RestMethod|Invoke-WebRequest|Bearer ' -Because $f.Name
        }
    }
    It 'both scripts build the live client (the one transport) and nothing else' {
        foreach ($n in 'Invoke-FleetIdentityBootstrap.ps1', 'Remove-FleetIdentity.ps1') {
            (Get-Content -LiteralPath (Join-Path $Ops $n) -Raw) | Should -Match 'New-BootstrapClient'
        }
    }
}

Describe 'the sudo wrapper fleet-az (static: design v2 section 3 with the v3 delta, C1)' {
    BeforeAll {
        $script:WrapperPath = Join-Path $Ops 'fleet-az'
        $script:Wrapper = @(Get-Content -LiteralPath $WrapperPath | ForEach-Object { $_.TrimEnd("`r") })
        $script:Code = @($Wrapper | Where-Object { $_ -notmatch '^\s*#' })
    }
    It 'parses (bash -n)' -Skip:$IsWindows {
        & bash -n $WrapperPath 2>&1 | Out-String | Should -BeNullOrEmpty
        $LASTEXITCODE | Should -Be 0
    }
    It 'is tracked executable, LF only, and starts with bash strict mode' {
        $mode = (& git -C (Get-RepoRoot) ls-files -s -- 'ops/fleet-identity/fleet-az') -split '\s+'
        $mode[0] | Should -Be '100755'
        $Wrapper[0] | Should -Be '#!/usr/bin/env bash'
        $Code | Should -Contain 'set -euo pipefail'
    }
    It 'refuses unless SUDO_USER is the agent user, read from SUDO_USER only' {
        ($Code -match '^\[\[ "\$\{SUDO_USER:-\}" == "\$AGENT_USER" \]\] \|\| refuse').Count | Should -Be 1
        ($Code -match '(?i)--user(?!name)|--as\b|getopts').Count | Should -Be 0
    }
    It 'after the chown hands the dir to the agent, root never chmods, chowns or writes it by path (R1: symlink swap)' {
        $lines = @($Code -split "`n")
        $handover = @(for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^chown -R "\$AGENT_USER:\$AGENT_USER" "\$work_dir"$') { $i } })
        $handover.Count | Should -Be 1
        $after = @($lines[($handover[0] + 1)..($lines.Count - 1)] | Where-Object { $_ -notmatch '^\s*#' })
        @($after | Where-Object { $_ -match '\b(chmod|chown|touch|cp|mv|tee|ln)\b[^\n]*\$work_dir' -or $_ -match '>\s*"?\$work_dir' }).Count | Should -Be 0
    }
    It 'allows exactly az, terraform and pwsh by literal compare, mapped to fixed absolute paths' {
        $Code | Should -Contain "readonly AZ_BIN='/usr/bin/az'"
        $Code | Should -Contain "readonly TF_BIN='/usr/local/bin/terraform'"
        $Code | Should -Contain '    az) tool="$AZ_BIN" ;;'
        $Code | Should -Contain '    terraform) tool="$TF_BIN" ;;'
        $Code | Should -Contain "readonly PWSH_BIN='/usr/bin/pwsh'"
        $Code | Should -Contain '    pwsh) tool="$PWSH_BIN" ;;'
        # NB8: pin the WHOLE case block (between 'case "$requested" in' and 'esac') to its exact 5 lines, so no extra arm
        # of any shape (e.g. 'bash|sh) tool=/bin/bash ;;') can be added without failing here.
        $start = [array]::IndexOf($Code, 'case "$requested" in')
        $end = [array]::IndexOf($Code, 'esac')
        $start | Should -BeGreaterThan 0
        $block = @($Code[($start + 1)..($end - 1)])
        $block | Should -Be @(
            '    az) tool="$AZ_BIN" ;;'
            '    terraform) tool="$TF_BIN" ;;'
            '    pwsh) tool="$PWSH_BIN" ;;'
            '    --whoami) mode=''whoami''; tool="$ID_BIN" ;;'
            '    *) refuse "tool-not-allowed: $(printf ''%q'' "$requested") (only az, terraform, pwsh or --whoami)" ;;'
        )
        ($Code -match '^\s*\*\) refuse "tool-not-allowed').Count | Should -Be 1
    }
    It 'every line that passes "$@" is the one runuser drop line, the call into it, or the agent-side readonly script: root never runs the arguments' {
        $withArgs = @($Code | Where-Object { $_.Contains('"$@"') })
        $withArgs.Count | Should -Be 4
        @($withArgs | Where-Object { $_ -match '^\s*"\$RUNUSER_BIN" -u "\$AGENT_USER" -- "\$ENV_BIN" -i HOME="\$AGENT_HOME" PATH="\$AGENT_PATH" AZURE_CONFIG_DIR="\$dir" CHECKPOINT_DISABLE=1 AZURE_CORE_COLLECT_TELEMETRY=0 POWERSHELL_TELEMETRY_OPTOUT=1 FLEET_AZ="\$AZ_BIN" FLEET_APP_ID="\$APP_ID" FLEET_TENANT_ID="\$TENANT_ID" "\$BASH_BIN" -c "\$script" fleet-az "\$@"$' }).Count | Should -Be 1
        @($withArgs | Where-Object { $_ -match '^\s*drop_to_agent "\$work_dir" "\$AGENT_LOGIN_SCRIPT" "\$tool" "\$@"' }).Count | Should -Be 1
        # the two agent-side scripts are readonly single-quoted strings that end in exec "$@" (argv only, as the agent)
        @($withArgs | Where-Object { $_ -match "^readonly AGENT_(LOGIN|PLAIN)_SCRIPT='set -euo pipefail; .*exec ""\`$@""'$" }).Count | Should -Be 2
        ($Code -match '^\s*(eval|exec|source|\.)\s').Count | Should -Be 0
        ($Code -match '\$\*').Count | Should -Be 0
    }
    It '--whoami runs id -u through the same drop function' {
        $Code | Should -Contain '    --whoami) mode=''whoami''; tool="$ID_BIN" ;;'
        ($Code -match '^\s*drop_to_agent "\$work_dir" ').Count | Should -Be 2   # whoami (plain script) and tool (login script), one function
    }
    It 'the private dir is mktemp -d, 0700, removed by a trap on EXIT, INT, TERM, HUP, QUIT and PIPE (v3 change 2)' {
        ($Code -match '^work_dir="\$\("\$MKTEMP_BIN" -d ').Count | Should -Be 1
        $Code | Should -Contain 'chmod 0700 "$work_dir"'
        $Code | Should -Contain 'trap cleanup EXIT'
        $Code | Should -Contain "trap 'exit 130' INT"
        $Code | Should -Contain "trap 'exit 143' TERM"
        $Code | Should -Contain "trap 'exit 129' HUP"
        $Code | Should -Contain "trap 'exit 131' QUIT"
        $Code | Should -Contain "trap 'exit 141' PIPE"
    }
    It 'root uses the PEM only to sign one assertion and for the C1 key lines; no az runs as root (v3 change 1)' {
        $pem = @($Code | Where-Object { $_.Contains('$PEM_PATH') -and $_ -notmatch '^readonly|^for v in' })
        $pem.Count | Should -Be 2
        @($pem | Where-Object { $_ -match '^\s*assertion="\$\(build_assertion "\$PEM_PATH" ' }).Count | Should -Be 1
        @($pem | Where-Object { $_ -match '^\s*key_lines="\$\("\$AWK_BIN" ' }).Count | Should -Be 1
        ($Code -match '--certificate').Count | Should -Be 0
        # az only ever runs agent-side, as "$FLEET_AZ": "$AZ_BIN" appears only in the tool map and as FLEET_AZ on the drop line
        $drop = '    "$RUNUSER_BIN" -u "$AGENT_USER" -- "$ENV_BIN" -i HOME="$AGENT_HOME" PATH="$AGENT_PATH" AZURE_CONFIG_DIR="$dir" CHECKPOINT_DISABLE=1 AZURE_CORE_COLLECT_TELEMETRY=0 POWERSHELL_TELEMETRY_OPTOUT=1 FLEET_AZ="$AZ_BIN" FLEET_APP_ID="$APP_ID" FLEET_TENANT_ID="$TENANT_ID" "$BASH_BIN" -c "$script" fleet-az "$@"'
        @($Code | Where-Object { $_ -match '"\$AZ_BIN"' -and $_ -ne '    az) tool="$AZ_BIN" ;;' -and $_ -ne $drop }).Count | Should -Be 0   # exact lines only (review note on 805e4ef)
        @($Code | Where-Object { $_ -match '"\$pem"' }).Count | Should -Be 3       # build_assertion: x509 -noout (NB11 parse check), x509 -outform der, dgst -sign
    }
    It 'C1: after the assertion is written and before the chown, scans for PRIVATE KEY and the PEM key lines; a hit or scan error deletes the dir and refuses' {
        $iWrite = [array]::IndexOf($Code, @($Code | Where-Object { $_ -match '^\s*printf ''%s'' "\$assertion" > "\$work_dir/assertion"' })[0])
        $iScan1 = [array]::IndexOf($Code, @($Code | Where-Object { $_ -match "GREP_BIN.*-e 'PRIVATE KEY'" })[0])
        $iScan2 = [array]::IndexOf($Code, @($Code | Where-Object { $_ -match 'GREP_BIN.*-rqsF -f' })[0])
        $iChown = [array]::IndexOf($Code, @($Code | Where-Object { $_ -match '^chown -R "\$AGENT_USER:\$AGENT_USER" "\$work_dir"' })[0])
        $iWrite | Should -BeGreaterThan 0
        $iScan1 | Should -BeGreaterThan $iWrite
        $iScan2 | Should -BeGreaterThan $iScan1
        $iChown | Should -BeGreaterThan $iScan2
        @($Code | Where-Object { $_ -match 'scan_rc" -ne 1 \]\]; then rm -rf -- "\$work_dir"; refuse "c1-key-material' }).Count | Should -Be 2
    }
    It 'builds an RS256 client assertion with x5t#S256 that verifies against the certificate (throwaway key)' -Skip:$IsWindows {
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("fa-" + [guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Path $tmp | Out-Null
        try {
            $k = Join-Path $tmp 'k.pem'; $c = Join-Path $tmp 'c.pem'; $both = Join-Path $tmp 'both.pem'
            & openssl req -x509 -newkey rsa:2048 -nodes -keyout $k -out $c -days 1 -subj '/CN=t' 2>$null
            $LASTEXITCODE | Should -Be 0
            Set-Content -LiteralPath $both -Value ((Get-Content -Raw $k) + (Get-Content -Raw $c)) -NoNewline
            $env:FLEET_AZ_LIB = '1'
            $jwt = (& bash -c 'source "$1"; build_assertion "$2" tenant-x app-y 600 1700000000 jti-z' _ $WrapperPath $both)
            Remove-Item Env:FLEET_AZ_LIB
            $parts = $jwt.Split('.')
            $parts.Count | Should -Be 3
            function FromB64Url([string] $s) { $p = $s.Replace('-', '+').Replace('_', '/'); while ($p.Length % 4) { $p += '=' }; [Convert]::FromBase64String($p) }
            $header = [System.Text.Encoding]::UTF8.GetString((FromB64Url $parts[0])) | ConvertFrom-Json
            $claims = [System.Text.Encoding]::UTF8.GetString((FromB64Url $parts[1])) | ConvertFrom-Json
            $header.alg | Should -BeExactly 'RS256'
            $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($c)
            $x5t = [Convert]::ToBase64String([System.Security.Cryptography.SHA256]::HashData($cert.RawData)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
            $header.'x5t#S256' | Should -BeExactly $x5t
            $claims.aud | Should -BeExactly 'https://login.microsoftonline.com/tenant-x/oauth2/v2.0/token'
            $claims.iss | Should -BeExactly 'app-y'
            $claims.sub | Should -BeExactly 'app-y'
            $claims.jti | Should -BeExactly 'jti-z'
            ($claims.exp - $claims.nbf) | Should -Be 600
            $claims.nbf | Should -Be (1700000000 - 60)   # N4: 60 s of skew allowance
            $claims.iat | Should -Be 1700000000
            $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($cert)
            $rsa.VerifyData([System.Text.Encoding]::ASCII.GetBytes("$($parts[0]).$($parts[1])"), (FromB64Url $parts[2]), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1) | Should -BeTrue
            # twin: one changed claim byte no longer verifies
            $rsa.VerifyData([System.Text.Encoding]::ASCII.GetBytes("$($parts[0]).$($parts[1])x"), (FromB64Url $parts[2]), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1) | Should -BeFalse
        } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'NB11: a PEM with no certificate block is refused by name before signing (x5t not 43 characters)' -Skip:$IsWindows {
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("fa-" + [guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Path $tmp | Out-Null
        try {
            $k = Join-Path $tmp 'k.pem'
            & openssl genrsa -out $k 2048 2>$null
            $LASTEXITCODE | Should -Be 0
            $env:FLEET_AZ_LIB = '1'
            $out = (& bash -c 'source "$1"; build_assertion "$2" t a 600 1700000000 j || echo "rc=$?"' _ $WrapperPath $k 2>&1) -join "`n"
            Remove-Item Env:FLEET_AZ_LIB
            $out | Should -Match 'x5t-unreadable: no certificate could be read'   # the length check alone would pass: sha256 of empty input is also 43 chars
            $out | Should -Match 'rc=1'
        } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'the assertion reaches az only as @<file>, never as a value on a command line (B1: /proc shows argv)' {
        $login = @($Code | Where-Object { $_ -match '^readonly AGENT_LOGIN_SCRIPT=' })
        $login.Count | Should -Be 1
        $login[0] | Should -Match '--federated-token "@\$AZURE_CONFIG_DIR/assertion"'
        $login[0] | Should -Not -Match '\$\(<|\$\(cat'
        $login[0] | Should -Match "^readonly AGENT_LOGIN_SCRIPT='set -euo pipefail; "   # N1: a failed login never reaches exec
        @($Code | Where-Object { $_ -match '\$assertion' -and $_ -notmatch '^\s*(assertion=|\[\[ "\$assertion"|printf ''%s'' "\$assertion" >|unset assertion)' }).Count | Should -Be 0
    }
    It 'library mode needs the variable AND a non-root EUID (B2), and is refused when executed as root' {
        @($Code | Where-Object { $_ -match '^if \[\[ "\$\{FLEET_AZ_LIB:-\}" == "1" && "\$EUID" -ne 0 \]\]; then return 0' }).Count | Should -Be 1
        @($Code | Where-Object { $_.Contains('FLEET_AZ_LIB') }).Count | Should -Be 1
    }
    It 'refuses while an install-time placeholder remains, and names no real user, tenant or app' {
        $Code | Should -Contain "readonly AGENT_USER='@AGENT_USER@'"
        $Code | Should -Contain "readonly TENANT_ID='@TENANT_ID@'"
        $Code | Should -Contain "readonly APP_ID='@APP_ID@'"
        $Code | Should -Contain "readonly PEM_PATH='@PEM_PATH@'"
        ($Code -match 'refuse ''not-installed').Count | Should -Be 1
        ($Code -join "`n") | Should -Not -Match '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    }
}
