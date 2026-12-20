# Check 2: the bootstrap plan, offline, against the fake Graph. Bodies: AzureADMyOrg, no password credential, one certificate,
# exactly the data-file permissions, RG-scoped roles.
BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    . (Join-Path $PSScriptRoot 'fakes' 'IdentityGraph.ps1')
    $script:Pair = New-TestSignerPair
    $script:Perms = Get-IdentityPermissions
    $script:Plan = New-IdentityBootstrapPlan -DisplayName 'stamp identity (test)' -Certificate $script:Pair.Info.Certificate -SubscriptionId $script:TestSubscriptionId -ResourceGroupName 'rg-stamp-test'
    $script:Client = New-FakeIdentityClient
    $script:Run = Invoke-IdentityBootstrapPlan -Plan $script:Plan -Client $script:Client
    $script:AppRequest = @($script:Client.Requests | Where-Object { $_.Method -eq 'POST' -and $_.Url -like '*/applications' })
}

Describe 'application request (unit, fake Graph)' {
    It 'creates exactly one application' { $script:AppRequest.Count | Should -Be 1 }
    It 'signInAudience is AzureADMyOrg (single tenant)' { $script:AppRequest[0].Body.signInAudience | Should -BeExactly 'AzureADMyOrg' }
    It 'passwordCredentials is present and empty' {
        $script:AppRequest[0].Body.PSObject.Properties['passwordCredentials'] | Should -Not -BeNullOrEmpty
        @($script:AppRequest[0].Body.passwordCredentials).Count | Should -Be 0
    }
    It 'exactly one certificate credential, AsymmetricX509Cert / Verify, carrying the public certificate only' {
        $keys = @($script:AppRequest[0].Body.keyCredentials)
        $keys.Count | Should -Be 1
        $keys[0].type | Should -Be 'AsymmetricX509Cert'
        $keys[0].usage | Should -Be 'Verify'
        $der = [Convert]::FromBase64String($keys[0].key)
        $public = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($der)
        $public.Thumbprint | Should -Be $script:Pair.Info.Thumbprint
        $public.HasPrivateKey | Should -BeFalse
    }
    It 'requiredResourceAccess holds only the data-file permissions, as application roles, on Microsoft Graph' {
        $rra = @($script:AppRequest[0].Body.requiredResourceAccess)
        $rra.Count | Should -Be 1
        $rra[0].resourceAppId | Should -Be $script:Perms.graph_resource_app_id
        $ids = @($rra[0].resourceAccess | ForEach-Object id) | Sort-Object
        $expected = @($script:Perms.graph_application_permissions | ForEach-Object id) | Sort-Object
        $ids | Should -Be $expected
        foreach ($a in $rra[0].resourceAccess) { $a.type | Should -Be 'Role' }
    }
    It 'turns the app instance property lock on' {
        $script:AppRequest[0].Body.servicePrincipalLockConfiguration.isEnabled | Should -BeTrue
        $script:AppRequest[0].Body.servicePrincipalLockConfiguration.allProperties | Should -BeTrue
    }
    It 'never sends a password or secret anywhere in the plan' {
        foreach ($r in $script:Client.Requests) {
            $r.Url | Should -Not -Match 'addPassword'
            if ($r.BodyJson) { $r.BodyJson | Should -Not -Match '(?i)"(password|secretText|client_secret)"\s*:' }
        }
    }
}

