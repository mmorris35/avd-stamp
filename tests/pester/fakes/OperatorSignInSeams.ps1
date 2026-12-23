# Scripted seams for the operator's own Graph sign-in (J12): a fake browser that answers the loopback listener the way a real
# browser would (a form POST to the redirect_uri, from another thread), a fake token endpoint on the one transport, and a fake
# Azure CLI. Used by tests/pester/OperatorSignIn.Tests.ps1 and, through -Seams, by s3-spike/Test-S3OperatorSignIn.ps1's offline
# test. Every token here is built at run time (no token-shaped literal in the tree) and is unsigned: the lib reads claims only.
Set-StrictMode -Version Latest

function New-FakeSignInJwt {
    param([Parameter(Mandatory)][hashtable] $Claims)
    $h = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes('{"alg":"RS256","typ":"JWT"}'))
    $p = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes(($Claims | ConvertTo-Json -Compress)))
    return "$h.$p.$(ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes('signature-' + [guid]::NewGuid().ToString('N'))))"
}

function New-FakeSignInShared {
    # The hashtable the browser, the token endpoint and the test share: what the browser saw (nonce, redirect_uri), what the
    # endpoint minted (tokens), what the listener answered (status lines), whether a browser was opened at all.
    return [hashtable]::Synchronized(@{ opened = $false; nonce = $null; redirect_uri = $null; url = $null; lines = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new()); done = $false; error = $null; access_token = $null; id_token = $null; verifier = $null; code = "fake-authorization-code-$([guid]::NewGuid().ToString('N'))"; token_calls = 0; ps = $null })
}

$script:FakeBrowserScript = {
    # Runs in its own runspace: the browser's side of the redirect. Mode decides what it sends.
    param($Url, $Mode, $Shared, $MaxBody)
    function Send-Raw { param([string] $Address, [int] $Port, [string] $Text)
        $c = [System.Net.Sockets.TcpClient]::new($(if ($Address.Contains(':')) { [System.Net.Sockets.AddressFamily]::InterNetworkV6 } else { [System.Net.Sockets.AddressFamily]::InterNetwork }))
        try {
            $c.Connect([System.Net.IPAddress]::Parse($Address), $Port)
            $s = $c.GetStream(); $s.ReadTimeout = 5000
            $b = [Text.Encoding]::UTF8.GetBytes($Text); $s.Write($b, 0, $b.Length); $s.Flush()
            $r = [System.IO.StreamReader]::new($s)
            return [string] $r.ReadLine()
        } finally { $c.Close() }
    }
    try {
        Start-Sleep -Milliseconds 150
        $q = @{}
        foreach ($pair in (([uri] $Url).Query.TrimStart('?') -split '&')) { $i = $pair.IndexOf('='); $q[[System.Net.WebUtility]::UrlDecode($pair.Substring(0, $i))] = [System.Net.WebUtility]::UrlDecode($pair.Substring($i + 1)) }
        $Shared.nonce = $q['nonce']; $Shared.redirect_uri = $q['redirect_uri']
        $port = ([uri] $q['redirect_uri']).Port
        $state = $q['state']
        $post = { param([string] $Body, [int] $Length = -1) if ($Length -lt 0) { $Length = [Text.Encoding]::UTF8.GetByteCount($Body) }; "POST / HTTP/1.1`r`nHost: localhost:$port`r`nContent-Type: application/x-www-form-urlencoded`r`nContent-Length: $Length`r`nConnection: close`r`n`r`n$Body" }
        $enc = { param([string] $v) [uri]::EscapeDataString($v) }
        $valid = "code=$(& $enc $Shared.code)&state=$(& $enc $state)&session_state=$(& $enc ([guid]::NewGuid().ToString()))"
        switch ($Mode) {
            'valid' { $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port (& $post $valid))) }
            'valid-v6' { $null = $Shared.lines.Add((Send-Raw '::1' $port (& $post $valid))) }
            'wrong-state' { $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port (& $post "code=$(& $enc $Shared.code)&state=not-the-state"))) }
            'missing-state' { $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port (& $post "code=$(& $enc $Shared.code)"))) }
            'get-code' { $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port "GET /?code=$(& $enc $Shared.code)&state=$(& $enc $state) HTTP/1.1`r`nHost: localhost:$port`r`nConnection: close`r`n`r`n")) }
            'error' { $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port (& $post "error=access_denied&error_description=AADSTS65004%3A+User+declined+to+consent+to+access+the+app.&state=$(& $enc $state)"))) }
            'error-wrong-state' { $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port (& $post "error=access_denied&error_description=should+never+be+read&state=other"))) }
            'favicon-then-valid' {
                $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port "GET /favicon.ico HTTP/1.1`r`nHost: localhost:$port`r`nConnection: close`r`n`r`n"))
                $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port "OPTIONS / HTTP/1.1`r`nHost: localhost:$port`r`nConnection: close`r`n`r`n"))
                $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port (& $post $valid)))
            }
            'too-large' { $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port (& $post 'code=x' ($MaxBody + 1)))) }
            'second-post' {
                $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port (& $post $valid)))
                Start-Sleep -Milliseconds 300
                try { $null = $Shared.lines.Add((Send-Raw '127.0.0.1' $port (& $post $valid))) }
                catch { $e = $_.Exception; while ($null -ne $e.InnerException -and $e -isnot [System.Net.Sockets.SocketException]) { $e = $e.InnerException }; $null = $Shared.lines.Add("second: $($e.GetType().Name)") }
            }
            'silent' { }
        }
    } catch { $Shared.error = "$($_.Exception.GetType().Name): $($_.Exception.Message)" }
    finally { $Shared.done = $true }
}

