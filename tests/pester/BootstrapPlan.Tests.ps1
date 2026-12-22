# Check 2: the bootstrap plan, offline, against the fake Graph. Bodies: AzureADMyOrg, no password credential, one certificate,
# exactly the data-file permissions, RG-scoped roles.
BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    . (Join-Path $PSScriptRoot 'fakes' 'IdentityGraph.ps1')
    $script:Pair = New-TestSignerPair
    $script:Perms = Get-IdentityPermissions
    $script:Product = Get-IdentityProfile -Name product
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
        $expected = @($script:Product.Graph | ForEach-Object id) | Sort-Object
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
        $grants.Count | Should -Be @($script:Product.Graph).Count
        $roleIds = @($grants | ForEach-Object { $_.Body.appRoleId }) | Sort-Object
        $roleIds | Should -Be (@($script:Product.Graph | ForEach-Object id) | Sort-Object)
        foreach ($g in $grants) {
            $g.Url | Should -Be "https://graph.microsoft.com/v1.0/servicePrincipals/$($script:Client.ServicePrincipalId)/appRoleAssignments"
            $g.Body.principalId | Should -Be $script:Client.ServicePrincipalId
            $g.Body.resourceId | Should -Be $script:Client.GraphSpId
        }
    }
    It 'assigns each Azure role on the resource group scope only, to the service principal' {
        $roles = @($script:Client.Requests | Where-Object Method -eq 'PUT')
        $roles.Count | Should -Be @($script:Product.AzureRoles).Count
        foreach ($r in $roles) {
            $r.Url | Should -BeLike "https://management.azure.com/subscriptions/$($script:TestSubscriptionId)/resourceGroups/rg-stamp-test/providers/Microsoft.Authorization/roleAssignments/*api-version=2022-04-01"
            $r.Body.properties.principalId | Should -Be $script:Client.ServicePrincipalId
            $r.Body.properties.principalType | Should -Be 'ServicePrincipal'
            $r.Body.properties.roleDefinitionId | Should -Not -Match '/resourceGroups/'
        }
        $defs = @($roles | ForEach-Object { ($_.Body.properties.roleDefinitionId -split '/')[-1] }) | Sort-Object
        $defs | Should -Be (@($script:Product.AzureRoles | ForEach-Object id) | Sort-Object)
    }
    It 'the RBAC Administrator assignment carries the constraint naming only the three constrained roles' {
        $rbac = @($script:Product.AzureRoles | Where-Object name -eq 'Role Based Access Control Administrator')[0]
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
        $c = @($script:Product.AzureRoles | Where-Object name -eq 'Contributor')[0]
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

Describe 'permission profiles in the plan (fleet identity design v2 sections 1 and 2)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'fixtures' 'BootstrapPlan.32d56b0.ps1')
        $script:Frozen = Join-Path $PSScriptRoot 'fixtures' 'identity-permissions.32d56b0.json'
        $script:PlanArgs = @{ DisplayName = 'stamp identity (test)'; Certificate = $script:Pair.Info.Certificate; SubscriptionId = $script:TestSubscriptionId; ResourceGroupName = 'rg-stamp-test' }
    }
    It 'product: the plan is byte for byte the one the 32d56b0 code built from the 32d56b0 data plus exactly two grants (J9 Device.Read.All, the licence gate''s Organization.Read.All), by default and with -Profile product' {
        # The frozen plan is the 32d56b0 product plan; today's plan must equal it once the grants added since are removed, and
        # must carry exactly those: Device.Read.All (the enforce gate reads the VM's device) and Organization.Read.All (plan's
        # licence gate reads /subscribedSkus).
        $added = [ordered]@{ 'Device.Read.All' = '7438b122-aefc-4978-80ed-43db9fcc7715'; 'Organization.Read.All' = '498476ce-e0fe-48b0-b801-37ba7e2685c6' }
        function Remove-AddedGrants {
            param($Plan)
            foreach ($name in $added.Keys) {
                $extra = @($Plan.Steps | Where-Object { $_.Purpose -eq "Grant application permission $name (admin consent as an app role assignment)" })
                $extra.Count | Should -Be 1
                [string] $extra[0].Body.appRoleId | Should -Be $added[$name]
                $extra[0].SaveAs | Should -Be "grant:$name"
                $Plan.Steps = @($Plan.Steps | Where-Object { $_.SaveAs -ne "grant:$name" })
                # The application body lists the same permission under requiredResourceAccess (one Role entry): remove exactly that one.
                $app = @($Plan.Steps | Where-Object { $_.SaveAs -eq 'application' })[0]
                $access = @($app.Body.requiredResourceAccess[0].resourceAccess)
                @($access | Where-Object { [string] $_.id -eq $added[$name] }).Count | Should -Be 1
                $app.Body.requiredResourceAccess[0].resourceAccess = @($access | Where-Object { [string] $_.id -ne $added[$name] })
            }
            return $Plan
        }
        $then = New-IdentityBootstrapPlan32d56b0 @PlanArgs -PermissionsPath $script:Frozen | ConvertTo-Json -Depth 12
        foreach ($id in $added.Values) { $then | Should -Not -Match $id -Because 'the frozen plan predates it' }
        $default = Remove-AddedGrants (New-IdentityBootstrapPlan @PlanArgs) | ConvertTo-Json -Depth 12
        $named = Remove-AddedGrants (New-IdentityBootstrapPlan @PlanArgs -Profile product) | ConvertTo-Json -Depth 12
        $then.Length | Should -BeGreaterThan 1000
        $default | Should -BeExactly $then
        $named | Should -BeExactly $then
    }
    It 'twin: the byte-for-byte check sees a change (fleet-test differs from the frozen product plan)' {
        $then = New-IdentityBootstrapPlan32d56b0 @PlanArgs -PermissionsPath $script:Frozen | ConvertTo-Json -Depth 12
        (New-IdentityBootstrapPlan @PlanArgs -Profile fleet-test | ConvertTo-Json -Depth 12) | Should -Not -BeExactly $then
    }
    It 'refuses an unknown profile by name' {
        { New-IdentityBootstrapPlan @PlanArgs -Profile 'no-such-profile' } | Should -Throw "*identity-profile-unknown*'no-such-profile'*"
    }
    Context 'fleet-test, run against the fake' {
        BeforeAll {
            $script:FleetPlan = New-IdentityBootstrapPlan @PlanArgs -Profile fleet-test
            $script:FleetClient = New-FakeIdentityClient
            $null = Invoke-IdentityBootstrapPlan -Plan $script:FleetPlan -Client $script:FleetClient
            $script:FleetProfile = Get-IdentityProfile -Name fleet-test
            $script:CustomRole = $script:FleetProfile.CustomRoles[0]
        }
        It 'exactly 4 grants, the four read permissions, and requiredResourceAccess names the same four' {
            $grants = @($script:FleetClient.Requests | Where-Object { $_.Url -like '*/appRoleAssignments' })
            $grants.Count | Should -Be 4
            $want = @('Policy.Read.All', 'Group.Read.All', 'Organization.Read.All', 'DeviceManagementConfiguration.Read.All' | ForEach-Object { $n = $_; @($script:Perms.graph_application_permissions | Where-Object name -eq $n)[0].id } | Sort-Object)
            @($grants | ForEach-Object { $_.Body.appRoleId } | Sort-Object) | Should -Be $want
            $app = @($script:FleetClient.Requests | Where-Object { $_.Method -eq 'POST' -and $_.Url -like '*/applications' })[0]
            @($app.Body.requiredResourceAccess[0].resourceAccess | ForEach-Object id | Sort-Object) | Should -Be $want
        }
        It 'exactly 1 resource-group role assignment, Contributor' {
            $rg = @($script:FleetClient.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Url -like '*/resourceGroups/rg-stamp-test/providers/Microsoft.Authorization/roleAssignments/*' })
            $rg.Count | Should -Be 1
            $rg[0].Body.properties.roleDefinitionId | Should -BeLike '*/b24988ac-6180-42a0-ab88-20f7382dd24c'
        }
        It 'exactly 1 custom role definition PUT with the data actions at the subscription, then 1 subscription-scope assignment of it' {
            $defs = @($script:FleetClient.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Url -like '*/providers/Microsoft.Authorization/roleDefinitions/*' })
            $defs.Count | Should -Be 1
            $defs[0].Url | Should -BeExactly "https://management.azure.com/subscriptions/$($script:TestSubscriptionId)/providers/Microsoft.Authorization/roleDefinitions/$($script:CustomRole.id)?api-version=2022-04-01"
            $p = $defs[0].Body.properties
            $p.roleName | Should -BeExactly 'stamp fleet-test reader'
            $p.type | Should -BeExactly 'CustomRole'
            @($p.permissions).Count | Should -Be 1
            @($p.permissions[0].actions | Sort-Object) | Should -Be @($script:CustomRole.actions | Sort-Object)
            @($p.permissions[0].notActions).Count | Should -Be 0
            @($p.assignableScopes) | Should -Be @("/subscriptions/$($script:TestSubscriptionId)")
            $subAssign = @($script:FleetClient.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Url -like "https://management.azure.com/subscriptions/$($script:TestSubscriptionId)/providers/Microsoft.Authorization/roleAssignments/*" })
            $subAssign.Count | Should -Be 1
            $subAssign[0].Body.properties.roleDefinitionId | Should -BeExactly "/subscriptions/$($script:TestSubscriptionId)/providers/Microsoft.Authorization/roleDefinitions/$($script:CustomRole.id)"
            $subAssign[0].Body.properties.principalId | Should -Be $script:FleetClient.ServicePrincipalId
            $order = @($script:FleetClient.Requests | ForEach-Object Url)
            [array]::IndexOf($order, $defs[0].Url) | Should -BeLessThan ([array]::IndexOf($order, $subAssign[0].Url))
        }
        It 'no Role Based Access Control Administrator, no other PUT, and passwordCredentials is the empty array only' {
            @($script:FleetClient.Requests | Where-Object Method -eq 'PUT').Count | Should -Be 3
            @($script:FleetClient.Requests | Where-Object { $_.BodyJson -match 'f58310d9-a9f6-439a-9e8d-f62e7b41a168' }).Count | Should -Be 0
            $app = @($script:FleetClient.Requests | Where-Object { $_.Method -eq 'POST' -and $_.Url -like '*/applications' })[0]
            $app.BodyJson | Should -Match '"passwordCredentials":\[\]'
            foreach ($r in $script:FleetClient.Requests) {
                $r.Url | Should -Not -Match '(?i)addPassword'
                if ($r.BodyJson) { ([regex]::Matches($r.BodyJson, 'passwordCredentials')).Count | Should -BeLessOrEqual 1 }
            }
        }
    }
}