Describe 'service principal, grants and roles (unit, fake Graph)' {
    It 'creates the service principal from the new appId' {
        $sp = @($script:Client.Requests | Where-Object { $_.Method -eq 'POST' -and $_.Url -like '*/servicePrincipals' })
        $sp.Count | Should -Be 1
        $sp[0].Body.appId | Should -Be $script:Client.ApplicationId
    }
    It 'grants one app role per data-file permission to the new principal on the Graph resource, nothing else' {
        $grants = @($script:Client.Requests | Where-Object { $_.Url -like '*/appRoleAssignments' })
        $grants.Count | Should -Be @($script:Perms.graph_application_permissions).Count
        $roleIds = @($grants | ForEach-Object { $_.Body.appRoleId }) | Sort-Object
        $roleIds | Should -Be (@($script:Perms.graph_application_permissions | ForEach-Object id) | Sort-Object)
        foreach ($g in $grants) {
            $g.Url | Should -Be "https://graph.microsoft.com/v1.0/servicePrincipals/$($script:Client.ServicePrincipalId)/appRoleAssignments"
            $g.Body.principalId | Should -Be $script:Client.ServicePrincipalId
            $g.Body.resourceId | Should -Be $script:Client.GraphSpId
        }
    }
    It 'assigns each Azure role on the resource group scope only, to the service principal' {
        $roles = @($script:Client.Requests | Where-Object Method -eq 'PUT')
        $roles.Count | Should -Be @($script:Perms.azure_roles).Count
        foreach ($r in $roles) {
            $r.Url | Should -BeLike "https://management.azure.com/subscriptions/$($script:TestSubscriptionId)/resourceGroups/rg-stamp-test/providers/Microsoft.Authorization/roleAssignments/*api-version=2022-04-01"
            $r.Body.properties.principalId | Should -Be $script:Client.ServicePrincipalId
            $r.Body.properties.principalType | Should -Be 'ServicePrincipal'
            $r.Body.properties.roleDefinitionId | Should -Not -Match '/resourceGroups/'
        }
        $defs = @($roles | ForEach-Object { ($_.Body.properties.roleDefinitionId -split '/')[-1] }) | Sort-Object
        $defs | Should -Be (@($script:Perms.azure_roles | ForEach-Object id) | Sort-Object)
    }
    It 'the RBAC Administrator assignment carries the constraint naming only the three constrained roles' {
        $rbac = @($script:Perms.azure_roles | Where-Object name -eq 'Role Based Access Control Administrator')[0]
        $req = @($script:Client.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Body.properties.roleDefinitionId -like "*/$($rbac.id)" })
        $req.Count | Should -Be 1
        $req[0].Body.properties.conditionVersion | Should -Be '2.0'
        $cond = [string] $req[0].Body.properties.condition
        foreach ($id in $rbac.constrained_role_ids) { $cond | Should -Match ([regex]::Escape($id)) }
        $cond | Should -Match 'roleAssignments/write'
        $cond | Should -Match 'roleAssignments/delete'
        $guids = @([regex]::Matches($cond, '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') | ForEach-Object Value | Sort-Object -Unique)
        $guids | Should -Be (@($rbac.constrained_role_ids) | Sort-Object)
    }
    It 'the Contributor assignment has no condition' {
        $c = @($script:Perms.azure_roles | Where-Object name -eq 'Contributor')[0]
        $req = @($script:Client.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Body.properties.roleDefinitionId -like "*/$($c.id)" })
        $req[0].Body.properties.PSObject.Properties['condition'] | Should -BeNullOrEmpty
    }
    It 'no request leaves a placeholder unresolved and the order is Graph lookup, app, principal, grants, roles' {
        foreach ($r in $script:Client.Requests) { ($r.Url + $r.BodyJson) | Should -Not -Match '\{\{' }
        $script:Client.Requests[0].Method | Should -Be 'GET'
        $script:Client.Requests[1].Url | Should -BeLike '*/applications'
        $script:Client.Requests[2].Url | Should -BeLike '*/servicePrincipals'
    }
    It 'touches only Graph /applications, /servicePrincipals and ARM roleAssignments' {
        foreach ($r in $script:Client.Requests) {
            $r.Url | Should -Match '^https://(graph\.microsoft\.com/v1\.0/(applications|servicePrincipals)|management\.azure\.com/subscriptions/[0-9a-f-]+/resourceGroups/[^/]+/providers/Microsoft\.Authorization/roleAssignments/)'
        }
    }
}

Describe 'plan refusals (unit, twins)' {
    It 'refuses when the permissions data is invalid' {
        $bad = Join-Path ([System.IO.Path]::GetTempPath()) ("idperm-bad-" + [guid]::NewGuid().ToString('N') + '.json')
        $d = Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'data' 'identity-permissions.json') -Raw | ConvertFrom-Json
        $d.graph_application_permissions += [pscustomobject]@{ name = 'Directory.ReadWrite.All'; id = [guid]::NewGuid().ToString(); scope = 'tenant'; reason = 'x'; learn = 'https://learn.microsoft.com/x' }
        $d | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $bad -Encoding utf8
        { New-IdentityBootstrapPlan -DisplayName 'x' -Certificate $script:Pair.Info.Certificate -SubscriptionId $script:TestSubscriptionId -ResourceGroupName 'rg' -PermissionsPath $bad } | Should -Throw '*identity-permission-always-refused*'
    }
    It 'refuses a subscription id that is not a GUID' {
        { New-IdentityBootstrapPlan -DisplayName 'x' -Certificate $script:Pair.Info.Certificate -SubscriptionId 'not-a-guid' -ResourceGroupName 'rg' } | Should -Throw '*subscription-id-shape*'
    }
}
