# J12: the operator's own Graph sign-in (lib/clients/OperatorSignIn.ps1, data/operator-signin.json), offline. Kinds: unit (the
# authorize URL, the claim checks, the prefix match), end-to-end on loopback (a scripted browser POSTs the form to the real
# listener from another thread; a scripted token endpoint on the one transport), end-to-end on the fakes (stamp.ps1 as a
# process), differential (the bootstrap request list before and after). No tenant, no browser, no network beyond 127.0.0.1/::1.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    . (Join-Path $PSScriptRoot 'fakes' 'OperatorSignInSeams.ps1')
    $script:T = '11111111-2222-3333-4444-555555555555'
    $script:Oid = '77777777-7777-7777-7777-777777777777'
    $script:Rules = Get-StampData 'operator-signin'
    $script:Fence = (Get-StampData 'identity-fence').delegated_scopes
    function Copy-Rules { return ($script:Rules | ConvertTo-Json -Depth 16 | ConvertFrom-Json -AsHashtable -Depth 16) }
    function New-TestSignIn {
        # The live provider with every seam scripted. Returns @{ provider; shared; transport }.
        param([string] $BrowserMode = 'valid', [hashtable] $Rules, [int] $TimeoutSeconds = 0, [hashtable] $TransportArgs = @{}, [switch] $AzServicePrincipal, [switch] $AzNotJwt, [string[]] $Scopes = @('Policy.Read.All'), [string] $Verb = 'stamp test')
        if (-not $Rules) { $Rules = $script:Rules }
        $shared = New-FakeSignInShared
        $az = New-FakeAzSignIn -TenantId $script:T -Oid $script:Oid -ServicePrincipal:$AzServicePrincipal -NotJwt:$AzNotJwt
        $t = New-FakeSignInTransport -TenantId $script:T -Oid $script:Oid -Shared $shared @TransportArgs
        $p = New-OperatorGraphSignInProvider -Values @{ tenant_id = $script:T } -Transport $t.Transport -AzProvider $az -Browser (New-FakeBrowser -Mode $BrowserMode -Shared $shared -MaxBody ([int] $Rules.listener.max_body_bytes)) -Rules $Rules -TimeoutSeconds $TimeoutSeconds
        if ($Scopes.Count -gt 0) { $p.Request($Verb, $Scopes) }
        return @{ provider = $p; shared = $shared; transport = $t; az = $az }
    }
    function Invoke-SignIn {
        # Get() with the information stream captured. Returns @{ token; refusal; lines }.
        param([Parameter(Mandatory)] $S)
        $lines = [System.Collections.Generic.List[string]]::new()
        $token = $null; $refusal = $null
        try {
            $out = & { $S.provider.Get([string] $script:Rules.resource) } 6>&1
            foreach ($o in @($out)) { if ($o -is [System.Management.Automation.InformationRecord]) { $lines.Add([string] $o.MessageData) } else { $token = [string] $o } }
        } catch {
            $ex = $_.Exception
            while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if ($ex -is [StampRefusal]) { $refusal = $ex } else { throw }
            $lines.Add([string] $ex.Message)
        }
        Wait-FakeBrowser -Shared $S.shared
        return @{ token = $token; refusal = $refusal; lines = @($lines) }
    }
    function Get-RefusalReason {
        # The refusal's reason from a block that throws, unwrapped from the method-invocation wrapper a ScriptMethod adds.
        param([Parameter(Mandatory)][scriptblock] $Block)
        try { & $Block; return '(no throw)' } catch { $ex = $_.Exception; while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }; if ($ex -is [StampRefusal]) { return $ex.Reason }; return "(not a refusal: $($ex.GetType().Name))" }
    }
    function Get-Query { param([string] $Url) $q = @{}; foreach ($pair in (([uri] $Url).Query.TrimStart('?') -split '&')) { $i = $pair.IndexOf('='); $q[[System.Net.WebUtility]::UrlDecode($pair.Substring(0, $i))] = [System.Net.WebUtility]::UrlDecode($pair.Substring($i + 1)) }; return $q }
    function Invoke-Bootstrap { param([Parameter(Mandatory)] $World, [string[]] $Typed = @(), [string[]] $ExtraArgs = @()) Invoke-Stamp -Verb 'bootstrap' -Values $World.values -Typed $Typed -ExtraArgs $ExtraArgs }
    function Get-FakeFence { $fr = Get-StampData 'identity-fence'; $s = Read-FakeState; [ordered]@{ policies = @($s.ca_policies | Where-Object { $_.displayName -eq $fr.policy_display_name }); locations = @($s.named_locations | Where-Object { $_.displayName -eq $fr.named_location_display_name }) } }
}

