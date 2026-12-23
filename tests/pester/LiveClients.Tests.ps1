# J8a: the live REST clients (Graph, OperatorGraph, Storage, Network, Arm) behind lib/Clients.ps1, offline. A scripted
# transport stands in for the wire and answers from tests/pester/fixtures/live-clients/ (synthetic, documentation values
# only); a fixed assertion source stands in for the signer; a scripted az stands in for the operator's CLI sign-in.
# No Azure, Graph or tenant call is made here. Kinds: unit (request shapes), end-to-end through the seam (parsing,
# paging, retry, refusals), contract twin (fake vs live surface).
. (Join-Path $PSScriptRoot 'LiveClientsConstants.ps1')   # discovery: the -ForEach tables below read these

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    . (Join-Path $PSScriptRoot 'LiveClientsConstants.ps1')   # run: the same constants in the run scope
    $script:Fx = Join-Path $PSScriptRoot 'fixtures' 'live-clients'
    function Get-Fixture { param([string] $Name) Get-Content -LiteralPath (Join-Path $script:Fx $Name) -Raw }
    function New-Jwt {
        # A live-shaped (unsigned) JWT built at run time, so no token-shaped literal sits in the tree.
        param([hashtable] $Claims = @{ scp = 'Group.Read.All User.Read'; aud = 'https://graph.microsoft.com' })
        $h = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes('{"alg":"RS256","typ":"JWT"}'))
        $p = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes(($Claims | ConvertTo-Json -Compress)))
        return "$h.$p.$(ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes('signature-' + [guid]::NewGuid().ToString('N'))))"
    }
    . (Join-Path $PSScriptRoot 'fakes' 'OperatorSignInSeams.ps1')   # J12: the fake browser and the sign-in token shapes
    $script:StampToken = New-Jwt -Claims @{ aud = 'https://graph.microsoft.com'; roles = @('Policy.Read.All') }
    # J12: the Azure CLI's Graph token is a USER token with the CLI's fixed scope set (the fixture) and the operator's oid; the
    # operator's own sign-in token (SignInToken, minted per set by the token route) is what the OperatorGraph client sends.
    $script:AzScopes = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures' 'live-clients' 'az-cli-graph-scopes.json') -Raw | ConvertFrom-Json).scopes)
    $script:OperatorToken = New-Jwt -Claims @{ aud = 'https://graph.microsoft.com'; tid = $script:T; oid = '77777777-7777-7777-7777-777777777777'; appid = '04b07795-8ddb-461a-bbee-02f9e1bf7b46'; scp = ($script:AzScopes -join ' ') }
    $script:Assertion = New-Jwt -Claims @{ aud = "https://login.microsoftonline.com/$script:T/oauth2/v2.0/token"; iss = $script:C }
    function Get-Ok { param([string] $Body = '{}', [hashtable] $Headers = @{}) [ordered]@{ status = 200; headers = $Headers; body = $Body } }
    function Get-Status { param([int] $Status, [string] $Body = '', [hashtable] $Headers = @{}) [ordered]@{ status = $Status; headers = $Headers; body = $Body } }
    function New-ScriptedTransport {
        # Routes: an ordered list of @{ match = 'METHOD url-wildcard' ('*' wildcard; '?' literal); reply = <response or scriptblock(n = hit count)> }; the first
        # match answers. Records every request (headers as sent, so the Authorization header is visible to the token tests).
        param([object[]] $Routes)
        $rec = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Routes = $Routes; Sleeps = [System.Collections.Generic.List[int]]::new(); Hits = @{} }
        $rec | Add-Member -MemberType ScriptProperty -Name Transport -Value {
            $self = $this
            { param($Request)
                $copy = @{}; foreach ($k in @($Request.headers.Keys)) { $copy[[string] $k] = [string] $Request.headers[$k] }   # the lib scrubs Authorization after the send
                $timeout = $(if ($Request.Contains('timeout_seconds')) { $Request.timeout_seconds } else { $null })
                $self.Calls.Add([pscustomobject]@{ method = $Request.method; url = $Request.url; headers = $copy; body = $Request.body; content_type = $Request.content_type; timeout_seconds = $timeout })
                $key = "$($Request.method) $($Request.url)"
                foreach ($r in $self.Routes) {
                    if ($key -like ([string] $r.match).Replace('?', '[?]')) {   # '?' in a URL is literal, not the -like wildcard
                        $n = if ($self.Hits.ContainsKey($r.match)) { $self.Hits[$r.match] + 1 } else { 1 }
                        $self.Hits[$r.match] = $n
                        if ($r.reply -is [scriptblock]) { return (& $r.reply $n $Request) }   # J12: a reply may read the request (the token route answers by grant_type)
                        return $r.reply
                    }
                }
                throw "scripted transport: no route for $key"
            }.GetNewClosure()
        }
        $rec | Add-Member -MemberType ScriptProperty -Name Sleeper -Value {
            $self = $this
            { param([int] $Seconds) $self.Sleeps.Add($Seconds) }.GetNewClosure()
        }
        return $rec
    }
    $script:StampTokenReply = Get-Ok ([ordered]@{ token_type = 'Bearer'; expires_in = 3599; access_token = $script:StampToken } | ConvertTo-Json -Compress)
    function New-TokenRoute {
        # One token endpoint: client_credentials answers the stamp token; authorization_code (J12, the operator's own sign-in)
        # answers an access token whose scp is what was asked for, and an id token carrying the nonce the fake browser saw.
        param([Parameter(Mandatory)][hashtable] $Shared)
        $shared = $Shared   # the local the closure carries
        $rules = Get-StampData 'operator-signin'
        $jwt = ${function:New-FakeSignInJwt}
        $ok = ${function:Get-Ok}
        $stamp = $script:StampTokenReply
        $tenant = $script:T
        return @{ match = "POST https://login.microsoftonline.com/$script:T/oauth2/v2.0/token"; reply = {
                param($n, $req)
                $null = $n   # the hit count plays no part here
                if ([string] $req.body -notmatch 'grant_type=authorization_code') { return $stamp }
                $form = @{}; foreach ($pair in (([string] $req.body) -split '&')) { $i = $pair.IndexOf('='); $form[[System.Net.WebUtility]::UrlDecode($pair.Substring(0, $i))] = [System.Net.WebUtility]::UrlDecode($pair.Substring($i + 1)) }
                $asked = @(([string] $form['scope']) -split ' ' | Where-Object { $_ })
                $short = @($asked | ForEach-Object { if ($_.StartsWith([string] $rules.scope_prefix)) { $_.Substring(([string] $rules.scope_prefix).Length) } else { $_ } })
                $shared.access_token = & $jwt -Claims @{ aud = 'https://graph.microsoft.com'; tid = $tenant; oid = '77777777-7777-7777-7777-777777777777'; appid = [string] $form['client_id']; scp = ($short -join ' '); ver = '1.0' }
                $shared.id_token = & $jwt -Claims @{ aud = [string] $form['client_id']; nonce = [string] $shared.nonce; tid = $tenant; oid = '77777777-7777-7777-7777-777777777777' }
                return (& $ok ([ordered]@{ token_type = 'Bearer'; expires_in = 3599; scope = ($asked -join ' '); access_token = $shared.access_token; id_token = $shared.id_token } | ConvertTo-Json -Compress))
            }.GetNewClosure() }
    }
    function New-ScriptedAz {
        param([int] $Exit = 0, [string] $Stdout = (([ordered]@{ accessToken = $script:OperatorToken; expires_on = 4102444800; tokenType = 'Bearer' }) | ConvertTo-Json -Compress), [string] $Stderr = '')
        $rec = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Reply = [pscustomobject]@{ exit = $Exit; stdout = $Stdout; stderr = $Stderr } }
        $rec | Add-Member -MemberType ScriptProperty -Name Invoker -Value {
            $self = $this
            { param([string[]] $Arguments) $self.Calls.Add(@($Arguments)); $self.Reply }.GetNewClosure()
        }
        return $rec
    }
    function New-LiveSet {
        # The live client set through New-StampClients with the fake switch OFF and every seam scripted: the wire, the signer,
        # the az process and (J12) the browser, which answers the loopback listener from another thread. The set declares the
        # break-glass scopes, as stamp.ps1 does before the verb runs; -NoRequest leaves that out.
        param([object[]] $Routes = @(), [hashtable] $Values = $script:LiveValues, $Az = (New-ScriptedAz), $AssertionSource, [switch] $NoRequest)
        $shared = New-FakeSignInShared
        $t = New-ScriptedTransport -Routes (@((New-TokenRoute -Shared $shared)) + @($Routes))
        if (-not $AssertionSource) { $AssertionSource = { $script:Assertion } }
        $saved = $env:STAMP_FAKE_CLIENTS
        try {
            $env:STAMP_FAKE_CLIENTS = $null
            $clients = New-StampClients -Values $Values -Transport $t.Transport -AssertionSource $AssertionSource -AzInvoker $Az.Invoker -Sleeper $t.Sleeper -Browser (New-FakeBrowser -Mode 'valid' -Shared $shared)
        } finally { $env:STAMP_FAKE_CLIENTS = $saved }
        if (-not $NoRequest) { $clients.signin.Request('stamp breakglass', @(Get-OperatorSignInScopes -Verb 'breakglass' -Create)) }
        return [ordered]@{ clients = $clients; transport = $t; az = $Az; shared = $shared }
    }
    function Get-RefusalReason {
        # Runs the block; returns the StampRefusal reason it threw (walking MethodInvocationException wrappers), or 'NO-THROW'.
        param([Parameter(Mandatory)][scriptblock] $Block)
        try { $null = & $Block } catch {
            $ex = $_.Exception
            while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if ($ex -is [StampRefusal]) { return $ex.Reason }
            return "OTHER: $($ex.Message)"
        }
        return 'NO-THROW'
    }
    function Get-ThrownMessage {
        param([Parameter(Mandatory)][scriptblock] $Block)
        try { $null = & $Block } catch { return $_.Exception.ToString() }
        return ''
    }
    function Get-MethodSurface {
        # name -> parameter count, for the ScriptMethods of one client object.
        param($Client)
        $out = [ordered]@{}
        foreach ($m in @($Client.PSObject.Methods | Where-Object { $_.MemberType -eq 'ScriptMethod' } | Sort-Object Name)) {
            $pb = $m.Script.Ast.ParamBlock
            $out[$m.Name] = $(if ($null -eq $pb) { 0 } else { @($pb.Parameters).Count })
        }
        return $out
    }
    function Get-StorageRoutes {
        param([string] $Account = (Get-Fixture 'storage-account.json'))
        @(
            @{ match = "GET $script:A/subscriptions/$script:S/providers/Microsoft.Storage/storageAccounts?api-version=2023-05-01"; reply = (Get-Ok (Get-Fixture 'storage-accounts.json')) },
            @{ match = "GET $script:A$script:StAcct`?api-version=2023-05-01"; reply = (Get-Ok $Account) },
            @{ match = "PATCH $script:A$script:StAcct`?api-version=2023-05-01"; reply = (Get-Ok $Account) }
        )
    }
}

