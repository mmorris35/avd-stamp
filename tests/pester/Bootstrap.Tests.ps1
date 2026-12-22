# J10: stamp bootstrap end to end on the fakes (stamp.ps1 as a process, lib/identity/Bootstrap.ps1 through the seam), the
# plan-time identity check (check 2) and their twins; check 4's marker-agnostic grep. Kinds: end-to-end on the fakes unless
# marked unit. No tenant, no sign-in, no key store: the fake world's signer stands in for the TPM or software signer.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Product = Get-IdentityProfile -Name product
    $script:Rules = Get-StampData 'bootstrap'
    $script:RgScope = "/subscriptions/44444444-4444-4444-4444-444444444444/resourceGroups/rg-stamp-example"
    function Invoke-Bootstrap { param([Parameter(Mandatory)] $World) Invoke-Stamp -Verb 'bootstrap' -Values $World.values }
    function New-FakeApp { param([string] $Id, [string] $AppId, [object[]] $Keys = @()) [ordered]@{ id = $Id; appId = $AppId; displayName = [string] $script:Rules.display_name; passwordCredentials = @(); keyCredentials = @($Keys) } }
}

Describe 'check 1: stamp bootstrap creates the identity under the operator''s sign-in and reads it back (end-to-end on the fakes)' {
    BeforeAll {
        $script:w = New-TestWorld -Bare
        Set-TestValues -World $script:w -Changes @{ client_id = $null }   # a first bootstrap: the operator has no client_id yet
        $script:r1 = Invoke-Bootstrap -World $script:w
        $script:s1 = Read-FakeState
    }
    It 'exits 0 and creates ONE app registration with the data display name, one certificate credential (this signer''s public certificate) and no password credential' {
        $r1.exit | Should -Be 0 -Because $r1.output
        @($s1.apps).Count | Should -Be 1
        $s1.apps[0].displayName | Should -BeExactly $Rules.display_name
        @($s1.apps[0].passwordCredentials).Count | Should -Be 0
        @($s1.apps[0].keyCredentials).Count | Should -Be 1
        $s1.apps[0].keyCredentials[0].customKeyIdentifier | Should -Be ([string] (Get-FakeSignerPair).Info.Thumbprint)
    }
    It 'creates the service principal and grants EXACTLY the product profile''s Graph application permissions (Device.Read.All among them), every one on Microsoft Graph' {
        @($s1.sps).Count | Should -Be 1
        @($s1.app_role_assignments | ForEach-Object { [string] $_.appRoleId } | Sort-Object) | Should -Be @($Product.Graph | ForEach-Object { [string] $_.id } | Sort-Object)
        @($Product.Graph | Where-Object { $_.name -ceq 'Device.Read.All' }).Count | Should -Be 1
        @($s1.app_role_assignments | Where-Object { $_.resourceId -ne (Get-FakeGraphServicePrincipalId) }).Count | Should -Be 0
    }
    It 'assigns EXACTLY the profile''s Azure roles to the service principal on the resource group; its only other assignment is the state account''s data role (J10b)' {
        $spId = [string] $s1.sps[0].id
        $mine = @($s1.azure_role_assignments | Where-Object { $_.properties.principalId -eq $spId })
        @($mine | Where-Object { $_.properties.scope -eq $RgScope } | ForEach-Object { ([string] $_.properties.roleDefinitionId -split '/')[-1] } | Sort-Object) | Should -Be @($Product.AzureRoles | ForEach-Object { [string] $_.id } | Sort-Object)
        $other = @($mine | Where-Object { $_.properties.scope -ne $RgScope })
        $other.Count | Should -Be 1
        ([string] $other[0].properties.roleDefinitionId -split '/')[-1] | Should -Be ([string] $Rules.state.data_role.id)
        $other[0].properties.scope | Should -Match '/providers/Microsoft\.Storage/storageAccounts/ststampexample$'
    }
    It 'prints the client_id (the app id, the one value the operator copies in) and records the read-back: 0 secrets, 1 certificate, the roles, the objects' {
        $r1.output | Should -Match "client_id: $($s1.apps[0].appId)"
        $rb = Get-LatestReadback $w
        $rb.verb | Should -Be 'bootstrap'
        $rb.result | Should -Be 'ok'
        $rb.tenant_id | Should -Be $script:Typed.tenant
        $rb.counts.identity_secrets | Should -Be 0
        $rb.counts.identity_certificates | Should -Be 1
        $rb.counts.identity_graph_roles | Should -Be @($Product.Graph).Count
        $rb.counts.identity_azure_roles | Should -Be (@($Product.AzureRoles).Count + 1) -Because 'the profile roles on the stamp group plus (J10b) Storage Blob Data Contributor on the state account'
        $rb.counts.bootstrap_writes_sent | Should -Be (1 + 2 + @($Product.Graph).Count + @($Product.AzureRoles).Count + 7 + 3) -Because 'the stamp''s empty resource group (1), the app, the SP, one grant per permission, one PUT per role (the Graph SP read is not a write); J10b: the state group, the account, its blob service, 2 containers, 2 data roles (7); 2 groups and the operator membership (3); J11: the bare world has no Workload ID licence, so the fence adds 0'
        $rb.counts.state_writes_sent | Should -Be 7
        $rb.counts.group_writes_sent | Should -Be 3
        $rb.counts.fence_writes_sent | Should -Be 0
        @($rb.exceptions) | Should -Contain (Get-StampData 'identity-fence').licence.exception
        $r1.output | Should -Match 'workload-identity CA: NOT AVAILABLE \(licence\)'
        $r1.output | Should -Match "operator_user_object_id: $((Read-FakeState).operator_object_id)" 
        @($rb.objects | Where-Object { $_.type -eq 'application' -and $_.id -eq $s1.apps[0].appId -and $_.state -eq 'created' }).Count | Should -Be 1
        @($rb.objects | Where-Object { $_.type -eq 'servicePrincipal' -and $_.state -eq 'created' }).Count | Should -Be 1
    }
    It 'is idempotent: a second run (client_id now in the values file) sends 0 writes, changes nothing and says so' {
        Set-TestValues -World $w -Changes @{ client_id = [string] $s1.apps[0].appId }
        $before = [int] $s1.bootstrap_writes
        $r2 = Invoke-Bootstrap -World $w
        $r2.exit | Should -Be 0 -Because $r2.output
        $r2.output | Should -Match '0 write\(s\) sent \(1 read\(s\) in the identity plan; providers 0, stamp group 0, identity 0, state 0, groups 0, fence 0\), \d+ identity step\(s\) already in place; no change'
        $s2 = Read-FakeState
        [int] $s2.bootstrap_writes | Should -Be $before
        @($s2.apps).Count | Should -Be 1
        @($s2.app_role_assignments).Count | Should -Be @($Product.Graph).Count
        $rb = Get-LatestReadback $w
        $rb.counts.bootstrap_writes_sent | Should -Be 0
        @($rb.objects | Where-Object { $_.type -eq 'application' -and $_.state -eq 'OK' }).Count | Should -Be 1
    }
    It 'completes a partial identity: with one grant gone, a run sends exactly that grant and nothing else' {
        Edit-FakeState { param($s) $s.app_role_assignments = @($s.app_role_assignments | Select-Object -Skip 1) }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        (Get-LatestReadback $w).counts.bootstrap_writes_sent | Should -Be 1
        @((Read-FakeState).app_role_assignments | ForEach-Object { [string] $_.appRoleId } | Sort-Object) | Should -Be @($Product.Graph | ForEach-Object { [string] $_.id } | Sort-Object)
    }
    It 'twin: a values file whose client_id names another app id refuses by name before any write' {
        Set-TestValues -World $w -Changes @{ client_id = '0f0f0f0f-0000-4000-8000-00000000000f' }
        $before = [int] (Read-FakeState).bootstrap_writes
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'bootstrap-client-id-mismatch'
        [int] (Read-FakeState).bootstrap_writes | Should -Be $before
    }
}