Describe 'check 1 (unit): the authorize URL' {
    It 'carries the values tenant (never common), client_id, code, form_post, select_account, the localhost redirect without a trailing slash, S256, random state and nonce, exactly the scopes asked for plus openid and profile, and no offline_access' {
        $r = New-OperatorSignInRequest -Rules $Rules -TenantId $T -Scopes @('Policy.Read.All', 'Policy.ReadWrite.ConditionalAccess') -Port 43123
        $u = [uri] $r.url
        $u.AbsolutePath | Should -Be "/$T/oauth2/v2.0/authorize"
        $r.url | Should -Not -Match '/common/'
        $q = Get-Query $r.url
        $q['client_id'] | Should -Be '14d82eec-204b-4c2f-b7e8-296a70dab67e'
        $q['client_id'] | Should -Be $Rules.client_id
        $q['response_type'] | Should -Be 'code'
        $q['response_mode'] | Should -Be 'form_post'
        $q['prompt'] | Should -Be 'select_account'
        $q['redirect_uri'] | Should -Be 'http://localhost:43123'
        $q['redirect_uri'] | Should -Not -Match '/$'
        $r.redirect_uri | Should -Be $q['redirect_uri'] -Because 'the same string goes into the token request'
        $q['code_challenge_method'] | Should -Be 'S256'
        $q['code_challenge'] | Should -Be (Get-PkceChallenge -Verifier $r.verifier)
        $q['code_challenge'] | Should -Not -Be $r.verifier
        $q['state'] | Should -Be $r.state
        $q['nonce'] | Should -Be $r.nonce
        $r.state.Length | Should -BeGreaterOrEqual 20
        $r.nonce.Length | Should -BeGreaterOrEqual 20
        $r.verifier.Length | Should -BeGreaterOrEqual 43 -Because 'RFC 7636: 43 to 128 characters'
        @($q['scope'] -split ' ') | Should -Be @('https://graph.microsoft.com/Policy.Read.All', 'https://graph.microsoft.com/Policy.ReadWrite.ConditionalAccess', 'openid', 'profile')
        $q['scope'] | Should -Not -Match 'offline_access'
        $q.Keys | Should -Not -Contain 'client_secret'
    }
    It 'two sign-ins never share state, nonce or verifier' {
        $a = New-OperatorSignInRequest -Rules $Rules -TenantId $T -Scopes @('Policy.Read.All') -Port 43123
        $b = New-OperatorSignInRequest -Rules $Rules -TenantId $T -Scopes @('Policy.Read.All') -Port 43123
        $a.state | Should -Not -Be $b.state
        $a.nonce | Should -Not -Be $b.nonce
        $a.verifier | Should -Not -Be $b.verifier
    }
    It 'twin: a redirect with a trailing slash would be caught (the data flag off is what keeps it away)' {
        $twin = Copy-Rules; $twin.redirect.trailing_slash = $true
        (Get-Query (New-OperatorSignInRequest -Rules $twin -TenantId $T -Scopes @('Policy.Read.All') -Port 43123).url)['redirect_uri'] | Should -Match '/$'
        $Rules.redirect.trailing_slash | Should -BeFalse
    }
    It 'twin: asking for offline_access is refused by name (no refresh token, ever)' {
        ({ New-OperatorSignInRequest -Rules $Rules -TenantId $T -Scopes @('Policy.Read.All', 'offline_access') -Port 43123 } | Should -Throw -PassThru).Exception.Reason | Should -Be 'signin-scope-refused'
    }
    It 'twin: a tenant that is not a GUID (common) is refused by name' {
        ({ New-OperatorSignInRequest -Rules $Rules -TenantId 'common' -Scopes @('Policy.Read.All') -Port 43123 } | Should -Throw -PassThru).Exception.Reason | Should -Be 'tenant-id-shape'
    }
    It 'twin: without profile the token carries no oid, and check 3 refuses by name (why profile is always asked for)' {
        $twin = Copy-Rules; $twin.openid_scopes = @('openid')
        $s = New-TestSignIn -Rules $twin
        $r = Invoke-SignIn -S $s
        $r.refusal.Reason | Should -Be 'signin-tenant-mismatch' -Because 'the fake endpoint omits tid and oid without profile, as Learn says'
        $r.token | Should -BeNullOrEmpty
    }
}