Describe 'a plan with a password credential is refused before any request (twins)' {
    It 'the unmodified plan runs' {
        $plan = New-IdentityBootstrapPlan -DisplayName 'x' -Certificate $script:Pair.Info.Certificate -SubscriptionId $script:TestSubscriptionId -ResourceGroupName 'rg'
        { Assert-IdentityPlanNoPassword -Plan $plan } | Should -Not -Throw
    }
    It 'refuses a non-empty passwordCredentials on the application, and sends nothing' {
        $plan = New-IdentityBootstrapPlan -DisplayName 'x' -Certificate $script:Pair.Info.Certificate -SubscriptionId $script:TestSubscriptionId -ResourceGroupName 'rg'
        $plan.Steps[1].Body.passwordCredentials = @([ordered]@{ displayName = 'sneaky' })
        $client = New-FakeIdentityClient
        { Invoke-IdentityBootstrapPlan -Plan $plan -Client $client } | Should -Throw '*plan-password-credential*'
        $client.Requests.Count | Should -Be 0
    }
    It 'refuses an addPassword step, and sends nothing' {
        $plan = New-IdentityBootstrapPlan -DisplayName 'x' -Certificate $script:Pair.Info.Certificate -SubscriptionId $script:TestSubscriptionId -ResourceGroupName 'rg'
        $plan.Steps += [pscustomobject]@{ Purpose = 'add a secret'; Method = 'POST'; Url = 'https://graph.microsoft.com/v1.0/applications/{{application.id}}/addPassword'; Body = [ordered]@{ passwordCredential = @{ displayName = 'x' } }; SaveAs = 'pw'; Take = $null }
        $client = New-FakeIdentityClient
        { Invoke-IdentityBootstrapPlan -Plan $plan -Client $client } | Should -Throw '*plan-password-credential*'
        $client.Requests.Count | Should -Be 0
    }
}