function New-FakeBrowser {
    # A -Browser script block for the provider: records the URL, then answers from a runspace in the given mode.
    param([Parameter(Mandatory)][string] $Mode, [Parameter(Mandatory)][hashtable] $Shared, [int] $MaxBody = 65536)
    $script = $script:FakeBrowserScript.ToString()
    $mode = $Mode; $shared = $Shared; $maxBody = $MaxBody   # locals the closure carries (the analyzer cannot see into it)
    return {
        param([string] $Url)
        $shared.opened = $true
        $shared.url = $Url
        $ps = [powershell]::Create()
        $null = $ps.AddScript($script).AddParameters(@{ Url = $Url; Mode = $mode; Shared = $shared; MaxBody = $maxBody })
        $shared.ps = $ps
        $null = $ps.BeginInvoke()
    }.GetNewClosure()
}

function Wait-FakeBrowser {
    param([Parameter(Mandatory)][hashtable] $Shared, [int] $Seconds = 5)
    if (-not $Shared.opened) { return }
    $until = [datetime]::UtcNow.AddSeconds($Seconds)
    while (-not $Shared.done -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 50 }
    if ($null -ne $Shared.ps) { try { $Shared.ps.Dispose() } catch { $null = $_ } }
}

function New-FakeAzSignIn {
    # The az token provider's surface (Get('graph')): the Azure CLI's Graph token with its FIXED scope set (the fixture) for
    # a user (oid, scp) or, with -ServicePrincipal, an app-only token (roles, no scp).
    param([Parameter(Mandatory)][string] $TenantId, [Parameter(Mandatory)][string] $Oid, [switch] $ServicePrincipal, [switch] $NotJwt)
    $fixture = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'fixtures' 'live-clients' 'az-cli-graph-scopes.json') -Raw | ConvertFrom-Json
    $claims = @{ aud = 'https://graph.microsoft.com'; tid = $TenantId; oid = $Oid; appid = [string] $fixture.client_id; ver = '1.0' }
    if ($ServicePrincipal) { $claims['roles'] = @('Application.Read.All'); $claims['idtyp'] = 'app' } else { $claims['scp'] = (@($fixture.scopes) -join ' ') }
    $token = if ($NotJwt) { 'not-a-jwt' } else { New-FakeSignInJwt -Claims $claims }
    $az = [pscustomobject]@{ kind = 'fake-az'; Token = $token; Calls = [System.Collections.Generic.List[string]]::new() }
    $az | Add-Member -MemberType ScriptMethod -Name Get -Value { param([string] $Resource) $this.Calls.Add($Resource); return $this.Token }
    return $az
}