Describe 'check 2 (end-to-end on loopback): the listener and the browser''s answer' {
    It 'a valid form POST to 127.0.0.1 signs in: 200 with the close-this-window page, one token request, the token returned; a second POST finds the port closed' {
        $s = New-TestSignIn -BrowserMode 'second-post'
        $r = Invoke-SignIn -S $s
        $r.refusal | Should -BeNullOrEmpty
        $r.token | Should -Be $s.shared.access_token
        $s.shared.lines[0] | Should -Match '^HTTP/1\.1 200'
        $s.shared.lines[1] | Should -Match '^second: SocketException' -Because 'the listener is closed after the one valid POST'
        $s.shared.token_calls | Should -Be 1
        $s.provider.Count() | Should -Be 1
        $s.provider.Get($Rules.resource) | Should -Be $r.token -Because 'cached in memory for the run'
        $s.provider.Count() | Should -Be 1
        $s.shared.redirect_uri | Should -Match '^http://localhost:\d+$'
        $s.shared.lines.Count | Should -Be 2
    }
    It 'localhost may resolve to ::1: a POST to ::1 works where IPv6 is bound, else the connection is refused at once' {
        $l = Start-SignInListener -Rules $Rules
        try { $served6 = $l.Addresses -contains '::1' } finally { Stop-SignInListener -Listener $l }
        $s = New-TestSignIn -BrowserMode 'valid-v6'
        $r = Invoke-SignIn -S $s
        if ($served6) { $r.refusal | Should -BeNullOrEmpty; $r.token | Should -Not -BeNullOrEmpty }
        else { $s.shared.error | Should -Match 'SocketException' -Because 'refused at once, so the browser tries 127.0.0.1' }
    }
    It 'twin: a wrong state is refused by name, nothing redeemed, the page says not accepted' {
        $s = New-TestSignIn -BrowserMode 'wrong-state'
        $r = Invoke-SignIn -S $s
        $r.refusal.Reason | Should -Be 'signin-state-mismatch'
        $s.shared.token_calls | Should -Be 0
        $s.shared.lines[0] | Should -Match '^HTTP/1\.1 400'
    }
    It 'twin: a missing state is refused by name, nothing redeemed' {
        $s = New-TestSignIn -BrowserMode 'missing-state'
        $r = Invoke-SignIn -S $s
        $r.refusal.Reason | Should -Be 'signin-state-mismatch'
        $s.shared.token_calls | Should -Be 0
    }
    It 'twin: a GET carrying a code is refused by name, nothing redeemed' {
        $s = New-TestSignIn -BrowserMode 'get-code'
        $r = Invoke-SignIn -S $s
        $r.refusal.Reason | Should -Be 'signin-code-in-query'
        $s.shared.token_calls | Should -Be 0
        $s.shared.lines[0] | Should -Match '^HTTP/1\.1 400'
    }
    It 'twin: an error answer is refused by name with its description printed, bounded; nothing redeemed' {
        $s = New-TestSignIn -BrowserMode 'error'
        $r = Invoke-SignIn -S $s
        $r.refusal.Reason | Should -Be 'signin-error'
        $r.refusal.Message | Should -Match 'access_denied'
        $r.refusal.Message | Should -Match 'AADSTS65004: User declined to consent'
        $r.refusal.Message.Length | Should -BeLessThan (700 + [int] $Rules.listener.error_description_max_chars)
        $s.shared.token_calls | Should -Be 0
    }
    It 'the state is checked before anything else in the form is read, error included (twin: an error with a wrong state is a state refusal and its description is never read)' {
        $s = New-TestSignIn -BrowserMode 'error-wrong-state'
        $r = Invoke-SignIn -S $s
        $r.refusal.Reason | Should -Be 'signin-state-mismatch'
        $r.refusal.Message | Should -Not -Match 'should never be read'
    }
    It 'a favicon GET and a preflight get 404 and the listener keeps waiting; the valid POST after them still signs in' {
        $s = New-TestSignIn -BrowserMode 'favicon-then-valid'
        $r = Invoke-SignIn -S $s
        $r.refusal | Should -BeNullOrEmpty
        $s.shared.lines[0] | Should -Match '^HTTP/1\.1 404'
        $s.shared.lines[1] | Should -Match '^HTTP/1\.1 404'
        $s.shared.lines[2] | Should -Match '^HTTP/1\.1 200'
        $r.token | Should -Not -BeNullOrEmpty
    }
    It 'twin: a body above the data bound is refused by name (413), nothing redeemed' {
        $s = New-TestSignIn -BrowserMode 'too-large'
        $r = Invoke-SignIn -S $s
        $r.refusal.Reason | Should -Be 'signin-body-too-large'
        $s.shared.lines[0] | Should -Match '^HTTP/1\.1 413'
        $s.shared.token_calls | Should -Be 0
    }
    It 'twin: no answer within the timeout is refused by name, with the admin-approval text from data; the listener is closed' {
        $s = New-TestSignIn -BrowserMode 'silent' -TimeoutSeconds 1
        $r = Invoke-SignIn -S $s
        $r.refusal.Reason | Should -Be 'signin-timeout'
        $r.refusal.Message | Should -Match 'admin approval'
        $r.refusal.Message | Should -Match 'az login as an account that can both consent' -Because 'another account in the browser alone is signin-account-mismatch'
        $port = ([uri] $s.shared.redirect_uri).Port
        $c = [System.Net.Sockets.TcpClient]::new()
        try { { $c.Connect('127.0.0.1', $port) } | Should -Throw } finally { $c.Dispose() }
    }
    It 'the listener binds loopback only, a raw TcpListener (no HTTP.sys URL reservation, so no administrator rights on Windows), on a random port' {
        $l = Start-SignInListener -Rules $Rules
        try {
            $l.Port | Should -BeGreaterThan 1024
            foreach ($x in @($l.Listeners)) { [System.Net.IPAddress]::IsLoopback(([System.Net.IPEndPoint] $x.LocalEndpoint).Address) | Should -BeTrue; $x | Should -BeOfType System.Net.Sockets.TcpListener }
            $l.Addresses | Should -Contain '127.0.0.1'
        } finally { Stop-SignInListener -Listener $l }
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'clients' 'OperatorSignIn.ps1') -Raw) | Should -Not -Match 'HttpListener\]::new'
        $Rules.listener.comment | Should -Match 'netsh http add urlacl'
        $twin = Copy-Rules; $twin.listener.addresses = @('203.0.113.1')   # a documentation address, not loopback
        ({ Start-SignInListener -Rules $twin } | Should -Throw -PassThru).Exception.Reason | Should -Be 'signin-bind-not-loopback'
    }
}