Describe 'check 1 twins: refusals before any write (end-to-end on the fakes)' {
    It 'Graph answering for another tenant than the values file: refuses by name, 0 writes, no app and no key made' {
        $w = New-TestWorld -Bare
        Edit-FakeState { param($s) $s.organization.tenant_id = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'tenant-mismatch'
        $s = Read-FakeState
        [int] $s.bootstrap_writes | Should -Be 0
        @($s.apps).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $w.fake 'fake-signer.json') | Should -BeFalse -Because 'the signer key is made only after every check'
    }
    It 'the signed-in account differing from the values file (subscription) refuses by name (wrong-tenant), 0 writes' {
        $w = New-TestWorld -Bare
        Set-TestValues -World $w -Changes @{ subscription_id = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'wrong-tenant'
        [int] (Read-FakeState).bootstrap_writes | Should -Be 0
    }
    It 'two app registrations already carrying the display name refuse by name with 0 writes (never picks one)' {
        $w = New-TestWorld -Bare
        Edit-FakeState { param($s) $s.apps = @((New-FakeApp -Id 'a1' -AppId '0a0a0a0a-0000-4000-8000-000000000001'), (New-FakeApp -Id 'a2' -AppId '0a0a0a0a-0000-4000-8000-000000000002')) }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'bootstrap-app-ambiguous'
        [int] (Read-FakeState).bootstrap_writes | Should -Be 0
    }
    It 'an existing app without this signer''s certificate refuses by name with 0 writes (a second certificate is never added quietly)' {
        $w = New-TestWorld -Bare
        Edit-FakeState { param($s) $s.apps = @((New-FakeApp -Id 'a1' -AppId '0a0a0a0a-0000-4000-8000-000000000001' -Keys @([ordered]@{ customKeyIdentifier = '52ED9B5038A47B9E2E2190715CC238359D4F8F73'; type = 'AsymmetricX509Cert'; usage = 'Verify' }))) }
        Set-TestValues -World $w -Changes @{ client_id = '' }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'bootstrap-certificate-missing'
        [int] (Read-FakeState).bootstrap_writes | Should -Be 0
    }
    It 'a values file without subscription_id refuses by name (values-missing-key) with 0 writes' {
        $w = New-TestWorld -Bare
        Set-TestValues -World $w -Changes @{ subscription_id = $null }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'values-missing-key'
        [int] (Read-FakeState).bootstrap_writes | Should -Be 0
    }
    It 'unit: a profile asking for a ReadWrite row outside the allow list is the existing refusal of the plan builder (lib/identity/IdentityPermissions.ps1)' {
        $data = Get-Content -LiteralPath (Join-Path $RepoRoot 'data' 'identity-permissions.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 16
        $data.graph_application_permissions = @($data.graph_application_permissions) + @(@{ name = 'Mail.ReadWrite.All'; id = '00000000-0000-0000-0000-00000000aaaa'; reason = 'twin'; learn = 'https://learn.microsoft.com/en-us/graph/permissions-reference' })
        $data.profiles.product.graph = @($data.profiles.product.graph) + @('Mail.ReadWrite.All')
        $path = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-j10-perms-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
        $data | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath $path -Encoding utf8
        try {
            $pair = Get-FakeSignerPair
            { New-IdentityBootstrapPlan -DisplayName 'x' -Certificate $pair.Info.Certificate -SubscriptionId '44444444-4444-4444-4444-444444444444' -ResourceGroupName 'rg' -PermissionsPath $path } | Should -Throw '*identity-readwrite-all-not-allowed*'
        } finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'the first live run (2026-12-22): it stopped at the role assignment, because the stamp''s resource group did not exist (end-to-end on the fakes, which now answer as Azure did)' {
    BeforeAll {
        # The state that run left: the app with this machine's certificate, the service principal and the Graph grants of that
        # day's profile; no group of any kind, no state account; a values file with every id blank and no signer_thumbprint.
        $script:w = New-TestWorld -Bare
        Set-TestValues -World $script:w -Changes @{ client_id = ''; stamp_admin_group_id = ''; device_group_id = ''; operator_user_object_id = '' }
        Edit-FakeState { param($s)
            Add-FakeStampIdentity -State $s
            $spId = [string] $s.sps[0].id
            $s.app_role_assignments = @($script:Product.Graph | Where-Object { $_.name -cne 'Organization.Read.All' } | ForEach-Object { [ordered]@{ id = [guid]::NewGuid().ToString(); principalId = $spId; resourceId = (Get-FakeGraphServicePrincipalId); appRoleId = [string] $_.id } })
        }
        $script:before = @(Get-FakeSignerCertificates)
        $script:r1 = Invoke-Bootstrap -World $script:w
        $script:s1 = Read-FakeState
        $script:v1 = Get-Content -LiteralPath $script:w.values -Raw | ConvertFrom-Json -AsHashtable
    }
    It 'a re-run completes it: the same app and the same certificate, no second key made, and the one missing grant added' {
        $r1.exit | Should -Be 0 -Because $r1.output
        @($s1.apps).Count | Should -Be 1
        @($s1.apps[0].keyCredentials).Count | Should -Be 1
        $before.Count | Should -Be 1
        @(Get-FakeSignerCertificates).Count | Should -Be 1 -Because 'every create makes a new key, and the app would not carry it'
        @($s1.app_role_assignments).Count | Should -Be @($Product.Graph).Count
        (Get-LatestReadback $w).counts.bootstrap_writes_sent | Should -Be (1 + 1 + @($Product.AzureRoles).Count + 7 + 3) -Because 'the stamp group, the missing grant, the roles, the state location, the groups; the app, its principal and the other grants stay as they are'
    }
    It 'the stamp''s resource group is created empty, in the values location, with the stamp tag, before the roles on it' {
        $g = @($s1.resource_groups | Where-Object { $_.name -eq 'rg-stamp-example' })
        $g.Count | Should -Be 1
        $g[0].location | Should -Be 'eastus'
        $g[0].tags.stamp | Should -Be 'rg-stamp-example'
        $calls = @($s1.calls)
        $made = [array]::IndexOf($calls, 'PUT resourceGroups rg-stamp-example')
        $made | Should -BeGreaterOrEqual 0
        @($calls | Select-Object -First $made | Where-Object { $_ -like 'PUT roleAssignments*' }).Count | Should -Be 0
        @((Get-LatestReadback $w).objects | Where-Object { $_.type -eq 'stamp-resource-group' -and $_.state -eq 'created' }).Count | Should -Be 1
    }
    It 'nothing was asked, and every id is in the values file: nobody copies one' {
        $r1.output | Should -Not -Match 'Type '
        $v1.client_id | Should -Be ([string] $s1.apps[0].appId)
        $v1.signer_thumbprint | Should -Be ([string] $before[0].Thumbprint)
        $v1.operator_user_object_id | Should -Be ([string] $s1.operator_object_id)
        foreach ($k in 'stamp_admin', 'device') { $name = [string] $Rules.groups[$k].display_name; $v1[[string] $Rules.groups[$k].values_key] | Should -Be ([string] @($s1.groups | Where-Object { $_.displayName -ceq $name })[0].id) }
        $v1.state_storage_account | Should -Be 'ststampexample' -Because 'keys that had a value are untouched'
        (Get-Content -LiteralPath "$($w.values).bak" -Raw | ConvertFrom-Json -AsHashtable).client_id | Should -Be '' -Because 'the file as it was is kept'
    }
    It 'the next run sends 0 writes, makes no key and leaves the values file as it is' {
        $hash = (Get-FileHash -LiteralPath $w.values).Hash
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        (Get-LatestReadback $w).counts.bootstrap_writes_sent | Should -Be 0
        @(Get-FakeSignerCertificates).Count | Should -Be 1
        (Get-FileHash -LiteralPath $w.values).Hash | Should -Be $hash
    }
    It 'twin: an id in the values file that is not the one bootstrap found is left alone and named' {
        Set-TestValues -World $w -Changes @{ device_group_id = '0b0b0b0b-0000-4000-8000-00000000000b' }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0
        $r.output | Should -Match 'WARNING: values file: device_group_id holds another id'
        (Get-Content -LiteralPath $w.values -Raw | ConvertFrom-Json).device_group_id | Should -Be '0b0b0b0b-0000-4000-8000-00000000000b'
    }
    It 'twin: the app exists but its key is not on this machine: refuses by name, 0 writes, no key made' {
        $w2 = New-TestWorld -Bare
        Edit-FakeState { param($s) $s.apps = @((New-FakeApp -Id 'a1' -AppId '0a0a0a0a-0000-4000-8000-000000000001' -Keys @([ordered]@{ customKeyIdentifier = '52ED9B5038A47B9E2E2190715CC238359D4F8F73'; type = 'AsymmetricX509Cert'; usage = 'Verify' }))) }
        Set-TestValues -World $w2 -Changes @{ client_id = '' }
        (Invoke-Bootstrap -World $w2).exit | Should -Be 2
        (Get-LatestReadback $w2).refusal | Should -Be 'bootstrap-certificate-missing'
        [int] (Read-FakeState).bootstrap_writes | Should -Be 0
        @(Get-FakeSignerCertificates).Count | Should -Be 0
    }
}

Describe 'the certificate an app carries is read in the shape Graph writes it (unit)' {
    It '<name>' -ForEach @(
        @{ name = 'the 40 hex characters of Learn''s sample are the thumbprint'; ident = '52ED9B5038A47B9E2E2190715CC238359D4F8F73'; want = @('52ED9B5038A47B9E2E2190715CC238359D4F8F73') },
        @{ name = 'lower case hex reads the same'; ident = '52ed9b5038a47b9e2e2190715cc238359d4f8f73'; want = @('52ED9B5038A47B9E2E2190715CC238359D4F8F73') },
        @{ name = 'base64 of the 20 bytes reads the same'; ident = 'Uu2bUDike54uIZBxXMI4NZ1Pj3M='; want = @('52ED9B5038A47B9E2E2190715CC238359D4F8F73') },
        @{ name = 'twin: an identifier that is no thumbprint is not counted'; ident = 'bXktY3VzdG9tLWlk'; want = @() }
    ) {
        @(Get-KeyCredentialThumbprints -Application ([pscustomobject]@{ keyCredentials = @([pscustomobject]@{ customKeyIdentifier = $ident }) })) | Should -Be $want
    }
}

Describe 'the subscription''s side: the stamp group and the resource providers (end-to-end on the fakes)' {
    BeforeEach { $script:w = New-TestWorld -Bare; Set-TestValues -World $script:w -Changes @{ client_id = '' } }
    It 'twin: a resource group of the stamp''s name without the stamp tag refuses by name with 0 writes (never adopted)' {
        Edit-FakeState { param($s) $s.resource_groups = @([ordered]@{ id = '/subscriptions/44444444-4444-4444-4444-444444444444/resourceGroups/rg-stamp-example'; name = 'rg-stamp-example'; location = 'eastus'; tags = @{ owner = 'someone' } }) }
        (Invoke-Bootstrap -World $w).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'bootstrap-stamp-group-not-ours'
        [int] (Read-FakeState).bootstrap_writes | Should -Be 0
    }
    It 'registers the providers that are off, waits for each, and only then creates the state account' {
        Edit-FakeState { param($s) $s.resource_providers['Microsoft.Storage'] = 'NotRegistered'; $s.resource_providers['Microsoft.DesktopVirtualization'] = 'NotRegistered' }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        $s = Read-FakeState
        @($s.calls | Where-Object { $_ -like 'POST register *' }) | Should -Be @('POST register Microsoft.Storage', 'POST register Microsoft.DesktopVirtualization')
        @($s.resource_providers.Values | Sort-Object -Unique) | Should -Be @('Registered')
        $r.output | Should -Match 'providers 2, stamp group 1'
    }
    It 'unit: every provider modules/avd and bootstrap use is in data' {
        $used = @(Select-String -Path (Join-Path $RepoRoot 'modules' 'avd' 'main.tf') -Pattern '^resource "azurerm_([a-z]+)_' | ForEach-Object { $_.Matches[0].Groups[1].Value } | Sort-Object -Unique)
        $map = @{ resource = $null; virtual = 'Microsoft.Network'; subnet = 'Microsoft.Network'; network = 'Microsoft.Network'; windows = 'Microsoft.Compute'; log = 'Microsoft.OperationalInsights' }
        foreach ($u in $used) { $map.ContainsKey($u) | Should -BeTrue -Because "azurerm_$u* is new here: name its resource provider in data/bootstrap.json" ; if ($map[$u]) { $Rules.resource_providers.namespaces.ContainsKey($map[$u]) | Should -BeTrue } }
        foreach ($ns in 'Microsoft.Storage', 'Microsoft.DesktopVirtualization', 'Microsoft.Compute') { $Rules.resource_providers.namespaces.ContainsKey($ns) | Should -BeTrue }
    }
}

Describe 'the stamp identity holds a permission for every read plan makes (unit)' {
    It 'the licence gate''s permission (data/gates.json licences) is in the product profile, not only in the test one' {
        [string] (Get-StampData 'gates').licences.comment | Should -Match 'application permission Organization\.Read\.All'
        @($Product.Graph | ForEach-Object { $_.name }) | Should -Contain 'Organization.Read.All'
    }
}

Describe 'check 2: stamp plan refuses unless client_id resolves to EXACTLY ONE app carrying the data display name AND the signer''s certificate (end-to-end on the fakes)' {
    BeforeEach { $script:w = New-TestWorld }
    It 'the right single app passes: plan exits 0 and the read-back records the application as OK' {
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'client_id resolves to exactly one app registration'
        @((Get-LatestReadback $w).objects | Where-Object { $_.type -eq 'application' -and $_.id -eq (Get-FakeStampClientId) -and $_.state -eq 'OK' }).Count | Should -Be 1
    }
    It 'twin: two apps with the stamp''s name refuse by name (identity-app-ambiguous), before the gates' {
        Edit-FakeState { param($s) $s.apps = @($s.apps) + @((New-FakeApp -Id 'a2' -AppId '0a0a0a0a-0000-4000-8000-000000000002')) }
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'identity-app-ambiguous'
        (Get-LatestReadback $w).counts.gates_passed | Should -Be 0
    }
    It 'twin: the app without the stamp certificate refuses by name (identity-certificate-missing)' {
        Edit-FakeState { param($s) foreach ($a in $s.apps) { $a.keyCredentials = @() } }
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'identity-certificate-missing'
    }
    It 'twin: the app carrying another certificate refuses by name (identity-certificate-missing)' {
        Edit-FakeState { param($s) foreach ($a in $s.apps) { $a.keyCredentials = @([ordered]@{ customKeyIdentifier = '52ED9B5038A47B9E2E2190715CC238359D4F8F73'; type = 'AsymmetricX509Cert'; usage = 'Verify' }) } }
        (Invoke-Stamp -Verb 'plan' -Values $w.values).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'identity-certificate-missing'
    }
    It 'twin: no app with the stamp''s name refuses by name (identity-app-missing)' {
        Edit-FakeState { param($s) $s.apps = @() }
        (Invoke-Stamp -Verb 'plan' -Values $w.values).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'identity-app-missing'
    }
    It 'twin: a client_id that is not the named app''s id refuses by name (identity-client-id-mismatch)' {
        Set-TestValues -World $w -Changes @{ client_id = '0f0f0f0f-0000-4000-8000-00000000000f' }
        (Invoke-Stamp -Verb 'plan' -Values $w.values).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'identity-client-id-mismatch'
    }
    It 'a values file without client_id refuses by name before any read' {
        Set-TestValues -World $w -Changes @{ client_id = $null }
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match "the values file has no 'client_id'"
    }
}

Describe 'check 4: no placeholder remains in the live tree (unit over the tracked files)' {
    It 'a case-insensitive grep for "not built", "NotBuilt" and "not-built" over lib/, ops/, stamp.ps1 and cycle.ps1 finds 0 lines' {
        $files = @()
        foreach ($d in 'lib', 'ops') { $files += @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot $d) -Recurse -File | ForEach-Object FullName) }
        $files += @($StampScript, (Join-Path $RepoRoot 'cycle.ps1'))
        $hits = @($files | ForEach-Object { Select-String -LiteralPath $_ -Pattern '(?i)not built|notbuilt|not-built' } | ForEach-Object { "$($_.Path):$($_.LineNumber)" })
        $hits | Should -BeNullOrEmpty
        $files.Count | Should -BeGreaterThan 20
    }
    It 'the dispatcher has no exit-69 path and names bootstrap among the verbs it dispatches' {
        $text = Get-Content -LiteralPath $StampScript -Raw
        $text | Should -Not -Match 'exit\s+69'
        $text | Should -Match "'bootstrap' \{"
    }
}