Describe 'check 1: one seam, the fakes are the contract (contract twin)' {
    BeforeAll { $script:w = New-TestWorld; $script:fake = New-FakeClients; $script:live = (New-LiveSet).clients }
    It 'New-StampClients returns kind live and the same client keys as the fakes when the fake switch is off' {
        $live.kind | Should -Be 'live'
        @($live.Keys | Where-Object { $_ -ne 'kind' } | Sort-Object) | Should -Be @($fake.Keys | Sort-Object)
    }
    It 'live <name> exposes exactly the fake''s methods, each with the same parameter count' -ForEach @(
        @{ name = 'graph' }, @{ name = 'operator' }, @{ name = 'storage' }, @{ name = 'network' }, @{ name = 'arm' }, @{ name = 'terraform' }
    ) {
        $f = Get-MethodSurface $fake[$name]; $l = Get-MethodSurface $live[$name]
        @($l.Keys) | Should -Be @($f.Keys)
        foreach ($m in $f.Keys) { $l[$m] | Should -Be $f[$m] -Because "$name.$m takes $($f[$m]) argument(s) in the fake" }
        $live[$name].kind | Should -Be 'live'
        $live[$name].name | Should -Be $fake[$name].name
    }
    It 'no client is built as a placeholder (J8b): New-NotBuiltClient is gone from lib/, stamp.ps1 and cycle.ps1 (count 0; the CI live-seam check asserts the same)' {
        $files = @(Get-ChildItem (Join-Path $RepoRoot 'lib') -Recurse -Filter '*.ps1' | ForEach-Object FullName) + @($StampScript, (Join-Path $RepoRoot 'cycle.ps1'))
        @($files | ForEach-Object { Select-String -LiteralPath $_ -Pattern 'New-NotBuiltClient' -SimpleMatch }).Count | Should -Be 0
        Get-Command New-NotBuiltClient -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
    It 'J10: live <name> exposes exactly the fake''s methods (the bootstrap client and the signer entry)' -ForEach @(
        @{ name = 'bootstrap' }, @{ name = 'signer' }
    ) {
        $f = Get-MethodSurface $fake[$name]; $l = Get-MethodSurface $live[$name]
        @($l.Keys) | Should -Be @($f.Keys)
        foreach ($m in $f.Keys) { $l[$m] | Should -Be $f[$m] -Because "$name.$m takes $($f[$m]) argument(s) in the fake" }
    }
    It 'the operator client has no delete or remove method, live as in the fake' {
        @($live.operator.PSObject.Methods | Where-Object { $_.Name -match '(?i)delete|remove' }).Count | Should -Be 0
    }
    It 'no live client PATCHes a Conditional Access policy: UpdateSingleton refuses any URL not in data/singletons.json' {
        $set = New-LiveSet
        Get-RefusalReason { $set.clients.graph.UpdateSingleton('/identity/conditionalAccess/policies/cccccccc-0000-0000-0000-000000000001', @{ state = 'enabled' }) } | Should -Be 'singleton-unknown'
        @($set.transport.Calls | Where-Object { $_.method -eq 'PATCH' }).Count | Should -Be 0
    }
    It 'a live set built without values shows its surface and refuses by name on the first call that needs a value, before any request' {
        $set = New-LiveSet -Values @{}
        @((Get-MethodSurface $set.clients.arm).Keys) | Should -Be @('ListStampResources')
        Get-RefusalReason { $set.clients.arm.ListStampResources('rg-stamp-example', 'stamp') } | Should -Be 'values-missing-key'
        Get-RefusalReason { $set.clients.graph.ListSubscribedSkus() } | Should -Be 'values-missing-key'
        $set.transport.Calls.Count | Should -Be 0
    }
    It 'every data file the live clients read exists and names its sources' {
        $rules = Get-StampData 'live-clients'
        foreach ($k in 'token', 'operator', 'http', 'graph', 'arm', 'blob', 'egress', 'values_keys') { $rules.ContainsKey($k) | Should -BeTrue -Because "data/live-clients.json needs '$k'" }
        foreach ($name in @($rules.graph.calls.Keys | Where-Object { $_ -ne 'comment' })) { [string] $rules.graph.calls[$name].learn | Should -Match '^https://learn\.microsoft\.com/' }
        foreach ($name in $rules.graph.operator_calls.Keys) { [string] $rules.graph.operator_calls[$name].learn | Should -Match '^https://learn\.microsoft\.com/' }
        foreach ($name in $rules.arm.calls.Keys) { [string] $rules.arm.calls[$name].learn | Should -Match '^https://learn\.microsoft\.com/' }
        foreach ($name in $rules.blob.calls.Keys) { [string] $rules.blob.calls[$name].learn | Should -Match '^https://learn\.microsoft\.com/' }
        foreach ($svc in $rules.egress.services) { [string] $svc.owner | Should -Not -BeNullOrEmpty; [string] $svc.citation | Should -Match '^https://' }
        # Every Graph method the fake exposes has a row in the call table (ListStampObjects is the four listings).
        $fakeGraph = @((Get-MethodSurface (New-FakeClients).graph).Keys)
        foreach ($m in $fakeGraph) { $rules.graph.calls.ContainsKey($m) | Should -BeTrue -Because "graph.calls needs $m" }
        $fakeOp = @((Get-MethodSurface (New-FakeClients).operator).Keys)
        foreach ($m in $fakeOp) { $rules.graph.operator_calls.ContainsKey($m) | Should -BeTrue -Because "graph.operator_calls needs $m" }
    }
}

Describe 'check 6: request shapes, one builder per client (unit)' {
    It 'Graph: <name> builds <method> <url>' -ForEach @(
        @{ name = 'GetOrganization'; arguments = @{}; method = 'GET'; url = "$G/organization" },
        @{ name = 'GetSingleton'; arguments = @{ url = '/policies/identitySecurityDefaultsEnforcementPolicy' }; method = 'GET'; url = "$G/policies/identitySecurityDefaultsEnforcementPolicy" },
        @{ name = 'UpdateSingleton'; arguments = @{ url = '/policies/identitySecurityDefaultsEnforcementPolicy'; body = @{ isEnabled = $false } }; method = 'PATCH'; url = "$G/policies/identitySecurityDefaultsEnforcementPolicy"; body = '{"isEnabled":false}' },
        @{ name = 'FindGroupByDisplayName'; arguments = @{ name = "Emergency Access" }; method = 'GET'; url = "$G/groups?`$filter=displayName%20eq%20'Emergency%20Access'" },
        @{ name = 'FindGroupByDisplayName'; arguments = @{ name = "O'Brien's" }; method = 'GET'; url = "$G/groups?`$filter=displayName%20eq%20'O%27%27Brien%27%27s'" },
        @{ name = 'GetGroup'; arguments = @{ id = '22222222-2222-2222-2222-222222222222' }; method = 'GET'; url = "$G/groups/22222222-2222-2222-2222-222222222222" },
        @{ name = 'ListGroupMembers'; arguments = @{ id = '22222222-2222-2222-2222-222222222222' }; method = 'GET'; url = "$G/groups/22222222-2222-2222-2222-222222222222/members" },
        @{ name = 'ListSubscribedSkus'; arguments = @{}; method = 'GET'; url = "$G/subscribedSkus" },
        @{ name = 'ListSignIns'; arguments = @{ userId = '77777777-7777-7777-7777-777777777777'; fromUtc = [datetime]::new(2026, 12, 18, 12, 0, 0, [System.DateTimeKind]::Utc); toUtc = [datetime]::new(2026, 12, 21, 12, 0, 0, [System.DateTimeKind]::Utc); headers = @{ Prefer = 'include-unknown-enum-members' } }; method = 'GET'; url = "$G/auditLogs/signIns?`$filter=userId%20eq%20'77777777-7777-7777-7777-777777777777'%20and%20createdDateTime%20ge%202026-12-18T12:00:00Z%20and%20createdDateTime%20le%202026-12-21T12:00:00Z"; headers = @{ Prefer = 'include-unknown-enum-members' } },
        @{ name = 'ListConditionalAccessPolicies'; arguments = @{}; method = 'GET'; url = "$G/identity/conditionalAccess/policies" },
        @{ name = 'ListNamedLocations'; arguments = @{}; method = 'GET'; url = "$G/identity/conditionalAccess/namedLocations" },
        @{ name = 'ListAuthenticationStrengthPolicies'; arguments = @{}; method = 'GET'; url = "$G/policies/authenticationStrengthPolicies" },
        @{ name = 'ListCompliancePolicies'; arguments = @{}; method = 'GET'; url = "$GB/deviceManagement/deviceCompliancePolicies" },
        @{ name = 'ListCompliancePolicies'; arguments = @{ id = 'aaaaaaaa-1111-1111-1111-111111111111' }; sub = 'assignments'; method = 'GET'; url = "$GB/deviceManagement/deviceCompliancePolicies/aaaaaaaa-1111-1111-1111-111111111111/assignments" },
        @{ name = 'ListConfigurationPolicies'; arguments = @{}; method = 'GET'; url = "$GB/deviceManagement/configurationPolicies" },
        @{ name = 'ListConfigurationPolicies'; arguments = @{ id = 'bbbbbbbb-2222-2222-2222-000000000001' }; sub = 'settings'; method = 'GET'; url = "$GB/deviceManagement/configurationPolicies/bbbbbbbb-2222-2222-2222-000000000001/settings" },
        @{ name = 'ListConfigurationPolicies'; arguments = @{ id = 'bbbbbbbb-2222-2222-2222-000000000001' }; sub = 'assignments'; method = 'GET'; url = "$GB/deviceManagement/configurationPolicies/bbbbbbbb-2222-2222-2222-000000000001/assignments" },
        @{ name = 'AssignCompliancePolicy'; arguments = @{ id = 'aaaaaaaa-1111-1111-1111-111111111111'; body = @{ assignments = @(@{ target = [ordered]@{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = '33333333-3333-3333-3333-333333333333' } }) } }; method = 'POST'; url = "$GB/deviceManagement/deviceCompliancePolicies/aaaaaaaa-1111-1111-1111-111111111111/assign"; body = '{"assignments":[{"target":{"@odata.type":"#microsoft.graph.groupAssignmentTarget","groupId":"33333333-3333-3333-3333-333333333333"}}]}' },
        @{ name = 'AssignConfigurationPolicy'; arguments = @{ id = 'bbbbbbbb-2222-2222-2222-000000000001'; body = @{ assignments = @() } }; method = 'POST'; url = "$GB/deviceManagement/configurationPolicies/bbbbbbbb-2222-2222-2222-000000000001/assign"; body = '{"assignments":[]}' }
    ) {
        $r = if ($PSBoundParameters.ContainsKey('sub') -or $null -ne (Get-Variable -Name sub -ValueOnly -ErrorAction SilentlyContinue)) { New-GraphClientRequest -Name $name -Arguments $arguments -Sub $sub } else { New-GraphClientRequest -Name $name -Arguments $arguments }
        $r.method | Should -Be $method
        $r.url | Should -Be $url
        $r.resource | Should -Be 'graph'
        if ($null -ne (Get-Variable -Name body -ValueOnly -ErrorAction SilentlyContinue)) { $r.body | Should -Be $body } else { $r.body | Should -BeNullOrEmpty }
        $expectedHeaders = Get-Variable -Name headers -ValueOnly -ErrorAction SilentlyContinue
        if ($null -ne $expectedHeaders) { foreach ($k in $expectedHeaders.Keys) { $r.headers[$k] | Should -Be $expectedHeaders[$k] } } else { @($r.headers.Keys).Count | Should -Be 0 }
        @($r.headers.Keys | Where-Object { $_ -ieq 'Authorization' }).Count | Should -Be 0
    }
    It 'Graph: a non-GUID id and an unknown call name are refused before any URL is built' {
        Get-RefusalReason { New-GraphClientRequest -Name 'GetGroup' -Arguments @{ id = 'not-a-guid/../x' } } | Should -Be 'graph-id-shape'
        Get-RefusalReason { New-GraphClientRequest -Name 'DeletePolicy' } | Should -Be 'graph-call-unknown'
        Get-RefusalReason { New-GraphClientRequest -Name 'ListCompliancePolicies' -Arguments @{ id = 'aaaaaaaa-1111-1111-1111-111111111111' } -Sub 'nope' } | Should -Be 'graph-call-unknown'
    }
    It 'OperatorGraph: <name> builds <method> <url>' -ForEach @(
        @{ name = 'GetDefaultDomain'; arguments = @{}; method = 'GET'; url = "$G/organization" },
        @{ name = 'GetMyObjectId'; arguments = @{}; method = 'GET'; url = "$G/me?`$select=id" },
        @{ name = 'FindGroupByDisplayName'; arguments = @{ name = 'Emergency Access' }; method = 'GET'; url = "$G/groups?`$filter=displayName%20eq%20'Emergency%20Access'" },
        @{ name = 'ListGroupMembers'; arguments = @{ id = '12121212-1212-1212-1212-121212121212' }; method = 'GET'; url = "$G/groups/12121212-1212-1212-1212-121212121212/members" },
        @{ name = 'CreateGroup'; arguments = @{ body = [ordered]@{ displayName = 'Emergency Access'; mailEnabled = $false; mailNickname = 'emergencyaccess'; securityEnabled = $true } }; method = 'POST'; url = "$G/groups"; body = '{"displayName":"Emergency Access","mailEnabled":false,"mailNickname":"emergencyaccess","securityEnabled":true}' },
        @{ name = 'CreateUser'; arguments = @{ body = [ordered]@{ accountEnabled = $true; displayName = 'Emergency Access 3'; mailNickname = 'emergency-access-3'; userPrincipalName = 'emergency-access-3@example.onmicrosoft.com'; passwordProfile = [ordered]@{ forceChangePasswordNextSignIn = $false; password = 'example-only-not-a-real-value' } } }; method = 'POST'; url = "$G/users"; body = '{"accountEnabled":true,"displayName":"Emergency Access 3","mailNickname":"emergency-access-3","userPrincipalName":"emergency-access-3@example.onmicrosoft.com","passwordProfile":{"forceChangePasswordNextSignIn":false,"password":"example-only-not-a-real-value"}}' },
        @{ name = 'AddGroupMember'; arguments = @{ groupId = '12121212-1212-1212-1212-121212121212'; userId = '66666666-6666-6666-6666-666666666663' }; method = 'POST'; url = "$G/groups/12121212-1212-1212-1212-121212121212/members/`$ref"; body = '{"@odata.id":"https://graph.microsoft.com/v1.0/directoryObjects/66666666-6666-6666-6666-666666666663"}' },
        @{ name = 'ListUserAuthenticationMethods'; arguments = @{ id = '66666666-6666-6666-6666-666666666661' }; method = 'GET'; url = "$G/users/66666666-6666-6666-6666-666666666661/authentication/methods" },
        @{ name = 'AssignDirectoryRole'; arguments = @{ body = [ordered]@{ '@odata.type' = '#microsoft.graph.unifiedRoleAssignment'; principalId = '66666666-6666-6666-6666-666666666663'; roleDefinitionId = '62e90394-69f5-4237-9190-012177145e10'; directoryScopeId = '/' } }; method = 'POST'; url = "$G/roleManagement/directory/roleAssignments"; body = '{"@odata.type":"#microsoft.graph.unifiedRoleAssignment","principalId":"66666666-6666-6666-6666-666666666663","roleDefinitionId":"62e90394-69f5-4237-9190-012177145e10","directoryScopeId":"/"}' },
        @{ name = 'ListRoleAssignmentScheduleInstances'; arguments = @{ id = '66666666-6666-6666-6666-666666666661' }; method = 'GET'; url = "$G/roleManagement/directory/roleAssignmentScheduleInstances?`$filter=principalId%20eq%20'66666666-6666-6666-6666-666666666661'" },
        @{ name = 'ListRoleEligibility'; arguments = @{ id = '66666666-6666-6666-6666-666666666661' }; method = 'GET'; url = "$G/roleManagement/directory/roleEligibilitySchedules?`$filter=principalId%20eq%20'66666666-6666-6666-6666-666666666661'" }
    ) {
        $r = New-OperatorGraphRequest -Name $name -Arguments $arguments
        $r.method | Should -Be $method
        $r.url | Should -Be $url
        if ($null -ne (Get-Variable -Name body -ValueOnly -ErrorAction SilentlyContinue)) { $r.body | Should -Be $body } else { $r.body | Should -BeNullOrEmpty }
        @($r.headers.Keys | Where-Object { $_ -ieq 'Authorization' }).Count | Should -Be 0
    }
    It 'OperatorGraph: GetScopes builds no request at all (the scp claim) and no DELETE can be built' {
        Get-RefusalReason { New-OperatorGraphRequest -Name 'GetScopes' } | Should -Be 'graph-call-unknown'
        Get-RefusalReason { New-OperatorGraphRequest -Name 'DeleteUser' -Arguments @{ id = '66666666-6666-6666-6666-666666666661' } } | Should -Be 'graph-call-unknown'
    }
    It 'Arm: <name> builds <method> <url>' -ForEach @(
        @{ name = 'ListStampResources'; arguments = @{ resourceGroup = 'rg-stamp-example'; tagKey = 'stamp' }; method = 'GET'; url = "$A/subscriptions/$S/resourceGroups/rg-stamp-example/resources?`$filter=tagName%20eq%20'stamp'&api-version=2021-04-01" }
    ) {
        $r = New-ArmClientRequest -Name $name -Values $LiveValues -Arguments $arguments
        $r.method | Should -Be $method
        $r.url | Should -Be $url
        $r.resource | Should -Be 'arm'
    }
    It 'Arm: a resource group or tag with path characters is refused before the URL is built' {
        Get-RefusalReason { New-ArmClientRequest -Name 'ListStampResources' -Values $LiveValues -Arguments @{ resourceGroup = 'rg/../x'; tagKey = 'stamp' } } | Should -Be 'arm-name-shape'
        Get-RefusalReason { New-ArmClientRequest -Name 'ListStampResources' -Values $LiveValues -Arguments @{ resourceGroup = 'rg'; tagKey = "stamp' or tagName eq 'x" } } | Should -Be 'arm-name-shape'
    }
    It 'Storage: <name> builds <method> <url> with the data headers' -ForEach @(
        @{ name = 'ListAccounts'; arguments = @{ subscriptionId = $S }; method = 'GET'; url = "$A/subscriptions/$S/providers/Microsoft.Storage/storageAccounts?api-version=2023-05-01"; resource = 'arm' },
        @{ name = 'GetAccount'; arguments = @{ accountId = $StAcct }; method = 'GET'; url = "$A$StAcct`?api-version=2023-05-01"; resource = 'arm' },
        @{ name = 'UpdateAccount'; arguments = @{ accountId = $StAcct; body = @{ properties = @{ publicNetworkAccess = 'Enabled' } } }; method = 'PATCH'; url = "$A$StAcct`?api-version=2023-05-01"; resource = 'arm'; body = '{"properties":{"publicNetworkAccess":"Enabled"}}' },
        @{ name = 'ProbeBlob'; arguments = @{ account = 'ststampexample' }; method = 'GET'; url = 'https://ststampexample.blob.core.windows.net/?comp=list'; resource = 'storage'; headers = @{ 'x-ms-version' = '2025-01-05'; 'x-ms-date' = 'Mon, 21 Dec 2026 12:00:00 GMT' } },
        @{ name = 'PutBlobIfAbsent'; arguments = @{ account = 'ststampexample'; container = 'prior'; name = 'securityDefaults.json'; content = '{"a":1}' }; method = 'PUT'; url = 'https://ststampexample.blob.core.windows.net/prior/securityDefaults.json'; resource = 'storage'; body = '{"a":1}'; headers = @{ 'x-ms-version' = '2025-01-05'; 'x-ms-blob-type' = 'BlockBlob'; 'If-None-Match' = '*' } },
        @{ name = 'GetBlob'; arguments = @{ account = 'ststampexample'; container = 'prior'; name = 'securityDefaults.json' }; method = 'GET'; url = 'https://ststampexample.blob.core.windows.net/prior/securityDefaults.json'; resource = 'storage'; headers = @{ 'x-ms-version' = '2025-01-05' } }
    ) {
        $r = New-StorageClientRequest -Name $name -Arguments $arguments -Now ([datetime]::new(2026, 12, 21, 12, 0, 0, [System.DateTimeKind]::Utc))
        $r.method | Should -Be $method
        $r.url | Should -Be $url
        $r.resource | Should -Be $resource
        if ($null -ne (Get-Variable -Name body -ValueOnly -ErrorAction SilentlyContinue)) { $r.body | Should -Be $body }
        $expectedHeaders = Get-Variable -Name headers -ValueOnly -ErrorAction SilentlyContinue
        if ($null -ne $expectedHeaders) { foreach ($k in $expectedHeaders.Keys) { $r.headers[$k] | Should -Be $expectedHeaders[$k] } }
        @($r.headers.Keys | Where-Object { $_ -ieq 'Authorization' }).Count | Should -Be 0
    }
    It 'Storage: an account name or blob segment with path characters is refused' {
        Get-RefusalReason { New-StorageClientRequest -Name 'GetBlob' -Arguments @{ account = 'ST-Bad'; container = 'prior'; name = 'x' } } | Should -Be 'storage-account-name'
        Get-RefusalReason { New-StorageClientRequest -Name 'GetBlob' -Arguments @{ account = 'ststampexample'; container = 'prior/../other'; name = 'x' } } | Should -Be 'blob-name-shape'
        Get-RefusalReason { New-StorageClientRequest -Name 'GetBlob' -Arguments @{ account = 'ststampexample'; container = 'prior'; name = 'a?b' } } | Should -Be 'blob-name-shape'
    }
    It 'Network: one anonymous GET per data service, https only, no token' {
        $services = @((Get-StampData 'live-clients').egress.services)
        $services.Count | Should -BeGreaterOrEqual 2
        foreach ($svc in $services) {
            $r = New-NetworkClientRequest -Service $svc
            $r.method | Should -Be 'GET'
            $r.url | Should -Be ([string] $svc.url)
            $r.url | Should -Match '^https://'
            @($r.headers.Keys | Where-Object { $_ -ieq 'Authorization' }).Count | Should -Be 0
        }
        Get-RefusalReason { New-NetworkClientRequest -Service @{ name = 'plain'; url = 'http://example.invalid/ip' } } | Should -Be 'egress-data'
    }
    It 'Network (review N2): every egress request carries data egress.timeout_seconds; a Graph request carries no timeout of its own' {
        $rules = Get-StampData 'live-clients'
        [int] $rules.egress.timeout_seconds | Should -BeGreaterThan 0
        foreach ($svc in @($rules.egress.services)) { (New-NetworkClientRequest -Service $svc).timeout_seconds | Should -Be ([int] $rules.egress.timeout_seconds) }
        (New-LiveRequest -Method 'GET' -Url "$G/me" -Resource 'graph' -What 'x').Contains('timeout_seconds') | Should -BeFalse
    }
    It 'twin (review N2): data without a usable egress.timeout_seconds is refused by name (egress-data) before any request' {
        $saved = $script:LiveClientRules
        try {
            foreach ($bad in @($null, 0, -1, 'soon')) {
                $rules = Get-StampData 'live-clients'
                if ($null -eq $bad) { $rules.egress.Remove('timeout_seconds') } else { $rules.egress.timeout_seconds = $bad }
                $script:LiveClientRules = $rules
                Get-RefusalReason { New-NetworkClientRequest -Service $rules.egress.services[0] } | Should -Be 'egress-data' -Because "timeout_seconds = '$bad'"
            }
        } finally { $script:LiveClientRules = $saved }
    }
    It 'review B1: a next link is the same authority only when its parsed scheme, host and port equal the first page''s: <link> -> <same>' -ForEach @(
        @{ link = 'https://graph.microsoft.com/v1.0/subscribedSkus?$skiptoken=page2'; same = $true },
        @{ link = 'https://GRAPH.Microsoft.com:443/v1.0/subscribedSkus?$skiptoken=page2'; same = $true },
        @{ link = 'https://graph.microsoft.com.example.net/v1.0/subscribedSkus'; same = $false },
        @{ link = 'https://graph.microsoft.com.example.net:443/v1.0/subscribedSkus'; same = $false },
        @{ link = 'http://graph.microsoft.com/v1.0/subscribedSkus'; same = $false },
        @{ link = 'https://graph.microsoft.com:8443/v1.0/subscribedSkus'; same = $false },
        @{ link = 'https://graph.microsoft.com@example.net/v1.0/subscribedSkus'; same = $false },
        @{ link = 'https://example.net/?u=https://graph.microsoft.com/'; same = $false },
        @{ link = '/v1.0/subscribedSkus?$skiptoken=page2'; same = $false },
        @{ link = 'graph.microsoft.com/v1.0/subscribedSkus'; same = $false },
        @{ link = ''; same = $false }
    ) {
        Test-LiveSameAuthority -Url "$G/subscribedSkus" -Link $link | Should -Be $same
    }
    It 'no builder can set Authorization: the transport owns the token' {
        Get-RefusalReason { New-LiveRequest -Method 'GET' -Url 'https://graph.microsoft.com/v1.0/me' -Headers @{ Authorization = 'x' } -Resource 'graph' -What 'x' } | Should -Be 'request-header'
    }
}

Describe 'check 2: auth from the design (end-to-end through the seam, scripted wire)' {
    BeforeAll { $script:w = New-TestWorld }
    It 'the stamp identity signs in with client_credentials and the signer''s client assertion, one token per resource, cached' {
        $set = New-LiveSet -Routes @(
            @{ match = "GET $G/subscribedSkus"; reply = (Get-Ok (Get-Fixture 'subscribedSkus-page2.json')) },
            @{ match = "GET $G/organization"; reply = (Get-Ok (Get-Fixture 'organization.json')) },
            @{ match = "GET $A/subscriptions/$S/resourceGroups/*"; reply = (Get-Ok (Get-Fixture 'resources-page2.json')) }
        )
        $null = $set.clients.graph.ListSubscribedSkus(); $null = $set.clients.graph.GetOrganization(); $null = $set.clients.arm.ListStampResources('rg-stamp-example', 'stamp')
        $tokenCalls = @($set.transport.Calls | Where-Object { $_.url -like 'https://login.microsoftonline.com/*' })
        $tokenCalls.Count | Should -Be 2 -Because 'one token for Graph and one for ARM, the Graph one reused'
        $tokenCalls[0].url | Should -Be "https://login.microsoftonline.com/$T/oauth2/v2.0/token"
        $tokenCalls[0].method | Should -Be 'POST'
        $tokenCalls[0].content_type | Should -Be 'application/x-www-form-urlencoded'
        $form = @{}
        foreach ($pair in ($tokenCalls[0].body -split '&')) { $kv = $pair -split '=', 2; $form[$kv[0]] = [uri]::UnescapeDataString($kv[1]) }
        $form['grant_type'] | Should -Be 'client_credentials'
        $form['client_id'] | Should -Be $C
        $form['scope'] | Should -Be 'https://graph.microsoft.com/.default'
        $form['client_assertion_type'] | Should -Be 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        $form['client_assertion'] | Should -Be $Assertion
        @($tokenCalls[0].headers.Keys | Where-Object { $_ -ieq 'Authorization' }).Count | Should -Be 0
        $armForm = @{}; foreach ($pair in ($tokenCalls[1].body -split '&')) { $kv = $pair -split '=', 2; $armForm[$kv[0]] = [uri]::UnescapeDataString($kv[1]) }
        $armForm['scope'] | Should -Be 'https://management.azure.com/.default'
        # The token reaches the wire in the Authorization header on every resource call and nowhere else.
        foreach ($c in @($set.transport.Calls | Where-Object { $_.url -notlike 'https://login.microsoftonline.com/*' })) { $c.headers['Authorization'] | Should -Be ('Bearer ' + $StampToken) }
    }
    It 'the default assertion source is the profile''s signer through signers/Signer.ps1 (software, test-only key): a real PS256 assertion with the tenant token endpoint as aud' {
        # Pester is on the call stack, so the software signer's test-in-memory key is allowed (Signers.Tests.ps1 covers the gate).
        $signer = Select-Signer -ProfileName 'personal-research' -Name 'software'
        $info = Get-SignerInfo -Signer $signer -Options @{ KeySource = 'test-in-memory'; ClientId = $C }
        $source = New-StampAssertionSource -Values $LiveValues
        # Point the source at the in-memory key the way a Windows install points it at the store: the signer object is the same.
        $jwt = New-Assertion -Signer $signer -SignerInfo $info -ClientId $C -Audience (Get-AssertionAudience -TenantId $T)
        $check = Test-ClientAssertion -Jwt $jwt -Certificate $info.Certificate -ClientId $C -Audience "https://login.microsoftonline.com/$T/oauth2/v2.0/token"
        $check.Valid | Should -BeTrue -Because ($check.Reasons -join '; ')
        $source.PSObject.Methods['Mint'] | Should -Not -BeNullOrEmpty
        # Without a Windows certificate store, the default source refuses by name and nothing is sent: a named refusal, not a wrong token.
        if (-not $IsWindows) {
            $set = New-LiveSet -AssertionSource $source -Routes @(@{ match = "GET $G/subscribedSkus"; reply = (Get-Ok (Get-Fixture 'subscribedSkus-page2.json')) })
            $msg = Get-ThrownMessage { $set.clients.graph.ListSubscribedSkus() }
            $msg | Should -Match 'software-signer-needs-windows'
            $set.transport.Calls.Count | Should -Be 0
        }
    }
    It 'a profile whose data does not allow the signer is refused before any request (data/profiles.json allowed_signers)' {
        $values = $LiveValues.Clone(); $values['profile'] = 'customer-enclave'; $values['signer'] = 'software'
        $set = New-LiveSet -Values $values -AssertionSource (New-StampAssertionSource -Values $values) -Routes @(@{ match = "GET $G/subscribedSkus"; reply = (Get-Ok (Get-Fixture 'subscribedSkus-page2.json')) })
        Get-ThrownMessage { $set.clients.graph.ListSubscribedSkus() } | Should -Match 'signer-not-allowed'
        $set.transport.Calls.Count | Should -Be 0
    }
    It 'a refused token request is a named refusal carrying the error code, never the assertion' {
        $t = New-ScriptedTransport -Routes @(@{ match = "POST https://login.microsoftonline.com/$T/oauth2/v2.0/token"; reply = (Get-Status 401 (Get-Fixture 'token-error-401.json')) })
        $saved = $env:STAMP_FAKE_CLIENTS
        try { $env:STAMP_FAKE_CLIENTS = $null; $c = New-StampClients -Values $LiveValues -Transport $t.Transport -AssertionSource { $script:Assertion } -Sleeper $t.Sleeper } finally { $env:STAMP_FAKE_CLIENTS = $saved }
        Get-RefusalReason { $c.graph.ListSubscribedSkus() } | Should -Be 'token-request-failed'
        $msg = Get-ThrownMessage { $c.graph.ListSubscribedSkus() }
        $msg | Should -Match 'invalid_client'
        $msg | Should -Match 'AADSTS700027' -Because 'invalid_client alone does not say what is wrong'
        $msg | Should -Not -Match ([regex]::Escape($Assertion))
    }
    It 'the token endpoint''s text is one bounded line, and anything shaped like a token is cut out of it' {
        $t = Get-TokenErrorText -Response @{ status = 401; body = (@{ error = 'invalid_client'; error_description = "AADSTS1: a`r`nTrace ID: x $Assertion " + ('y' * 2000) } | ConvertTo-Json) }
        $t | Should -Match '^invalid_client: AADSTS1: a Trace ID: x <cut> y+$'
        $t.Length | Should -Be 900
        Get-TokenErrorText -Response @{ status = 502; body = '<html>' } | Should -Be 'HTTP 502, no readable error'
    }
    It 'after a refusal the self-check says whether the assertion verifies against the signer''s certificate and how far the clock is off' {
        $signer = Get-Signer software; $info = Get-SignerInfo -Signer $signer -Options @{ KeySource = 'test-in-memory'; ClientId = $C }
        $jwt = New-Assertion -Signer $signer -SignerInfo $info -ClientId $C -Audience (Get-AssertionAudience -TenantId $T)
        $r = @{ status = 401; headers = @{ Date = [datetimeoffset]::UtcNow.AddMinutes(-20).ToString('r') }; body = '' }
        $lines = @(Get-AssertionSelfCheck -Assertion $jwt -AssertionSource ([pscustomobject]@{ Info = $info }) -Response $r -ClientId $C -TenantId $T)
        $lines[0] | Should -Match "$($info.Thumbprint).*PS256.*verifies on this machine: True"
        $lines[1] | Should -Match 'clock is (1199|120[0-3]) s ahead'
        $other = Get-SignerInfo -Signer $signer -Options @{ KeySource = 'test-in-memory'; ClientId = $C }
        @(Get-AssertionSelfCheck -Assertion $jwt -AssertionSource ([pscustomobject]@{ Info = $other }) -Response $r -ClientId $C -TenantId $T)[0] | Should -Match 'verifies on this machine: False'
        ($lines -join ' ') | Should -Not -Match 'eyJ'
    }
    It 'after a refusal the self-check says first when the certificate becomes valid (Microsoft calls that expired too)' {
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=later', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $later = $req.CreateSelfSigned([datetimeoffset]::UtcNow.AddHours(3), [datetimeoffset]::UtcNow.AddDays(30))
        $signer = Get-Signer software; $info = Get-SignerInfo -Signer $signer -Options @{ KeySource = 'test-in-memory'; ClientId = $C }
        $jwt = New-Assertion -Signer $signer -SignerInfo $info -ClientId $C -Audience (Get-AssertionAudience -TenantId $T)
        $lines = @(Get-AssertionSelfCheck -Assertion $jwt -AssertionSource ([pscustomobject]@{ Info = [pscustomobject]@{ Certificate = $later; Thumbprint = $later.Thumbprint } }) -Response @{ status = 401; headers = @{}; body = '' } -ClientId $C -TenantId $T)
        $lines[0] | Should -Match "$($later.Thumbprint) is not valid until "
    }
    It 'J12: the operator client signs in through the operator''s OWN browser sign-in: az is asked once for its Graph token (the same arguments as before, for the oid), the scp of the sign-in token is GetScopes, one browser, one code-for-token POST on the one transport, never an az login' {
        $set = New-LiveSet -Routes @(@{ match = "GET $G/me?`$select=id"; reply = (Get-Ok (Get-Fixture 'me.json')) })
        $asked = @(Get-OperatorSignInScopes -Verb 'breakglass' -Create)
        @($set.clients.operator.GetScopes()) | Should -Be @($asked + @('openid', 'profile'))
        $set.clients.operator.GetMyObjectId() | Should -Be '77777777-7777-7777-7777-777777777777'
        $set.az.Calls.Count | Should -Be 1 -Because 'one CLI token read (who is signed in), cached for the run'
        @($set.az.Calls[0]) | Should -Be @('account', 'get-access-token', '--resource-type', 'ms-graph', '--output', 'json')
        @($set.az.Calls | Where-Object { @($_) -contains 'login' }).Count | Should -Be 0
        $set.shared.opened | Should -BeTrue
        $set.clients.signin.Count() | Should -Be 1
        $me = @($set.transport.Calls | Where-Object { $_.url -like "$G/me*" })
        $me.Count | Should -Be 1
        $me[0].headers['Authorization'] | Should -Be ('Bearer ' + $set.shared.access_token) -Because 'the sign-in token, never the CLI token'
        $me[0].headers['Authorization'] | Should -Not -Be ('Bearer ' + $OperatorToken)
        $redeem = @($set.transport.Calls | Where-Object { $_.url -like 'https://login.microsoftonline.com/*' -and $_.body -match 'grant_type=authorization_code' })
        $redeem.Count | Should -Be 1 -Because 'the code-for-token POST goes through the same transport as the stamp''s own token request'
        $set.clients.signin.Identity().oid | Should -Be '77777777-7777-7777-7777-777777777777'
    }
    It 'twin: no az sign-in is a named refusal BEFORE any browser opens, and the operator sign-in is never used for ARM or blob' {
        $set = New-LiveSet -Az (New-ScriptedAz -Exit 1 -Stderr "ERROR: Please run 'az login' to setup account.")
        Get-RefusalReason { $set.clients.operator.GetScopes() } | Should -Be 'operator-not-signed-in'
        $set.shared.opened | Should -BeFalse
        Get-RefusalReason { $set.clients.operator.Transport.TokenProvider.Get('arm') } | Should -Be 'token-resource'
        Get-RefusalReason { $set.clients.operator.Transport.TokenProvider.Get('graph') } | Should -Be 'token-resource'
    }
    It 'twin (J12): a verb that declared no scopes gets signin-scopes-undeclared and no browser' {
        $set = New-LiveSet -NoRequest
        Get-RefusalReason { $set.clients.operator.GetScopes() } | Should -Be 'signin-scopes-undeclared'
        $set.shared.opened | Should -BeFalse
    }
    It 'tokens never reach the log, a thrown message, the request records (minus the header) or disk: the J7 bundle patterns stay at 0 hits with live-shaped tokens' {
        $w = New-TestWorld
        Start-StampLogCapture
        $set = New-LiveSet -Routes @(
            @{ match = "GET $G/subscribedSkus"; reply = { param($n) if ($n -eq 1) { Get-Status 429 (Get-Fixture 'graph-error-429.json') @{ 'Retry-After' = '2' } } else { Get-Ok (Get-Fixture 'subscribedSkus-page2.json') } } },
            @{ match = "GET $G/organization"; reply = (Get-Status 403 (Get-Fixture 'graph-error-403.json')) },
            @{ match = "GET $G/me?`$select=id"; reply = (Get-Ok (Get-Fixture 'me.json')) }
        )
        $null = $set.clients.graph.ListSubscribedSkus()
        $thrown = Get-ThrownMessage { $set.clients.graph.GetOrganization() }
        $null = $set.clients.operator.GetScopes(); $null = $set.clients.operator.GetMyObjectId()
        $logText = (@(Get-StampLogLines) -join "`n")
        $logText | Should -Match 'waiting 2 s' -Because 'the throttle wait is logged'
        $records = @($set.transport.Calls | ForEach-Object { $h = @{}; foreach ($k in $_.headers.Keys) { if ($k -ne 'Authorization') { $h[$k] = $_.headers[$k] } }; [ordered]@{ method = $_.method; url = $_.url; headers = $h; body = $(if ($_.url -like 'https://login.microsoftonline.com/*') { '(token form omitted: carries the assertion by design)' } else { $_.body }) } } | ConvertTo-Json -Depth 8)
        $texts = @($logText, $thrown, ($records -join "`n"))
        foreach ($secret in @($StampToken, $OperatorToken, $Assertion, $set.shared.access_token, $set.shared.id_token, $set.shared.code)) { $secret | Should -Not -BeNullOrEmpty; foreach ($t in $texts) { $t | Should -Not -Match ([regex]::Escape($secret)) } }
        foreach ($pattern in @((Get-StampData 'gates').bundle.forbidden_patterns)) { foreach ($t in $texts) { @([regex]::Matches($t, $pattern)).Count | Should -Be 0 -Because "bundle pattern $pattern must not match" } }
        # Nothing was written under the test world or the repo by the clients.
        # fake-signer.json is the fake world's own key (tests/pester/fakes/Clients.ps1 Get-FakeSignerPair, J10), written with the fake state; not a token.
        @(Get-ChildItem -LiteralPath $w.root -Recurse -File | Where-Object { $_.Name -ne 'fake-state.json' -and $_.Name -ne 'freshness.json' -and $_.Name -ne 'values.json' -and $_.Name -ne 'fake-signer.json' }).Count | Should -Be 0
        (git -C $RepoRoot status --porcelain -- lib data | Where-Object { $_ -match '\.(token|jwt|cache)' }) | Should -BeNullOrEmpty
    }
}

Describe 'checks 3 and 4: Graph, Arm and Storage responses from fixtures, paging to the end, Retry-After (end-to-end, scripted wire)' {
    BeforeAll { $script:w = New-TestWorld }
    It 'GetOrganization maps /organization to tenant_id and default_domain, the shape lib/Confirm.ps1 reads' {
        $set = New-LiveSet -Routes @(@{ match = "GET $G/organization"; reply = (Get-Ok (Get-Fixture 'organization.json')) })
        $org = $set.clients.graph.GetOrganization()
        $org.tenant_id | Should -Be $T
        $org.default_domain | Should -Be 'example.onmicrosoft.com'
        $set2 = New-LiveSet -Routes @(@{ match = "GET $G/organization"; reply = (Get-Ok (Get-Fixture 'organization-no-default.json')) })
        Get-RefusalReason { $set2.clients.graph.GetOrganization() } | Should -Be 'graph-organization-invalid'
    }
    It 'a listing follows @odata.nextLink to the end and returns every row (2 pages, 3 SKUs), the second request being the link itself' {
        $set = New-LiveSet -Routes @(
            @{ match = "GET $G/subscribedSkus"; reply = (Get-Ok (Get-Fixture 'subscribedSkus-page1.json')) },
            @{ match = "GET $G/subscribedSkus?`$skiptoken=page2"; reply = (Get-Ok (Get-Fixture 'subscribedSkus-page2.json')) }
        )
        $skus = @($set.clients.graph.ListSubscribedSkus())
        $skus.Count | Should -Be 3
        @($skus | ForEach-Object { $_.skuPartNumber }) | Should -Be @('EXAMPLE_E5', 'EXAMPLE_E3', 'EXAMPLE_F1')
        $gets = @($set.transport.Calls | Where-Object { $_.method -eq 'GET' })
        $gets.Count | Should -Be 2
        $gets[1].url | Should -Be "$G/subscribedSkus?`$skiptoken=page2"
    }
    It 'twin: more pages than the data cap is the named refusal paging-cap, never a partial list; a next link to another host is refused' {
        $cap = [int] (Get-StampData 'live-clients').http.paging.max_pages
        $set = New-LiveSet -Routes @(@{ match = "GET $G/subscribedSkus*"; reply = { param($n) Get-Ok ('{"@odata.nextLink":"' + $G + '/subscribedSkus?$skiptoken=' + $n + '","value":[{"skuId":"' + $n + '"}]}') } })
        Get-RefusalReason { $set.clients.graph.ListSubscribedSkus() } | Should -Be 'paging-cap'
        @($set.transport.Calls | Where-Object { $_.method -eq 'GET' }).Count | Should -Be $cap
        $set2 = New-LiveSet -Routes @(@{ match = "GET $G/subscribedSkus"; reply = (Get-Ok '{"@odata.nextLink":"https://example.invalid/next","value":[]}') })
        Get-RefusalReason { $set2.clients.graph.ListSubscribedSkus() } | Should -Be 'paging-link'
    }
    It 'twin (review B1): a next link on a look-alike host (<link>) is refused paging-link, and the token never reaches it' -ForEach @(
        @{ link = 'https://graph.microsoft.com.example.net/v1.0/subscribedSkus?$skiptoken=page2' },
        @{ link = 'http://graph.microsoft.com/v1.0/subscribedSkus?$skiptoken=page2' },
        @{ link = 'https://graph.microsoft.com:8443/v1.0/subscribedSkus?$skiptoken=page2' },
        @{ link = 'https://graph.microsoft.com@example.net/v1.0/subscribedSkus?$skiptoken=page2' }
    ) {
        $set = New-LiveSet -Routes @(
            @{ match = "GET $G/subscribedSkus"; reply = (Get-Ok ('{"@odata.nextLink":' + ($link | ConvertTo-Json) + ',"value":[{"skuId":"1"}]}')) },
            @{ match = "GET $link"; reply = (Get-Ok '{"value":[{"skuId":"2"}]}') }
        )
        Get-RefusalReason { $set.clients.graph.ListSubscribedSkus() } | Should -Be 'paging-link'
        $gets = @($set.transport.Calls | Where-Object { $_.method -eq 'GET' })
        $gets.Count | Should -Be 1 -Because 'the link was refused before any request to it'
        $gets[0].url | Should -Be "$G/subscribedSkus"
    }
    It 'the real next link passes the same check: the first page''s scheme, host and port (2 pages followed)' {
        $set = New-LiveSet -Routes @(
            @{ match = "GET $G/subscribedSkus"; reply = (Get-Ok (Get-Fixture 'subscribedSkus-page1.json')) },
            @{ match = "GET $G/subscribedSkus?`$skiptoken=page2"; reply = (Get-Ok (Get-Fixture 'subscribedSkus-page2.json')) }
        )
        @($set.clients.graph.ListSubscribedSkus()).Count | Should -Be 3
        @($set.transport.Calls | Where-Object { $_.method -eq 'GET' }).Count | Should -Be 2
    }
    It 'twin: a page without a value collection is a refusal, not an empty list' {
        $set = New-LiveSet -Routes @(@{ match = "GET $G/subscribedSkus"; reply = (Get-Ok '{"unexpected":true}') })
        Get-RefusalReason { $set.clients.graph.ListSubscribedSkus() } | Should -Be 'response-shape'
        $set3 = New-LiveSet -Routes @(@{ match = "GET $G/subscribedSkus"; reply = (Get-Ok '{"value":[]}') })
        @($set3.clients.graph.ListSubscribedSkus()).Count | Should -Be 0 -Because 'an empty value collection is a real empty list'
    }
    It '429 and 503 are retried after Retry-After (seconds or a date), up to the data attempts; above the data wait cap or past the attempts it refuses by name' {
        $rules = (Get-StampData 'live-clients').http.retry
        $set = New-LiveSet -Routes @(@{ match = "GET $G/subscribedSkus"; reply = { param($n) switch ($n) { 1 { Get-Status 429 (Get-Fixture 'graph-error-429.json') @{ 'Retry-After' = '3' } } 2 { Get-Status 503 '' @{} } 3 { Get-Status 429 '' @{ 'Retry-After' = ([datetime]::UtcNow.AddSeconds(7)).ToString('R') } } default { Get-Ok (Get-Fixture 'subscribedSkus-page2.json') } } } })
        @($set.clients.graph.ListSubscribedSkus()).Count | Should -Be 1
        $set.transport.Sleeps.Count | Should -Be 3
        $set.transport.Sleeps[0] | Should -Be 3
        $set.transport.Sleeps[1] | Should -Be ([int] $rules.default_wait_seconds)
        $set.transport.Sleeps[2] | Should -BeIn @(6, 7, 8)
        $set2 = New-LiveSet -Routes @(@{ match = "GET $G/subscribedSkus"; reply = (Get-Status 429 '' @{ 'Retry-After' = [string] ([int] $rules.max_wait_seconds + 1) }) })
        Get-RefusalReason { $set2.clients.graph.ListSubscribedSkus() } | Should -Be 'throttled'
        $set2.transport.Sleeps.Count | Should -Be 0
        $set3 = New-LiveSet -Routes @(@{ match = "GET $G/subscribedSkus"; reply = (Get-Status 429 '' @{ 'Retry-After' = '1' }) })
        Get-RefusalReason { $set3.clients.graph.ListSubscribedSkus() } | Should -Be 'throttled'
        @($set3.transport.Calls | Where-Object { $_.method -eq 'GET' }).Count | Should -Be ([int] $rules.max_attempts)
        $set4 = New-LiveSet -Routes @(@{ match = "GET $G/subscribedSkus"; reply = (Get-Status 500 '{"error":{"code":"InternalServerError","message":"x"}}') })
        Get-RefusalReason { $set4.clients.graph.ListSubscribedSkus() } | Should -Be 'http-500' -Because 'only the data status codes are retried'
        $set4.transport.Sleeps.Count | Should -Be 0
    }
    It 'ListSignIns sends the caller''s Prefer header (data/gates.json) and returns the rows' {
        $set = New-LiveSet -Routes @(@{ match = "GET $G/auditLogs/signIns?*"; reply = (Get-Ok (Get-Fixture 'signins.json')) })
        $rows = @($set.clients.graph.ListSignIns('77777777-7777-7777-7777-777777777777', [datetime]::new(2026, 12, 18, 0, 0, 0, [System.DateTimeKind]::Utc), [datetime]::new(2026, 12, 21, 0, 0, 0, [System.DateTimeKind]::Utc), (Get-PreferHeaders)))
        $rows.Count | Should -Be 1
        @($rows[0].appliedConditionalAccessPolicies)[0].result | Should -Be 'reportOnlySuccess'
        $get = @($set.transport.Calls | Where-Object { $_.url -like "$G/auditLogs/*" })[0]
        $get.headers['Prefer'] | Should -Be 'include-unknown-enum-members'
    }
    It 'ListStampObjects is the four listings filtered to the stamp''s names (the prefix, and the strength''s own name), typed as the fakes type them' {
        @((Get-Fixture 'auth-strengths.json' | ConvertFrom-Json).value)[0].displayName | Should -BeExactly (Get-StampData 'auth-strength').display_name -Because 'a fixture named otherwise hid that a leftover strength was never listed'
        $set = New-LiveSet -Routes @(
            @{ match = "GET $G/identity/conditionalAccess/policies"; reply = (Get-Ok (Get-Fixture 'ca-policies.json')) },
            @{ match = "GET $G/policies/authenticationStrengthPolicies"; reply = (Get-Ok (Get-Fixture 'auth-strengths.json')) },
            @{ match = "GET $GB/deviceManagement/deviceCompliancePolicies"; reply = (Get-Ok (Get-Fixture 'compliance-policies.json')) },
            @{ match = "GET $GB/deviceManagement/deviceCompliancePolicies/*/assignments"; reply = (Get-Ok (Get-Fixture 'compliance-assignments.json')) },
            @{ match = "GET $GB/deviceManagement/configurationPolicies"; reply = (Get-Ok (Get-Fixture 'configuration-policies.json')) },
            @{ match = "GET $GB/deviceManagement/configurationPolicies/*/settings"; reply = (Get-Ok (Get-Fixture 'configuration-settings.json')) },
            @{ match = "GET $GB/deviceManagement/configurationPolicies/*/assignments"; reply = (Get-Ok (Get-Fixture 'configuration-assignments.json')) }
        )
        $objects = @($set.clients.graph.ListStampObjects())
        @($objects | ForEach-Object { "$($_.type):$($_.id)" } | Sort-Object) | Should -Be @('authenticationStrengthPolicy:dddddddd-0000-0000-0000-000000000001', 'conditionalAccessPolicy:cccccccc-0000-0000-0000-000000000001', 'configurationPolicy:bbbbbbbb-2222-2222-2222-000000000001', 'deviceCompliancePolicy:aaaaaaaa-1111-1111-1111-111111111111')
        # The Intune rows carry assignments (and settings) from the documented sub-collections, as lib/Readback.ps1 reads them.
        $compliance = @($set.clients.graph.ListCompliancePolicies())
        $compliance.Count | Should -Be 1
        @($compliance[0].assignments).Count | Should -Be 1
        (Get-ReadbackField -Object @($compliance[0].assignments)[0].target -Name 'groupId') | Should -Be '33333333-3333-3333-3333-333333333333'
        $catalog = @($set.clients.graph.ListConfigurationPolicies())
        $catalog.Count | Should -Be 2
        @($catalog[0].settings)[0].settingInstance.settingDefinitionId | Should -Match 'devicelock'
        @($catalog[0].assignments).Count | Should -Be 0
        @($set.transport.Calls | Where-Object { $_.url -like "$GB/deviceManagement/configurationPolicies/*/settings" }).Count | Should -Be 4 -Because 'two policies, two ListConfigurationPolicies calls'
    }
    It 'Arm: ListStampResources pages nextLink to the end' {
        $set = New-LiveSet -Routes @(
            @{ match = "GET $A/subscriptions/$S/resourceGroups/rg-stamp-example/resources?`$filter=tagName%20eq%20'stamp'&api-version=2021-04-01"; reply = (Get-Ok (Get-Fixture 'resources-page1.json')) },
            @{ match = "GET $A/subscriptions/$S/resourceGroups/rg-stamp-example/resources?`$skiptoken=page2&api-version=2021-04-01"; reply = (Get-Ok (Get-Fixture 'resources-page2.json')) }
        )
        $resources = @($set.clients.arm.ListStampResources('rg-stamp-example', 'stamp'))
        $resources.Count | Should -Be 2
        @($resources | ForEach-Object { $_.type }) | Should -Be @('Microsoft.DesktopVirtualization/hostPools', 'Microsoft.Compute/virtualMachines')
    }
    It 'Storage: rules and public access come from the account''s ARM properties; Add and Remove PATCH the whole networkAcls with only ipRules changed; the account id is resolved once' {
        $set = New-LiveSet -Routes (Get-StorageRoutes)
        @($set.clients.storage.ListIpRules('ststampexample') | ForEach-Object { $_.value }) | Should -Be @('198.51.100.7')
        $set.clients.storage.GetPublicNetworkAccess('ststampexample') | Should -Be 'Disabled'
        $set.clients.storage.AddIpRule('ststampexample', '203.0.113.10')
        $set.clients.storage.RemoveIpRule('ststampexample', '198.51.100.7')
        $set.clients.storage.SetPublicNetworkAccess('ststampexample', 'Enabled')
        $patches = @($set.transport.Calls | Where-Object { $_.method -eq 'PATCH' })
        $patches.Count | Should -Be 3
        $add = $patches[0].body | ConvertFrom-Json -AsHashtable
        $add.properties.networkAcls.defaultAction | Should -Be 'Deny'
        $add.properties.networkAcls.bypass | Should -Be 'AzureServices'
        @($add.properties.networkAcls.ipRules | ForEach-Object { "$($_.value)/$($_.action)" }) | Should -Be @('198.51.100.7/Allow', '203.0.113.10/Allow')
        $add.properties.networkAcls.ContainsKey('virtualNetworkRules') | Should -BeTrue
        $remove = $patches[1].body | ConvertFrom-Json -AsHashtable
        @($remove.properties.networkAcls.ipRules).Count | Should -Be 0
        $pna = $patches[2].body | ConvertFrom-Json -AsHashtable
        $pna.properties.publicNetworkAccess | Should -Be 'Enabled'
        $pna.properties.ContainsKey('networkAcls') | Should -BeFalse
        @($set.transport.Calls | Where-Object { $_.url -like '*/providers/Microsoft.Storage/storageAccounts[?]*' }).Count | Should -Be 1 -Because 'the account id is resolved once per run'
        # The stamp identity holds a blob data role on the account and nothing else (data/bootstrap.json state.data_role), so every
        # read and change of its settings carries the OPERATOR's token, and the stamp identity never asks for an ARM one here.
        foreach ($c in @($set.transport.Calls | Where-Object { $_.url -like "$A/*" })) { $c.headers['Authorization'] | Should -Be ('Bearer ' + $OperatorToken) }
        @($set.transport.Calls | Where-Object { $_.url -like 'https://login.microsoftonline.com/*' }).Count | Should -Be 0
        Get-RefusalReason { $set.clients.storage.SetPublicNetworkAccess('ststampexample', 'SecuredByPerimeter') } | Should -Be 'public-network-access-value'
        Get-RefusalReason { $set.clients.storage.AddIpRule('ststampexample', '2001:db8::1') } | Should -Be 'ip-rule-address'
    }
    It 'Storage: the probe reports the blob endpoint''s answer (200 admitted, 403 AuthorizationFailure); GetBlob 404 is null; PutBlobIfAbsent 201 passes and 409 BlobAlreadyExists refuses' {
        $blob = 'https://ststampexample.blob.core.windows.net'
        $set = New-LiveSet -Routes @(
            @{ match = "GET $blob/?comp=list"; reply = { param($n) if ($n -eq 1) { Get-Status 403 (Get-Fixture 'blob-error-403.xml') } else { Get-Ok '<?xml version="1.0"?><EnumerationResults><Containers/></EnumerationResults>' } } },
            @{ match = "GET $blob/prior/securityDefaults.json"; reply = { param($n) if ($n -eq 1) { Get-Status 404 (Get-Fixture 'blob-error-404.xml') } else { Get-Ok '{"object_id":"securityDefaults"}' } } },
            @{ match = "PUT $blob/prior/securityDefaults.json"; reply = { param($n) if ($n -eq 1) { Get-Status 201 '' } else { Get-Status 409 (Get-Fixture 'blob-error-409.xml') } } }
        )
        $p1 = $set.clients.storage.ProbeBlob('ststampexample', '203.0.113.10'); $p1.status | Should -Be 403; $p1.code | Should -Match 'AuthorizationFailure'
        $p2 = $set.clients.storage.ProbeBlob('ststampexample', '203.0.113.10'); $p2.status | Should -Be 200
        $set.clients.storage.GetBlob('ststampexample', 'prior', 'securityDefaults.json') | Should -BeNullOrEmpty
        $set.clients.storage.PutBlobIfAbsent('ststampexample', 'prior', 'securityDefaults.json', '{"object_id":"securityDefaults"}')
        $set.clients.storage.GetBlob('ststampexample', 'prior', 'securityDefaults.json') | Should -Be '{"object_id":"securityDefaults"}'
        Get-RefusalReason { $set.clients.storage.PutBlobIfAbsent('ststampexample', 'prior', 'securityDefaults.json', '{}') } | Should -Be 'conflict'
        Get-ThrownMessage { $set.clients.storage.PutBlobIfAbsent('ststampexample', 'prior', 'securityDefaults.json', '{}') } | Should -Match 'BlobAlreadyExists'
        $put = @($set.transport.Calls | Where-Object { $_.method -eq 'PUT' })[0]
        $put.headers['If-None-Match'] | Should -Be '*'
        $put.headers['x-ms-blob-type'] | Should -Be 'BlockBlob'
        $put.headers['Authorization'] | Should -Be ('Bearer ' + $StampToken)
        @($set.transport.Calls | Where-Object { $_.url -like 'https://login.microsoftonline.com/*' }).Count | Should -Be 1 -Because 'blob calls use the storage resource token only'
        $form = @{}; foreach ($pair in (@($set.transport.Calls | Where-Object { $_.url -like 'https://login.microsoftonline.com/*' })[0].body -split '&')) { $kv = $pair -split '=', 2; $form[$kv[0]] = [uri]::UnescapeDataString($kv[1]) }
        $form['scope'] | Should -Be 'https://storage.azure.com/.default'
    }
    It 'twin: an unknown state account (0 matches) or two matches refuses by name before any rule is written' {
        $set = New-LiveSet -Routes (Get-StorageRoutes)
        Get-RefusalReason { $set.clients.storage.ListIpRules('stmissing') } | Should -Be 'storage-account-not-found'
        @($set.transport.Calls | Where-Object { $_.method -eq 'PATCH' }).Count | Should -Be 0
    }
    It 'OperatorGraph: create group, create user, add member (204), assign role, list methods and schedules, from fixtures' {
        $set = New-LiveSet -Routes @(
            @{ match = "POST $G/groups"; reply = (Get-Status 201 (Get-Fixture 'created-group.json')) },
            @{ match = "POST $G/users"; reply = (Get-Status 201 (Get-Fixture 'created-user.json')) },
            @{ match = "POST $G/groups/*/members/`$ref"; reply = (Get-Status 204 '') },
            @{ match = "POST $G/roleManagement/directory/roleAssignments"; reply = (Get-Status 201 (Get-Fixture 'role-assignment.json')) },
            @{ match = "GET $G/users/*/authentication/methods"; reply = (Get-Ok (Get-Fixture 'auth-methods.json')) },
            @{ match = "GET $G/roleManagement/directory/roleAssignmentScheduleInstances?*"; reply = (Get-Ok (Get-Fixture 'role-assignment-schedule-instances.json')) },
            @{ match = "GET $G/roleManagement/directory/roleEligibilitySchedules?*"; reply = (Get-Ok (Get-Fixture 'role-eligibility.json')) },
            @{ match = "GET $G/groups?*"; reply = (Get-Ok (Get-Fixture 'groups.json')) },
            @{ match = "GET $G/groups/*/members"; reply = (Get-Ok (Get-Fixture 'members.json')) },
            @{ match = "GET $G/organization"; reply = (Get-Ok (Get-Fixture 'organization.json')) }
        )
        $op = $set.clients.operator
        $op.GetDefaultDomain() | Should -Be 'example.onmicrosoft.com'
        @($op.FindGroupByDisplayName('Emergency Access')).Count | Should -Be 1
        @($op.ListGroupMembers('12121212-1212-1212-1212-121212121212') | ForEach-Object { $_.id }) | Should -Be @('66666666-6666-6666-6666-666666666661', '66666666-6666-6666-6666-666666666662')
        $g = $op.CreateGroup(@{ displayName = 'Emergency Access'; mailEnabled = $false; mailNickname = 'emergencyaccess'; securityEnabled = $true })
        $g.id | Should -Be '12121212-1212-1212-1212-121212121212'
        $u = $op.CreateUser(@{ displayName = 'Emergency Access 3' })
        $u.id | Should -Be '66666666-6666-6666-6666-666666666663'
        $op.AddGroupMember($g.id, $u.id)
        $ra = $op.AssignDirectoryRole($u.id, '62e90394-69f5-4237-9190-012177145e10', '/')
        $ra.roleDefinitionId | Should -Be '62e90394-69f5-4237-9190-012177145e10'
        @($op.ListUserAuthenticationMethods('66666666-6666-6666-6666-666666666661') | ForEach-Object { $_.'@odata.type' }) | Should -Contain '#microsoft.graph.hardwareOathAuthenticationMethod'
        @($op.ListRoleAssignmentScheduleInstances('66666666-6666-6666-6666-666666666661')).Count | Should -Be 1
        @($op.ListRoleEligibility('66666666-6666-6666-6666-666666666661')).Count | Should -Be 0
        @($set.transport.Calls | Where-Object { $_.method -eq 'DELETE' }).Count | Should -Be 0
        $ref = @($set.transport.Calls | Where-Object { $_.url -like "*/members/`$ref" })[0]
        $ref.body | Should -Be '{"@odata.id":"https://graph.microsoft.com/v1.0/directoryObjects/66666666-6666-6666-6666-666666666663"}'
    }
}

Describe 'check 6: one error twin per client, a named refusal, never an empty result' {
    BeforeAll { $script:w = New-TestWorld }
    It 'Graph <status> is the refusal <reason> carrying the Graph error code' -ForEach @(
        @{ status = 401; fixture = 'graph-error-401.json'; reason = 'unauthorized'; code = 'InvalidAuthenticationToken' },
        @{ status = 403; fixture = 'graph-error-403.json'; reason = 'forbidden'; code = 'Authorization_RequestDenied' },
        @{ status = 404; fixture = 'graph-error-404.json'; reason = 'not-found'; code = 'Request_ResourceNotFound' }
    ) {
        $set = New-LiveSet -Routes @(@{ match = "GET $G/groups/*"; reply = (Get-Status $status (Get-Fixture $fixture)) })
        Get-RefusalReason { $set.clients.graph.GetGroup('22222222-2222-2222-2222-222222222222') } | Should -Be $reason
        Get-ThrownMessage { $set.clients.graph.GetGroup('22222222-2222-2222-2222-222222222222') } | Should -Match $code
    }
    It 'OperatorGraph 403 on a write is a refusal and the caller sees no created object' {
        $set = New-LiveSet -Routes @(@{ match = "POST $G/users"; reply = (Get-Status 403 (Get-Fixture 'graph-error-403.json')) })
        Get-RefusalReason { $set.clients.operator.CreateUser(@{ displayName = 'x' }) } | Should -Be 'forbidden'
    }
    It 'OperatorGraph 429 past the attempts is throttled, never an empty member list' {
        $set = New-LiveSet -Routes @(@{ match = "GET $G/groups/*/members"; reply = (Get-Status 429 (Get-Fixture 'graph-error-429.json') @{ 'Retry-After' = '1' }) })
        Get-RefusalReason { $set.clients.operator.ListGroupMembers('12121212-1212-1212-1212-121212121212') } | Should -Be 'throttled'
    }
    It 'Arm 403, 404 and 429 on the resource listing refuse by name, never an empty list' {
        $set = New-LiveSet -Routes @(@{ match = "GET $A/subscriptions/$S/resourceGroups/*"; reply = (Get-Status 403 (Get-Fixture 'arm-error-403.json')) })
        Get-RefusalReason { $set.clients.arm.ListStampResources('rg-stamp-example', 'stamp') } | Should -Be 'forbidden'
        $set2 = New-LiveSet -Routes @(@{ match = "GET $A/subscriptions/$S/resourceGroups/*"; reply = (Get-Status 404 (Get-Fixture 'arm-error-404.json')) })
        Get-RefusalReason { $set2.clients.arm.ListStampResources('rg-stamp-example', 'stamp') } | Should -Be 'not-found'
        Get-ThrownMessage { $set2.clients.arm.ListStampResources('rg-stamp-example', 'stamp') } | Should -Match 'SubscriptionNotFound'
        $set3 = New-LiveSet -Routes @(@{ match = "GET $A/subscriptions/$S/resourceGroups/*"; reply = (Get-Status 429 '' @{ 'Retry-After' = '1' }) })
        Get-RefusalReason { $set3.clients.arm.ListStampResources('rg-stamp-example', 'stamp') } | Should -Be 'throttled'
    }
    It 'Storage 401 on the account read and 403 on a blob read refuse by name; only the probe treats 403 as data' {
        $set = New-LiveSet -Routes @(
            @{ match = "GET $A/subscriptions/$S/providers/Microsoft.Storage/storageAccounts?api-version=2023-05-01"; reply = (Get-Status 401 (Get-Fixture 'graph-error-401.json')) }
        )
        Get-RefusalReason { $set.clients.storage.ListIpRules('ststampexample') } | Should -Be 'unauthorized'
        $set2 = New-LiveSet -Routes @(@{ match = "GET https://ststampexample.blob.core.windows.net/prior/x.json"; reply = (Get-Status 403 (Get-Fixture 'blob-error-403.xml')) })
        Get-RefusalReason { $set2.clients.storage.GetBlob('ststampexample', 'prior', 'x.json') } | Should -Be 'forbidden'
        Get-ThrownMessage { $set2.clients.storage.GetBlob('ststampexample', 'prior', 'x.json') } | Should -Match 'AuthorizationFailure'
    }
    It 'a transport failure (no network) is the refusal request-failed naming the exception type, not the URL query or token' {
        $set = New-LiveSet -Routes @(@{ match = "GET $G/subscribedSkus"; reply = { throw [System.Net.Http.HttpRequestException]::new('no route to host') } })
        Get-RefusalReason { $set.clients.graph.ListSubscribedSkus() } | Should -Be 'request-failed'
        Get-ThrownMessage { $set.clients.graph.ListSubscribedSkus() } | Should -Match 'HttpRequestException'
    }
}

Describe 'check 5: Network.GetEgressAddress (review N2): two independent services must agree' {
    BeforeAll {
        $script:w = New-TestWorld
        $script:svc = @((Get-StampData 'live-clients').egress.services)
        function Get-EgressRoutes { param([string] $First = (Get-Fixture 'cloudflare-trace.txt'), [string] $Second = "203.0.113.10`n", [int] $SecondStatus = 200)
            @(@{ match = "GET $($script:svc[0].url)"; reply = (Get-Ok $First) }, @{ match = "GET $($script:svc[1].url)"; reply = (Get-Status $SecondStatus $Second) }) }
    }
    It 'data names at least two services, each with an owner and a citation, and the first is Cloudflare''s trace, the second Amazon''s checkip' {
        $svc.Count | Should -BeGreaterOrEqual 2
        $svc[0].name | Should -Be 'cloudflare-trace'; $svc[1].name | Should -Be 'amazon-checkip'
        ([uri] $svc[0].url).HostNameType | Should -Be 'IPv4' -Because 'its name has AAAA records: a PC with IPv6 would get an IPv6 answer and refuse'
        foreach ($s in $svc) { $s.owner | Should -Not -BeNullOrEmpty; $s.citation | Should -Match '^https://'; $s.url | Should -Match '^https://' }
    }
    It 'both answer the same IPv4: that address, read with no token on the wire' {
        $set = New-LiveSet -Routes (Get-EgressRoutes)
        $set.clients.network.GetEgressAddress() | Should -Be '203.0.113.10'
        $calls = @($set.transport.Calls)
        $calls.Count | Should -Be 2
        foreach ($c in $calls) { @($c.headers.Keys | Where-Object { $_ -ieq 'Authorization' }).Count | Should -Be 0 }
        @($set.transport.Calls | Where-Object { $_.url -like 'https://login.microsoftonline.com/*' }).Count | Should -Be 0
    }
    It 'twin: the two disagree -> refused egress-disagree, naming both' {
        $set = New-LiveSet -Routes (Get-EgressRoutes -Second "198.51.100.7`n")
        Get-RefusalReason { $set.clients.network.GetEgressAddress() } | Should -Be 'egress-disagree'
        Get-ThrownMessage { $set.clients.network.GetEgressAddress() } | Should -Match 'cloudflare-trace=203\.0\.113\.10.*amazon-checkip=198\.51\.100\.7'
    }
    It 'twin: one non-IP answer (HTML, IPv6, an empty body) -> refused egress-not-ipv4' {
        Get-RefusalReason { (New-LiveSet -Routes (Get-EgressRoutes -Second '<html>blocked</html>')).clients.network.GetEgressAddress() } | Should -Be 'egress-not-ipv4'
        Get-RefusalReason { (New-LiveSet -Routes (Get-EgressRoutes -Second "2001:db8::10`n")).clients.network.GetEgressAddress() } | Should -Be 'egress-not-ipv4'
        Get-RefusalReason { (New-LiveSet -Routes (Get-EgressRoutes -First "fl=1`nh=x`nts=1`n")).clients.network.GetEgressAddress() } | Should -Be 'egress-not-ipv4'
        Get-RefusalReason { (New-LiveSet -Routes (Get-EgressRoutes -Second "203.0.113.999`n")).clients.network.GetEgressAddress() } | Should -Be 'egress-not-ipv4'
    }
    It 'twin: a service that fails (HTTP 503 or no route) -> refused egress-unreachable; nothing is guessed from the other' {
        Get-RefusalReason { (New-LiveSet -Routes (Get-EgressRoutes -SecondStatus 503 -Second 'unavailable')).clients.network.GetEgressAddress() } | Should -Be 'egress-unreachable'
        $set = New-LiveSet -Routes @(@{ match = "GET $($svc[0].url)"; reply = { throw [System.Net.Http.HttpRequestException]::new('no route') } })
        Get-RefusalReason { $set.clients.network.GetEgressAddress() } | Should -Be 'egress-unreachable'
    }
    It 'twin: data naming fewer than two services is refused by name (egress-data) before any request' {
        $saved = $script:LiveClientRules
        try {
            $rules = Get-StampData 'live-clients'
            $rules.egress.services = @($rules.egress.services[0])
            $script:LiveClientRules = $rules
            $set = New-LiveSet -Routes (Get-EgressRoutes)
            Get-RefusalReason { $set.clients.network.GetEgressAddress() } | Should -Be 'egress-data'
            $set.transport.Calls.Count | Should -Be 0
        } finally { $script:LiveClientRules = $saved }
    }
    It 'the state-firewall flow accepts the live address shape: Invoke-WithStateFirewall opens, probes and closes through the live Storage and Network clients' {
        $routes = @(Get-StorageRoutes) + @(Get-EgressRoutes) + @(@{ match = 'GET https://ststampexample.blob.core.windows.net/?comp=list'; reply = (Get-Ok '<EnumerationResults/>') })
        $set = New-LiveSet -Routes $routes
        $rb = New-Readback -Verb 'plan' -RunId 'a00000000001' -Clients 'live'
        $result = Invoke-WithStateFirewall -Storage $set.clients.storage -Network $set.clients.network -Account 'ststampexample' -StateDir $w.state -RunId 'a00000000001' -Readback $rb -Clock (New-FakeClients).clock -Body { 'body-ran' }
        $result | Should -Be 'body-ran'
        $patches = @($set.transport.Calls | Where-Object { $_.method -eq 'PATCH' } | ForEach-Object { $_.body })
        # The scripted account is stateless (it never shows the added rule), so the flow's conditional remove is skipped here;
        # the remove PATCH itself is covered above. Three writes: public access on, the rule added, public access restored.
        $patches.Count | Should -Be 3 -Because 'public access on, rule added, public access restored (the stateless fixture never lists the added rule, so no remove)'
        $patches[0] | Should -Match '"publicNetworkAccess":"Enabled"'
        $patches[1] | Should -Match '203\.0\.113\.10'
        $patches[2] | Should -Match '"publicNetworkAccess":"Disabled"'
        @($set.transport.Calls | Where-Object { $_.url -like 'https://ststampexample.blob.core.windows.net/[?]comp=list' }).Count | Should -Be 1 -Because 'the probe ran once'
    }
}

Describe 'review N1 and N2: no redirect is ever followed; the egress timeout is applied on the wire' {
    BeforeAll {
        $script:w = New-TestWorld
        function Start-LoopbackServer {
            # A 127.0.0.1 HttpListener served from its own runspace: 'redirect' answers every request 302 to /landed on itself
            # (a client that followed would be seen twice); 'hang' holds every request HangSeconds before answering 200.
            param([ValidateSet('redirect', 'hang')][string] $Mode, [int] $HangSeconds = 3)
            $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $probe.Start()
            try { $port = ([System.Net.IPEndPoint] $probe.LocalEndpoint).Port } finally { $probe.Stop() }
            $listener = [System.Net.HttpListener]::new()
            $listener.Prefixes.Add("http://127.0.0.1:$port/")
            $listener.Start()
            $state = [hashtable]::Synchronized(@{ Requests = 0; Stop = $false })
            $worker = [powershell]::Create()
            $null = $worker.AddScript({
                param($Listener, $State, $Mode, $HangSeconds, $Port)
                while (-not $State.Stop) {
                    try {
                        $t = $Listener.GetContextAsync()
                        while (-not $t.Wait(200)) { if ($State.Stop) { return } }
                        $ctx = $t.Result
                    } catch { return }
                    $State.Requests++
                    try {
                        if ($Mode -eq 'hang') { Start-Sleep -Seconds $HangSeconds; $ctx.Response.StatusCode = 200 }
                        else { $ctx.Response.StatusCode = 302; $ctx.Response.RedirectLocation = "http://127.0.0.1:$Port/landed" }
                        $ctx.Response.Close()
                    } catch { $null = $_ }
                }
            }).AddArgument($listener).AddArgument($state).AddArgument($Mode).AddArgument($HangSeconds).AddArgument($port)
            $handle = $worker.BeginInvoke()
            return [pscustomobject]@{ Url = "http://127.0.0.1:$port/probe"; Listener = $listener; State = $state; Worker = $worker; Handle = $handle }
        }
        function Stop-LoopbackServer {
            param($Server)
            $Server.State.Stop = $true
            try { $Server.Listener.Stop(); $Server.Listener.Close() } catch { $null = $_ }
            try { $null = $Server.Worker.EndInvoke($Server.Handle) } catch { $null = $_ }
            $Server.Worker.Dispose()
        }
        function New-RealWireClient {
            # The transport client with the DEFAULT (real HttpClient) transport and a fixed synthetic token.
            $provider = [pscustomobject]@{ Token = $script:StampToken }
            $provider | Add-Member ScriptMethod Get { param([string] $Resource) if ($Resource) { $this.Token } else { $null } }
            New-LiveTransportClient -TokenProvider $provider
        }
    }
    It 'the shared HttpClient handler has AllowAutoRedirect off' {
        $null = Get-LiveHttpClient
        $script:LiveHttpHandler | Should -Not -BeNullOrEmpty
        $script:LiveHttpHandler.AllowAutoRedirect | Should -BeFalse
    }
    It 'twin: a scripted <status> on a Graph call is the named refusal redirected; no second request is made and the message carries the Location host, not the token' -ForEach @(
        @{ status = 301 }, @{ status = 302 }, @{ status = 303 }, @{ status = 307 }, @{ status = 308 }
    ) {
        $set = New-LiveSet -Routes @(
            @{ match = "GET $G/subscribedSkus"; reply = (Get-Status $status '' @{ Location = 'https://login.example.net/moved?token=1' }) },
            @{ match = 'GET https://login.example.net/*'; reply = (Get-Ok '{"value":[]}') }
        )
        Get-RefusalReason { $set.clients.graph.ListSubscribedSkus() } | Should -Be 'redirected'
        @($set.transport.Calls | Where-Object { $_.method -eq 'GET' }).Count | Should -Be 1
        $msg = Get-ThrownMessage { $set.clients.graph.ListSubscribedSkus() }
        $msg | Should -Match "answered $status"
        $msg | Should -Match 'login\.example\.net'
        $msg | Should -Not -Match 'moved\?token'
        $msg | Should -Not -Match ([regex]::Escape($script:StampToken))
    }
    It 'twin: a scripted 302 from an egress service is refused redirected (never read as unreachable or as an address)' {
        $svc = @((Get-StampData 'live-clients').egress.services)
        $set = New-LiveSet -Routes @(
            @{ match = "GET $($svc[0].url)"; reply = (Get-Status 302 '' @{ Location = 'https://mirror.example.net/ip' }) },
            @{ match = "GET $($svc[1].url)"; reply = (Get-Ok "203.0.113.10`n") }
        )
        Get-RefusalReason { $set.clients.network.GetEgressAddress() } | Should -Be 'redirected'
        @($set.transport.Calls).Count | Should -Be 1 -Because 'the first service was refused before the second was asked'
    }
    It 'twin (real wire): a 302 served on 127.0.0.1 reaches the transport as status 302, the listener sees exactly one request, and Send-LiveRequest refuses it redirected' {
        $server = Start-LoopbackServer -Mode 'redirect'
        try {
            $r = Invoke-LiveHttpTransport -Request ([ordered]@{ method = 'GET'; url = $server.Url; headers = @{}; body = $null; content_type = 'text/plain'; what = 'loopback' })
            $r.status | Should -Be 302
            $r.headers['Location'] | Should -Match '^http://127\.0\.0\.1:\d+/landed$'
            $server.State.Requests | Should -Be 1 -Because 'a client that followed the hop would have asked /landed as well'
            $client = New-RealWireClient
            $req = New-LiveRequest -Method 'GET' -Url $server.Url -Resource 'graph' -What 'loopback'
            Get-RefusalReason { Send-LiveRequest -Client $client -Request $req } | Should -Be 'redirected'
            $server.State.Requests | Should -Be 2
        } finally { Stop-LoopbackServer -Server $server }
    }
    It 'twin (real wire): a request''s timeout_seconds cancels the call on the wire before the server answers; a request without one is not cut short' {
        $server = Start-LoopbackServer -Mode 'hang' -HangSeconds 3
        try {
            $req = [ordered]@{ method = 'GET'; url = $server.Url; headers = @{ Accept = 'text/plain' }; body = $null; content_type = 'text/plain'; what = 'egress loopback'; timeout_seconds = 1 }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $thrown = Get-ThrownMessage { Invoke-LiveHttpTransport -Request $req }
            $sw.Stop()
            $thrown | Should -Match 'CanceledException|TimeoutException'
            $sw.Elapsed.TotalSeconds | Should -BeLessThan 3 -Because 'the per-request timeout (1 s) fired before the server answered (3 s)'
            $plain = [ordered]@{ method = 'GET'; url = $server.Url; headers = @{}; body = $null; content_type = 'text/plain'; what = 'loopback' }
            (Invoke-LiveHttpTransport -Request $plain).status | Should -Be 200 -Because 'no timeout_seconds: the shared client timeout (100 s) applies'
        } finally { Stop-LoopbackServer -Server $server }
    }
    It 'twin: a cancelled egress call (the timeout on the wire) is the named refusal egress-unreachable carrying the exception type; a data refusal from the builder keeps its own name' {
        $svc = @((Get-StampData 'live-clients').egress.services)
        $set = New-LiveSet -Routes @(@{ match = "GET $($svc[0].url)"; reply = { throw [System.Threading.Tasks.TaskCanceledException]::new('timed out') } })
        Get-RefusalReason { $set.clients.network.GetEgressAddress() } | Should -Be 'egress-unreachable'
        Get-ThrownMessage { $set.clients.network.GetEgressAddress() } | Should -Match 'TaskCanceledException'
        $saved = $script:LiveClientRules
        try {
            $rules = Get-StampData 'live-clients'
            $rules.egress.timeout_seconds = 0
            $script:LiveClientRules = $rules
            $set2 = New-LiveSet -Routes @()
            Get-RefusalReason { $set2.clients.network.GetEgressAddress() } | Should -Be 'egress-data'
            $set2.transport.Calls.Count | Should -Be 0
        } finally { $script:LiveClientRules = $saved }
    }
    It 'through the seam, the egress calls carry data egress.timeout_seconds and the token and Graph calls carry none' {
        $svc = @((Get-StampData 'live-clients').egress.services)
        $set = New-LiveSet -Routes @(
            @{ match = "GET $($svc[0].url)"; reply = (Get-Ok (Get-Fixture 'cloudflare-trace.txt')) },
            @{ match = "GET $($svc[1].url)"; reply = (Get-Ok "203.0.113.10`n") },
            @{ match = "GET $G/organization"; reply = (Get-Ok (Get-Fixture 'organization.json')) }
        )
        $set.clients.network.GetEgressAddress() | Should -Be '203.0.113.10'
        $null = $set.clients.graph.GetOrganization()
        $want = [int] (Get-StampData 'live-clients').egress.timeout_seconds
        foreach ($c in @($set.transport.Calls)) {
            if ($c.url -eq $svc[0].url -or $c.url -eq $svc[1].url) { $c.timeout_seconds | Should -Be $want -Because $c.url }
            else { $c.timeout_seconds | Should -BeNullOrEmpty -Because $c.url }
        }
    }
}