Describe 'check 3 (unit twins): the token is accepted only when tid, oid and appid match, and the id token carries our nonce' {
    It 'twin: tid differs from the values tenant_id: signin-tenant-mismatch, before any Graph call' {
        $s = New-TestSignIn -TransportArgs @{ EditAccess = { param($c) $c['tid'] = '99999999-9999-9999-9999-999999999999' } }
        (Invoke-SignIn -S $s).refusal.Reason | Should -Be 'signin-tenant-mismatch'
        @($s.transport.Calls | Where-Object { $_.url -like 'https://graph.microsoft.com/*' }).Count | Should -Be 0
    }
    It 'twin: oid differs from the account behind the az login: signin-account-mismatch' {
        $s = New-TestSignIn -TransportArgs @{ EditAccess = { param($c) $c['oid'] = '88888888-8888-8888-8888-888888888888' } }
        (Invoke-SignIn -S $s).refusal.Reason | Should -Be 'signin-account-mismatch'
    }
    It 'twin: appid differs from data client_id: signin-client-mismatch' {
        $s = New-TestSignIn -TransportArgs @{ EditAccess = { param($c) $c['appid'] = '04b07795-8ddb-461a-bbee-02f9e1bf7b46' } }
        (Invoke-SignIn -S $s).refusal.Reason | Should -Be 'signin-client-mismatch'
    }
    It 'twin: the id token without our nonce: signin-nonce-mismatch; with another aud: signin-id-token-audience; missing: signin-id-token-missing' {
        (Invoke-SignIn -S (New-TestSignIn -TransportArgs @{ EditId = { param($c) $c['nonce'] = 'replayed' } })).refusal.Reason | Should -Be 'signin-nonce-mismatch'
        (Invoke-SignIn -S (New-TestSignIn -TransportArgs @{ EditId = { param($c) $c['aud'] = 'another-client' } })).refusal.Reason | Should -Be 'signin-id-token-audience'
        (Invoke-SignIn -S (New-TestSignIn -TransportArgs @{ OmitIdToken = $true })).refusal.Reason | Should -Be 'signin-id-token-missing'
        (Invoke-SignIn -S (New-TestSignIn -TransportArgs @{ EditId = { param($c) $c['oid'] = '88888888-8888-8888-8888-888888888888' } })).refusal.Reason | Should -Be 'signin-id-token-mismatch'
    }
    It 'twin: the az sign-in is a service principal (no scp): operator-not-a-user, BEFORE the browser opens' {
        $s = New-TestSignIn -AzServicePrincipal
        (Invoke-SignIn -S $s).refusal.Reason | Should -Be 'operator-not-a-user'
        $s.shared.opened | Should -BeFalse
        $s.shared.token_calls | Should -Be 0
    }
    It 'twin: an access token that is not a JWT is refused by name, as Get-TokenScopes does' {
        (Invoke-SignIn -S (New-TestSignIn -TransportArgs @{ AccessNotJwt = $true })).refusal.Reason | Should -Be 'operator-token-shape'
        (Invoke-SignIn -S (New-TestSignIn -AzNotJwt)).refusal.Reason | Should -Be 'operator-token-shape'
    }
    It 'twin: the token endpoint refuses: signin-token-refused names the status and Microsoft''s words, never a token' {
        $r = Invoke-SignIn -S (New-TestSignIn -TransportArgs @{ TokenStatus = 400 })
        $r.refusal.Reason | Should -Be 'signin-token-refused'
        $r.refusal.Message | Should -Match 'AADSTS70000'
    }
    It 'the token request goes through the one transport with code, verifier, the same redirect_uri, client_id and grant_type, and no client_secret' {
        $s = New-TestSignIn
        $null = Invoke-SignIn -S $s
        $call = @($s.transport.Calls | Where-Object { $_.url -like '*/oauth2/v2.0/token' })[0]
        $call.url | Should -Be "https://login.microsoftonline.com/$T/oauth2/v2.0/token"
        $form = @{}; foreach ($pair in ($call.body -split '&')) { $i = $pair.IndexOf('='); $form[$pair.Substring(0, $i)] = [System.Net.WebUtility]::UrlDecode($pair.Substring($i + 1)) }
        $form['grant_type'] | Should -Be 'authorization_code'
        $form['code'] | Should -Be $s.shared.code
        $form['redirect_uri'] | Should -Be $s.shared.redirect_uri
        $form['client_id'] | Should -Be $Rules.client_id
        $form['code_verifier'].Length | Should -BeGreaterOrEqual 43
        $form.Keys | Should -Not -Contain 'client_secret'
        $form.Keys | Should -Not -Contain 'refresh_token'
        $call.headers.Keys | Should -Not -Contain 'Authorization'
    }
    It 'the resource is the one data name; anything else is token-resource; a Get before Request is signin-scopes-undeclared and opens no browser' {
        $s = New-TestSignIn -Scopes @()
        Get-RefusalReason { $s.provider.Get('graph') } | Should -Be 'token-resource'
        (Invoke-SignIn -S $s).refusal.Reason | Should -Be 'signin-scopes-undeclared'
        $s.shared.opened | Should -BeFalse
    }
}