function New-FakeSignInTransport {
    <#
      .SYNOPSIS
      The one transport, scripted: the code-for-token POST answers with an access token and an id token built from the request
      (tid, oid, appid = client_id, scp = the Graph scopes asked for, short names, minus -Denied plus -Extra; oid and tid only
      when profile was asked for, as Learn says); GET .../identity/conditionalAccess/policies answers -Policies rows. -EditAccess
      and -EditId change the claims (the twins). Records every call. Returns @{ Transport; Calls }.
    #>
    param([Parameter(Mandatory)][string] $TenantId, [Parameter(Mandatory)][string] $Oid, [Parameter(Mandatory)][hashtable] $Shared, [string[]] $Denied = @(), [string[]] $Extra = @(), [scriptblock] $EditAccess, [scriptblock] $EditId, [switch] $OmitIdToken, [switch] $AccessNotJwt, [int] $TokenStatus = 200, [object[]] $Policies = @())
    $rules = Get-StampData 'operator-signin'
    $rec = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new() }
    $jwt = ${function:New-FakeSignInJwt}   # a closure resolves no function of this file by name; the builder travels as a variable
    # Locals the closure carries (the analyzer cannot see a parameter used inside a closure).
    $tenant = $TenantId; $oid = $Oid; $shared = $Shared; $denied = @($Denied); $extra = @($Extra); $editAccess = $EditAccess; $editId = $EditId
    $omitId = [bool] $OmitIdToken; $accessNotJwt = [bool] $AccessNotJwt; $tokenStatus = $TokenStatus; $policies = @($Policies)
    $transport = {
        param($Request)
        $headers = @{}; foreach ($k in @($Request.headers.Keys)) { $headers[[string] $k] = [string] $Request.headers[$k] }
        $rec.Calls.Add([pscustomobject]@{ method = $Request.method; url = $Request.url; body = $Request.body; headers = $headers })
        if ($Request.method -eq 'POST' -and $Request.url -like 'https://login.microsoftonline.com/*/oauth2/v2.0/token') {
            $shared.token_calls++
            $form = @{}
            foreach ($pair in (([string] $Request.body) -split '&')) { $i = $pair.IndexOf('='); $form[[System.Net.WebUtility]::UrlDecode($pair.Substring(0, $i))] = [System.Net.WebUtility]::UrlDecode($pair.Substring($i + 1)) }
            $shared.verifier = $form['code_verifier']
            if ($tokenStatus -ne 200) { return [ordered]@{ status = $tokenStatus; headers = @{}; body = '{"error":"invalid_grant","error_description":"AADSTS70000: fake refusal"}' } }
            $asked = @(([string] $form['scope']) -split ' ' | Where-Object { $_ })
            $hasProfile = $asked -ccontains 'profile'
            $short = @($asked | Where-Object { $_.StartsWith([string] $rules.scope_prefix) } | ForEach-Object { $_.Substring(([string] $rules.scope_prefix).Length) } | Where-Object { $_ -cnotin $denied }) + $extra + @($asked | Where-Object { $_ -in @('openid', 'profile', 'email') })
            $access = @{ aud = 'https://graph.microsoft.com'; appid = [string] $form['client_id']; scp = ($short -join ' '); ver = '1.0'; exp = 4102444800 }
            $id = @{ aud = [string] $form['client_id']; nonce = [string] $shared.nonce; ver = '2.0'; iss = "https://login.microsoftonline.com/$tenant/v2.0" }
            if ($hasProfile) { $access['tid'] = $tenant; $access['oid'] = $oid; $id['tid'] = $tenant; $id['oid'] = $oid }
            if ($editAccess) { & $editAccess $access }
            if ($editId) { & $editId $id }
            $shared.access_token = if ($accessNotJwt) { 'opaque-access-token-' + [guid]::NewGuid().ToString('N') } else { & $jwt -Claims $access }
            $shared.id_token = & $jwt -Claims $id
            $body = [ordered]@{ token_type = 'Bearer'; expires_in = 3599; scope = ($asked -join ' '); access_token = $shared.access_token }
            if (-not $omitId) { $body['id_token'] = $shared.id_token }
            return [ordered]@{ status = 200; headers = @{}; body = ($body | ConvertTo-Json -Compress) }
        }
        if ($Request.method -eq 'GET' -and $Request.url -like 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/policies*') {
            return [ordered]@{ status = 200; headers = @{}; body = ([ordered]@{ value = $policies } | ConvertTo-Json -Compress -Depth 8) }
        }
        throw "fake sign-in transport: no route for $($Request.method) $($Request.url)"
    }.GetNewClosure()
    return @{ Transport = $transport; Calls = $rec.Calls }
}

function New-S3Seams {
    # s3-spike/Test-S3OperatorSignIn.ps1 -Seams: the three seams of New-StampClients, scripted for a happy read-only run.
    param([Parameter(Mandatory)][hashtable] $Values)
    $tenant = [string] $Values['tenant_id']
    $oid = '77777777-7777-7777-7777-777777777777'
    $shared = New-FakeSignInShared
    $az = New-FakeAzSignIn -TenantId $tenant -Oid $oid
    $azJson = ([ordered]@{ accessToken = $az.Token; expires_on = 4102444800; tokenType = 'Bearer' } | ConvertTo-Json -Compress)
    $t = New-FakeSignInTransport -TenantId $tenant -Oid $oid -Shared $shared -Policies @(@{ id = 'p1'; displayName = 'one' }, @{ id = 'p2'; displayName = 'two' }, @{ id = 'p3'; displayName = 'three' })
    return @{
        Transport = $t.Transport
        AzInvoker = { param([string[]] $Arguments) $shared.az_arguments = @($Arguments); [pscustomobject]@{ exit = 0; stdout = $azJson; stderr = '' } }.GetNewClosure()
        Browser   = New-FakeBrowser -Mode 'valid' -Shared $shared
        Shared    = $shared
    }
}