Describe 'check 4: scopes come from data, chosen by what the verb may do, before the first call' {
    It 'breakglass asks for discover, method_read and role_read; -Create adds create; bootstrap asks for the fence read AND write sets; fence-read asks for Policy.Read.All only' {
        $bg = (Get-StampData 'breakglass').delegated_scopes
        @(Get-OperatorSignInScopes -Verb 'breakglass') | Should -Be @(@($bg.discover) + @($bg.method_read) + @($bg.role_read) | ForEach-Object { $_.scope })
        @(Get-OperatorSignInScopes -Verb 'breakglass' -Create) | Should -Be @(@($bg.discover) + @($bg.method_read) + @($bg.role_read) + @($bg.create) | ForEach-Object { $_.scope })
        @(Get-OperatorSignInScopes -Verb 'bootstrap') | Should -Be @('Policy.Read.All', 'Policy.ReadWrite.ConditionalAccess')
        @(Get-OperatorSignInScopes -Verb 'fence-read') | Should -Be @('Policy.Read.All')
    }
    It 'every fence scope in data carries its Learn permission row; the write set is exactly the pair Learn''s create-policy and create-named-location pages list' {
        foreach ($row in @($Fence.read) + @($Fence.write)) { [string] $row.learn | Should -Match '^https://learn\.microsoft\.com/.*#permissions' }
        @($Fence.read | ForEach-Object { $_.scope }) | Should -Be @('Policy.Read.All')
        @($Fence.write | ForEach-Object { $_.scope } | Sort-Object) | Should -Be @('Policy.Read.All', 'Policy.ReadWrite.ConditionalAccess')
        @($Fence.write | Where-Object { $_.learn -match 'conditionalaccessroot-post-policies' }).Count | Should -BeGreaterOrEqual 1
        @($Fence.write | Where-Object { $_.learn -match 'conditionalaccessroot-post-namedlocations' }).Count | Should -BeGreaterOrEqual 1
    }
    It 'the lib holds no scope name of its own: every Policy.* and break-glass scope string lives in data' {
        foreach ($f in 'lib/clients/OperatorSignIn.ps1', 'lib/identity/Fence.ps1', 'lib/breakglass.ps1') {
            $code = @(Get-Content -LiteralPath (Join-Path $RepoRoot $f) | Where-Object { -not $_.TrimStart().StartsWith('#') } | ForEach-Object { ($_ -split '#')[0] }) -join "`n"   # code only, comments stripped
            $code | Should -Not -Match 'Policy\.Read\.All|Policy\.ReadWrite|Group\.Read\.All|RoleManagement\.' -Because "$f must take every scope name from data"
        }
    }
    It 'twin (lazy choice): had the first GET picked the read set, the create would refuse scope-missing naming the write scope (end-to-end on the fakes)' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.signin_force_requested = @('Policy.Read.All') }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'scope-missing'
        $r.output | Should -Match 'Policy\.ReadWrite\.ConditionalAccess'
        $s = Read-FakeState
        @($s.token_calls | Where-Object { $_ -like 'graph_operator GET *namedLocations*' }).Count | Should -Be 1 -Because 'the reads passed with the read set'
        @((Get-FakeFence).policies).Count | Should -Be 0
    }
    It 'after sign-in the exact-name check runs against scp: a scope the operator did not consent to is scope-missing, naming it' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.signin_consent_denied = @('Policy.ReadWrite.ConditionalAccess') }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        $r.output | Should -Match 'scope-missing|lacks delegated scope\(s\) Policy\.ReadWrite\.ConditionalAccess'
    }
    It 'a token carrying MORE scopes than asked for is not a refusal: the count of extra scopes is logged and they are never treated as asked for' {
        $s = New-TestSignIn -TransportArgs @{ Extra = @('Directory.AccessAsUser.All', 'User.ReadWrite.All') }
        $r = Invoke-SignIn -S $s
        $r.refusal | Should -BeNullOrEmpty
        @($r.lines | Where-Object { $_ -match '2 beyond the ones asked for' }).Count | Should -Be 1
        $s.provider.Scopes | Should -Be @('Policy.Read.All')
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.signin_extra_scopes = @('Directory.AccessAsUser.All') }
        (Invoke-Bootstrap -World $w).exit | Should -Be 0
    }
}

Describe 'check 5: the fakes tell the truth about the Azure CLI''s scopes' {
    It 'the fixture holds the published Azure CLI Graph scope set, marked as published, not read from our tenant, and the fake az token uses exactly it' {
        $fx = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures' 'live-clients' 'az-cli-graph-scopes.json') -Raw | ConvertFrom-Json
        @($fx.scopes) | Should -Be @('AuditLog.Read.All', 'Directory.AccessAsUser.All', 'email', 'Group.ReadWrite.All', 'openid', 'profile', 'User.ReadWrite.All')
        $fx.source | Should -Match 'published, not read from our tenant'
        $fx.source | Should -Match 'chuvash\.eu/2025/azure-cli-token'
        $null = New-TestWorld
        @((Read-FakeState).az_scopes) | Should -Be @($fx.scopes)
        $az = New-FakeAzSignIn -TenantId $T -Oid $Oid
        @(Get-TokenScopes -Token $az.Token) | Should -Be @($fx.scopes)
    }
    It 'twin (this bug): with the OLD wiring (the az token for the operator) breakglass refuses scope-missing' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.signin_mode = 'az' }
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'scope-missing'
        $r.output | Should -Match 'Group\.Read\.All'
    }
    It 'twin (this bug): with the OLD wiring the fence refuses scope-missing on a licensed tenant' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.signin_mode = 'az' }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'scope-missing'
        $r.output | Should -Match 'Policy\.Read\.All'
    }
    It 'with the new wiring both pass on the fakes' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb 'breakglass' -Values $w.values).exit | Should -Be 0
        (Invoke-Bootstrap -World $w).exit | Should -Be 0
    }
}

Describe 'check 6 (differential): every other call still asks az; no browser without the licence; one sign-in with it' {
    It 'a full fake bootstrap on the bare world (no licence) makes the recorded pre-J12 request list in order, every one on the CLI token (graph or arm), the two MOVED Conditional Access reads not made, and opens no browser' {
        $before = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures' 'bootstrap-calls-before-j12.txt') | Where-Object { $_ -and -not $_.StartsWith('#') })
        $expected = @($before | Where-Object { -not $_.StartsWith('MOVED ') })
        $moved = @($before | Where-Object { $_.StartsWith('MOVED ') })
        $moved.Count | Should -Be 2
        $w = New-TestWorld -Bare
        (Invoke-Bootstrap -World $w).exit | Should -Be 0
        $s = Read-FakeState
        $calls = @($s.token_calls)
        @($calls | ForEach-Object { ($_ -split ' ', 2)[1] -replace '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}', '<guid>' }) | Should -Be $expected
        @($calls | Where-Object { -not ($_ -like 'graph *' -or $_ -like 'arm *') }).Count | Should -Be 0
        @($calls | Where-Object { $_ -like 'graph_operator *' }).Count | Should -Be 0
        $s.signin_count | Should -Be 0
        @($s.calls | Where-Object { $_ -like 'browser sign-in*' }).Count | Should -Be 0
    }
    It 'with the licence: exactly one browser sign-in for the whole run, used only for the Conditional Access paths; a second run and -EnableFence each sign in once' {
        $w = New-TestWorld
        (Invoke-Bootstrap -World $w).exit | Should -Be 0
        $s = Read-FakeState
        $s.signin_count | Should -Be 1
        @($s.calls | Where-Object { $_ -like 'browser sign-in: stamp bootstrap *' }).Count | Should -Be 1
        $op = @($s.token_calls | Where-Object { $_ -like 'graph_operator *' })
        $op.Count | Should -BeGreaterOrEqual 4
        foreach ($c in $op) { $c | Should -Match ' https://graph\.microsoft\.com/v1\.0/identity/conditionalAccess/' }
        @($s.token_calls | Where-Object { $_ -like 'graph *identity/conditionalAccess*' }).Count | Should -Be 0
        Edit-FakeState { param($s) $s.signin_count = 0; $s.calls = @() }
        (Invoke-Bootstrap -World $w).exit | Should -Be 0
        (Read-FakeState).signin_count | Should -Be 1
        Edit-FakeState { param($s) $s.signin_count = 0 }
        $phrase = [string] (Get-StampData 'confirmations').phrases.enable_identity_fence
        $r = Invoke-Bootstrap -World $w -Typed @($phrase) -ExtraArgs @('-EnableFence')
        $r.exit | Should -Be 0 -Because $r.output
        (Read-FakeState).signin_count | Should -Be 1
    }
}

Describe 'check 7: nothing secret leaks' {
    It 'the code, the verifier and both tokens never appear in the output, the log or a refusal; the authorize URL is printed' {
        $s = New-TestSignIn -TransportArgs @{ Extra = @('User.ReadWrite.All') }
        $r = Invoke-SignIn -S $s
        $r.refusal | Should -BeNullOrEmpty
        $all = ($r.lines + @(Get-StampLogLines)) -join "`n"
        $all | Should -Match "login\.microsoftonline\.com/$T/oauth2/v2\.0/authorize\?"
        foreach ($secret in @($s.shared.code, $s.shared.verifier, $s.shared.access_token, $s.shared.id_token)) {
            $secret | Should -Not -BeNullOrEmpty
            $all.Contains($secret) | Should -BeFalse
        }
        $all | Should -Not -Match 'eyJ[A-Za-z0-9_-]{20,}\.'
        foreach ($mode in 'wrong-state', 'error', 'get-code') {
            $t = New-TestSignIn -BrowserMode $mode
            $x = Invoke-SignIn -S $t
            ($x.lines -join "`n").Contains($t.shared.code) | Should -BeFalse
        }
    }
}

Describe 'check 8: the operator is told first, in words from data, and the end of the run names the consent' {
    It 'the text before the browser names the verb, the tenant, each permission, the client display name, the consent warning and the URL to paste' {
        $s = New-TestSignIn -Scopes @('Policy.Read.All', 'Policy.ReadWrite.ConditionalAccess') -Verb 'stamp bootstrap'
        $r = Invoke-SignIn -S $s
        $text = $r.lines -join "`n"
        $text | Should -Match 'stamp bootstrap needs a Microsoft Graph sign-in of your own'
        $text | Should -Match "Tenant: $T"
        $text | Should -Match '    Policy\.Read\.All'
        $text | Should -Match '    Policy\.ReadWrite\.ConditionalAccess'
        $text | Should -Match 'Microsoft Graph Command Line Tools'
        $text | Should -Match "Do NOT tick 'Consent on behalf of your organization'"
        $text | Should -Match 'the consent you give stays in the tenant until you remove it' -Because 'it is said before the operator consents, not only after'
        $text | Should -Match 'paste this address'
        $text.Contains($s.shared.url) | Should -BeTrue
        $idx = $text.IndexOf('needs a Microsoft Graph sign-in'); $idx | Should -BeLessThan ($text.IndexOf('operator sign-in: accepted'))
    }
    It 'the end of a run that signed in says the consent stays in the tenant and where to remove it (Learn cited); a run that did not sign in says nothing of it; the README says the same' {
        $w = New-TestWorld
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 0
        $r.output | Should -Match 'stays in the tenant after this run'
        $r.output | Should -Match 'without a new prompt'
        $r.output | Should -Match 'manage-application-permissions'
        $w2 = New-TestWorld -Bare
        (Invoke-Bootstrap -World $w2).output | Should -Not -Match 'stays in the tenant'
        $readme = Get-Content -LiteralPath (Join-Path $RepoRoot 'README.md') -Raw
        $readme | Should -Match 'Microsoft Graph Command Line Tools'
        $readme | Should -Match 'manage-application-permissions'
        $readme | Should -Match 'Consent on behalf of your organization'
    }
}

Describe 'the consent is named whenever it was given, also when the sign-in is then refused' {
    It 'Consented() follows the answer, not the acceptance: true after an oid, nonce or token-endpoint refusal; false when no code came back' {
        foreach ($a in @{ EditAccess = { param($c) $c['oid'] = '88888888-8888-8888-8888-888888888888' } }, @{ EditId = { param($c) $c['nonce'] = 'replayed' } }, @{ TokenStatus = 400 }) {
            $s = New-TestSignIn -TransportArgs $a
            (Invoke-SignIn -S $s).refusal | Should -Not -BeNullOrEmpty
            $s.provider.Count() | Should -Be 0
            $s.provider.Consented() | Should -BeTrue
        }
        foreach ($mode in 'error', 'wrong-state') {
            $s = New-TestSignIn -BrowserMode $mode
            $null = Invoke-SignIn -S $s
            $s.provider.Consented() | Should -BeFalse
        }
        $s = New-TestSignIn -AzServicePrincipal
        $null = Invoke-SignIn -S $s
        $s.provider.Consented() | Should -BeFalse -Because 'no browser opened'
    }
    It 'stamp breakglass: consent, then another account: refused, and the end of the run still says the consent stays and how to remove it' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.signin_other_account = $true }
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'signin-account-mismatch'
        $r.output | Should -Match 'stays in the tenant after this run'
        $r.output | Should -Match 'manage-application-permissions'
    }
    It 'the S3 spike: the same after a refusal, and it still fails' {
        $w = New-TestWorld
        $saved = $env:STAMP_FAKE_CLIENTS
        try { $env:STAMP_FAKE_CLIENTS = $null; $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $RepoRoot 's3-spike' 'Test-S3OperatorSignIn.ps1') -Values $w.values -Seams (Join-Path $PSScriptRoot 'fakes' 'OperatorSignInSeamsOtherAccount.ps1') 2>&1 | ForEach-Object { "$_" }; $code = $LASTEXITCODE }
        finally { $env:STAMP_FAKE_CLIENTS = $saved }
        $text = $out -join "`n"
        $code | Should -Be 1 -Because $text
        $text | Should -Match 'S3 FAIL refused .*signin-account-mismatch'
        $text | Should -Match 'stays in the tenant after this run'
    }
}

Describe 'check 9: s3-spike/Test-S3OperatorSignIn.ps1 offline, through the same seams' {
    It 'signs in with Policy.Read.All only, prints the scope names, the tid and appid results and the policy COUNT, PASS per step, exit 0; never a token' {
        $w = New-TestWorld
        $pwsh = (Get-Process -Id $PID).Path
        $saved = $env:STAMP_FAKE_CLIENTS
        try { $env:STAMP_FAKE_CLIENTS = $null; $out = & $pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 's3-spike' 'Test-S3OperatorSignIn.ps1') -Values $w.values -Seams (Join-Path $PSScriptRoot 'fakes' 'OperatorSignInSeams.ps1') 2>&1 | ForEach-Object { "$_" }; $code = $LASTEXITCODE }
        finally { $env:STAMP_FAKE_CLIENTS = $saved }
        $text = $out -join "`n"
        $code | Should -Be 0 -Because $text
        $text | Should -Match 'S3 PASS scopes .*Policy\.Read\.All'
        $text | Should -Match 'S3 PASS tenant .*11111111-2222-3333-4444-555555555555'
        $text | Should -Match 'S3 PASS client .*14d82eec-204b-4c2f-b7e8-296a70dab67e'
        $text | Should -Match 'S3 PASS policies .*: 3 '
        $text | Should -Match 'S3 PASS signins .*: 1 '
        $text | Should -Match 'asking for Policy\.Read\.All only'
        $text | Should -Not -Match 'Policy\.ReadWrite'
        $text | Should -Not -Match 'eyJ[A-Za-z0-9_-]{20,}\.'
        $text | Should -Match 'S3: PASS'
    }
    It 'twin: a seams file outside tests/pester/fakes is refused by name and exits non-zero; a missing values file exits non-zero' {
        $w = New-TestWorld
        $pwsh = (Get-Process -Id $PID).Path
        $saved = $env:STAMP_FAKE_CLIENTS
        try {
            $env:STAMP_FAKE_CLIENTS = $null
            $out = & $pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 's3-spike' 'Test-S3OperatorSignIn.ps1') -Values $w.values -Seams (Join-Path $w.root 'seams.ps1') 2>&1 | ForEach-Object { "$_" }
            $LASTEXITCODE | Should -Not -Be 0
            ($out -join "`n") | Should -Match 'seams-outside-fakes'
        } finally { $env:STAMP_FAKE_CLIENTS = $saved }
        $out2 = & $pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 's3-spike' 'Test-S3OperatorSignIn.ps1') -Values $w.values -Seams (Join-Path $PSScriptRoot 'fakes' 'OperatorSignInSeams.ps1') 2>&1 | ForEach-Object { "$_" }
        $LASTEXITCODE | Should -Not -Be 0 -Because 'with STAMP_FAKE_CLIENTS set the spike refuses by name: it runs the live seam only'
        ($out2 -join "`n") | Should -Match 'fakes-set'
    }
}

Describe 'check 11 (unit): the bootstrap client matches URL prefixes on the parsed scheme, host and port, then the path; longest prefix wins' {
    BeforeAll { $script:BR = Get-StampData 'bootstrap-client' }
    It 'Graph under v1.0 is graph; the Conditional Access paths are graph_operator (the longest prefix); ARM is arm' {
        Resolve-BootstrapResource -Url 'https://graph.microsoft.com/v1.0/organization' -Rules $BR | Should -Be 'graph'
        Resolve-BootstrapResource -Url 'https://graph.microsoft.com/v1.0/subscribedSkus' -Rules $BR | Should -Be 'graph'
        Resolve-BootstrapResource -Url 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/policies' -Rules $BR | Should -Be 'graph_operator'
        Resolve-BootstrapResource -Url 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/namedLocations?$top=5' -Rules $BR | Should -Be 'graph_operator'
        Resolve-BootstrapResource -Url 'https://graph.microsoft.com:443/v1.0/identity/conditionalAccess/policies/abc' -Rules $BR | Should -Be 'graph_operator' -Because 'the default port, written out, is the same port'
        Resolve-BootstrapResource -Url 'https://management.azure.com/subscriptions/x' -Rules $BR | Should -Be 'arm'
    }
    It 'twin: a host such as graph.microsoft.com.evil.example refuses; so do another scheme, another port, a path outside v1.0 and a relative URL' {
        foreach ($bad in 'https://graph.microsoft.com.evil.example/v1.0/organization', 'http://graph.microsoft.com/v1.0/organization', 'https://graph.microsoft.com:8443/v1.0/organization', 'https://graph.microsoft.com/beta/organization', 'https://evil.example/https://graph.microsoft.com/v1.0/', '/v1.0/organization', 'https://graph.microsoft.com/v1.0x/organization') {
            ({ Resolve-BootstrapResource -Url $bad -Rules $BR } | Should -Throw -PassThru).Exception.Reason | Should -Be 'bootstrap-url'
        }
    }
    It 'the fake resolves with the same function, so the fake and the live client cannot disagree' {
        $null = New-TestWorld
        Resolve-FakeBootstrapResource -Url 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/policies' | Should -Be 'graph_operator'
        Resolve-FakeBootstrapResource -Url 'https://graph.microsoft.com/v1.0/me' | Should -Be 'graph'
    }
}
