# The operator's own interactive Microsoft Graph sign-in (J12; design v1m sections 1, 3.1, 18.4 NB3/NB5). The Azure CLI's
# Graph token has a FIXED scope set that lacks every scope break-glass and the identity fence need, so the work the CLI
# cannot do gets one browser sign-in of its own: OAuth 2.0 authorization code with PKCE (S256), the PUBLIC client data names
# (Microsoft Graph Command Line Tools; no secret, no app registration), the system browser, redirect_uri
# http://localhost:<random port> (no trailing slash; the same string in both requests), response_mode form_post, prompt
# select_account. Every parameter, text and bound is data/operator-signin.json. The code-for-token POST goes through the one
# transport (lib/clients/Http.ps1); the token lives in memory for the run (no offline_access, no refresh token, no file).
# The listener is a raw TcpListener on 127.0.0.1 and ::1 (not HttpListener: on Windows that needs an HTTP.sys URL
# reservation or administrator rights; a plain loopback socket needs neither). Nothing here prints the code, the verifier or
# a token: refusals name the cause only.
#
# What this file reads, and who can edit it (rule 7):
#   data/operator-signin.json, data/breakglass.json, data/identity-fence.json   reviewed pull request only
#   the operator's values file (tenant_id)                                      the operator
#   the Azure CLI's Graph token (oid, scp: who is signed in, and that it is a user)   the operator's own az login
#   the browser's POST to the loopback listener                                 the operator's own machine
Set-StrictMode -Version Latest

function Get-OperatorSignInRules { return (Get-StampData 'operator-signin') }

function New-SignInRandomString {
    # Cryptographically random bytes as base64url (RFC 7636 verifier alphabet). Never logged.
    param([Parameter(Mandatory)][int] $Bytes)
    $b = [byte[]]::new($Bytes)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($b)
    return (ConvertTo-Base64Url $b)
}

function Get-PkceChallenge {
    # S256: BASE64URL(SHA256(ASCII(verifier))) (RFC 7636 section 4.2).
    param([Parameter(Mandatory)][string] $Verifier)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return (ConvertTo-Base64Url ($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($Verifier)))) } finally { $sha.Dispose() }
}

function Get-OperatorSignInScopes {
    <#
      .SYNOPSIS
      Scope SELECTION, from data only, by what the verb MAY do in this run, decided before the first call (there is one
      sign-in and its first call is a read): breakglass asks for discover, method_read and role_read, plus create with
      -Create (data/breakglass.json delegated_scopes); bootstrap, which may create the fence or switch it on, asks for the
      fence's read and write sets; fence-read (the S3 spike) asks for the read set only (data/identity-fence.json
      delegated_scopes). Callers wrap the result in @().
    #>
    param([Parameter(Mandatory)][ValidateSet('breakglass', 'bootstrap', 'fence-read')][string] $Verb, [switch] $Create)
    $rows = @()
    switch ($Verb) {
        'breakglass' {
            $bg = (Get-StampData 'breakglass').delegated_scopes
            $rows = @($bg.discover) + @($bg.method_read) + @($bg.role_read)
            if ($Create) { $rows += @($bg.create) }
        }
        'bootstrap' { $f = (Get-StampData 'identity-fence').delegated_scopes; $rows = @($f.read) + @($f.write) }
        'fence-read' { $rows = @((Get-StampData 'identity-fence').delegated_scopes.read) }
    }
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($r in $rows) { $s = [string] (Get-LiveField $r 'scope'); if ($s -and -not $out.Contains($s)) { $out.Add($s) } }
    return @($out.ToArray())
}

function New-OperatorSignInRequest {
    <#
      .SYNOPSIS
      The authorize URL and the per-sign-in secrets: @{ url; state; nonce; verifier; redirect_uri; scopes; scope }. The tenant
      is the values file's id (never common); the scopes are exactly the ones asked for, fully qualified, plus the data
      openid scopes; a data refused scope (offline_access) refuses by name. state, nonce and verifier are fresh every call.
    #>
    param([Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $TenantId, [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Scopes, [Parameter(Mandatory)][int] $Port)
    if ($TenantId -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { throw (New-Refusal 'tenant-id-shape' "refused: tenant_id '$TenantId' is not a lowercase GUID; the sign-in names the tenant, never 'common'") }
    if ($Scopes.Count -eq 0) { throw (New-Refusal 'signin-scopes-empty' 'refused: no delegated scope was asked for; the sign-in asks for exactly what the verb needs (data)') }
    foreach ($s in $Scopes) {
        if ([string] $s -in @($Rules.refused_scopes)) { throw (New-Refusal 'signin-scope-refused' "refused: scope '$s' is never asked for (data/operator-signin.json refused_scopes): the token lives in memory for this run only") }
    }
    $full = [System.Collections.Generic.List[string]]::new()
    foreach ($s in $Scopes) { $q = "$($Rules.scope_prefix)$s"; if (-not $full.Contains($q)) { $full.Add($q) } }
    foreach ($s in @($Rules.openid_scopes)) { if (-not $full.Contains([string] $s)) { $full.Add([string] $s) } }
    if ($Port -lt 1 -or $Port -gt 65535) { throw (New-Refusal 'signin-port' "refused: listener port $Port is not valid") }
    $redirect = "$($Rules.redirect.scheme)://$($Rules.redirect.host):$Port"
    if ([bool] $Rules.redirect.trailing_slash) { $redirect += '/' }
    $verifier = New-SignInRandomString -Bytes ([int] $Rules.verifier_bytes)
    $state = New-SignInRandomString -Bytes ([int] $Rules.state_bytes)
    $nonce = New-SignInRandomString -Bytes ([int] $Rules.nonce_bytes)
    $scope = $full -join ' '
    $query = @(
        "client_id=$([uri]::EscapeDataString([string] $Rules.client_id))",
        "response_type=$([uri]::EscapeDataString([string] $Rules.response_type))",
        "redirect_uri=$([uri]::EscapeDataString($redirect))",
        "response_mode=$([uri]::EscapeDataString([string] $Rules.response_mode))",
        "scope=$([uri]::EscapeDataString($scope))",
        "state=$([uri]::EscapeDataString($state))",
        "nonce=$([uri]::EscapeDataString($nonce))",
        "prompt=$([uri]::EscapeDataString([string] $Rules.prompt))",
        "code_challenge=$([uri]::EscapeDataString((Get-PkceChallenge -Verifier $verifier)))",
        "code_challenge_method=$([uri]::EscapeDataString([string] $Rules.code_challenge_method))"
    ) -join '&'
    $url = ([string] $Rules.authorize_endpoint_template).Replace('{tenant_id}', $TenantId) + '?' + $query
    return @{ url = $url; state = $state; nonce = $nonce; verifier = $verifier; redirect_uri = $redirect; scopes = @($Scopes); scope = $scope }
}

function Start-SignInListener {
    # One random port, bound on every data loopback address that this host supports (127.0.0.1 always; ::1 when IPv6 is
    # there). The browser resolves localhost to either, so both answer. Returns @{ Port; Listeners; Addresses }.
    param([Parameter(Mandatory)] $Rules)
    $listeners = [System.Collections.Generic.List[object]]::new()
    $served = [System.Collections.Generic.List[string]]::new()
    $port = 0
    foreach ($a in @($Rules.listener.addresses)) {
        $ip = [System.Net.IPAddress]::Parse([string] $a)
        if (-not [System.Net.IPAddress]::IsLoopback($ip)) { throw (New-Refusal 'signin-bind-not-loopback' "refused: the sign-in listener binds loopback only; '$a' refused") }
        $l = [System.Net.Sockets.TcpListener]::new($ip, $port)
        try { $l.Start(1) } catch { if ($port -eq 0) { throw }; continue }   # the first bind must work; a second family may be absent
        $listeners.Add($l)
        $served.Add([string] $a)
        if ($port -eq 0) { $port = ([System.Net.IPEndPoint] $l.LocalEndpoint).Port }
    }
    if ($listeners.Count -eq 0) { throw (New-Refusal 'signin-listener' 'refused: the loopback listener could not be started') }
    return [pscustomobject]@{ Port = $port; Listeners = $listeners; Addresses = @($served.ToArray()); Stopped = $false }
}

function Stop-SignInListener {
    param([Parameter(Mandatory)] $Listener)
    if ($Listener.Stopped) { return }
    foreach ($l in @($Listener.Listeners)) { try { $l.Stop() } catch { $null = $_ } }
    $Listener.Stopped = $true
}

function Read-SignInHttpRequest {
    # One HTTP request from an accepted connection: @{ method; target; headers; body } or $null when nothing readable
    # arrived. The body is read up to max_body_bytes; a longer Content-Length is reported as too_large.
    param([Parameter(Mandatory)][System.Net.Sockets.TcpClient] $Client, [Parameter(Mandatory)] $Rules)
    $max = [int] $Rules.listener.max_body_bytes
    $stream = $Client.GetStream()
    $stream.ReadTimeout = [int] $Rules.listener.read_timeout_ms
    $buffer = [byte[]]::new(8192)
    $all = [System.IO.MemoryStream]::new()
    $headerEnd = -1
    while ($headerEnd -lt 0) {
        $n = try { $stream.Read($buffer, 0, $buffer.Length) } catch { 0 }
        if ($n -le 0) { break }
        $all.Write($buffer, 0, $n)
        if ($all.Length -gt ($max + 16384)) { break }
        $bytes = $all.ToArray()
        for ($i = 3; $i -lt $bytes.Length; $i++) { if ($bytes[$i - 3] -eq 13 -and $bytes[$i - 2] -eq 10 -and $bytes[$i - 1] -eq 13 -and $bytes[$i] -eq 10) { $headerEnd = $i + 1; break } }
    }
    if ($headerEnd -lt 0) { return $null }
    $bytes = $all.ToArray()
    $head = [Text.Encoding]::ASCII.GetString($bytes, 0, $headerEnd)
    $lines = $head -split "`r`n"
    $parts = $lines[0] -split ' '
    if ($parts.Count -lt 2) { return $null }
    $headers = @{}
    foreach ($h in $lines[1..($lines.Count - 1)]) { $idx = $h.IndexOf(':'); if ($idx -gt 0) { $headers[$h.Substring(0, $idx).Trim().ToLowerInvariant()] = $h.Substring($idx + 1).Trim() } }
    $length = 0
    if ($headers.ContainsKey('content-length')) { $null = [int]::TryParse([string] $headers['content-length'], [ref] $length) }
    if ($length -gt $max) { return @{ method = $parts[0]; target = $parts[1]; headers = $headers; body = ''; too_large = $true } }
    while (($bytes.Length - $headerEnd) -lt $length) {
        $n = try { $stream.Read($buffer, 0, $buffer.Length) } catch { 0 }
        if ($n -le 0) { break }
        $all.Write($buffer, 0, $n)
        $bytes = $all.ToArray()
    }
    $have = [math]::Min($length, $bytes.Length - $headerEnd)
    $body = if ($have -gt 0) { [Text.Encoding]::UTF8.GetString($bytes, $headerEnd, $have) } else { '' }
    return @{ method = $parts[0]; target = $parts[1]; headers = $headers; body = $body; too_large = $false }
}

function Write-SignInHttpResponse {
    param([Parameter(Mandatory)][System.Net.Sockets.TcpClient] $Client, [Parameter(Mandatory)][int] $Status, [AllowEmptyString()][string] $Html = '')
    $text = switch ($Status) { 200 { 'OK' } 400 { 'Bad Request' } 404 { 'Not Found' } 413 { 'Content Too Large' } default { 'Error' } }
    $body = [Text.Encoding]::UTF8.GetBytes($Html)
    $head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $Status $text`r`nContent-Type: text/html; charset=utf-8`r`nContent-Length: $($body.Length)`r`nConnection: close`r`nCache-Control: no-store`r`n`r`n")
    try { $s = $Client.GetStream(); $s.Write($head, 0, $head.Length); $s.Write($body, 0, $body.Length); $s.Flush() } catch { $null = $_ }
}

function ConvertFrom-SignInForm {
    # application/x-www-form-urlencoded (or a query string) as a hashtable of the first value per name.
    param([AllowNull()][AllowEmptyString()][string] $Text)
    $out = @{}
    foreach ($pair in @(([string] $Text) -split '&')) {
        if ([string]::IsNullOrEmpty($pair)) { continue }
        $idx = $pair.IndexOf('=')
        $k = [System.Net.WebUtility]::UrlDecode($(if ($idx -ge 0) { $pair.Substring(0, $idx) } else { $pair }))
        $v = [System.Net.WebUtility]::UrlDecode($(if ($idx -ge 0) { $pair.Substring($idx + 1) } else { '' }))
        if (-not $out.ContainsKey($k)) { $out[$k] = $v }
    }
    return $out
}

function Test-SignInStateEquals {
    param([AllowNull()][string] $Given, [Parameter(Mandatory)][string] $Expected)
    if ([string]::IsNullOrEmpty($Given)) { return $false }
    $a = [Text.Encoding]::UTF8.GetBytes($Given); $b = [Text.Encoding]::UTF8.GetBytes($Expected)
    return ($a.Length -eq $b.Length) -and [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals($a, $b)
}

function Wait-SignInResponse {
    <#
      .SYNOPSIS
      Waits on the listener for the browser's answer and returns @{ code }. The state is compared before anything else in
      the form is read, error included. Refused by name, nothing redeemed: a wrong or missing state (signin-state-mismatch),
      a GET carrying a code or an error (signin-code-in-query), an error answer (signin-error, its description printed,
      bounded), a body above the data bound (signin-body-too-large), no answer within the timeout (signin-timeout). A
      request that is none of these (a favicon GET, a preflight, an empty connection) gets 404 and the wait goes on. The
      listener is stopped on every path, so a second POST finds the port closed.
    #>
    param([Parameter(Mandatory)] $Listener, [Parameter(Mandatory)][string] $State, [Parameter(Mandatory)] $Rules, [int] $TimeoutSeconds = 0)
    if ($TimeoutSeconds -le 0) { $TimeoutSeconds = [int] $Rules.listener.timeout_seconds }
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    try {
        while ([datetime]::UtcNow -lt $deadline) {
            $client = $null
            foreach ($l in @($Listener.Listeners)) { if ($l.Pending()) { $client = $l.AcceptTcpClient(); break } }
            if ($null -eq $client) { Start-Sleep -Milliseconds 50; continue }
            try {
                $req = Read-SignInHttpRequest -Client $client -Rules $Rules
                if ($null -eq $req) { continue }   # an empty connection: dropped, keep waiting
                if ($req.too_large) { Write-SignInHttpResponse -Client $client -Status 413 -Html ([string] $Rules.listener.refused_html); throw (New-Refusal 'signin-body-too-large' "refused: the browser's answer is larger than $($Rules.listener.max_body_bytes) bytes (data/operator-signin.json listener.max_body_bytes); nothing redeemed") }
                $method = [string] $req.method
                $target = [string] $req.target
                $query = if ($target.Contains('?')) { ($target -split '\?', 2)[1] } else { '' }
                $queryForm = ConvertFrom-SignInForm -Text $query
                if ($method -ceq 'GET' -and ($queryForm.ContainsKey('code') -or $queryForm.ContainsKey('error'))) {
                    Write-SignInHttpResponse -Client $client -Status 400 -Html ([string] $Rules.listener.refused_html)
                    throw (New-Refusal 'signin-code-in-query' 'refused: the answer arrived as a GET query, not the form_post the request asked for; nothing redeemed')
                }
                if ($method -cne 'POST') { Write-SignInHttpResponse -Client $client -Status 404 -Html ''; continue }   # favicon, preflight, anything else: keep waiting
                $form = ConvertFrom-SignInForm -Text ([string] $req.body)
                if (-not (Test-SignInStateEquals -Given $(if ($form.ContainsKey('state')) { [string] $form['state'] } else { $null }) -Expected $State)) {
                    Write-SignInHttpResponse -Client $client -Status 400 -Html ([string] $Rules.listener.refused_html)
                    throw (New-Refusal 'signin-state-mismatch' 'refused: the answer carries a missing or different state; nothing in it was read and nothing redeemed')
                }
                if ($form.ContainsKey('error')) {
                    Write-SignInHttpResponse -Client $client -Status 400 -Html ([string] $Rules.listener.refused_html)
                    $desc = ([string] $(if ($form.ContainsKey('error_description')) { $form['error_description'] } else { '' })) -replace '\s+', ' ' -replace 'eyJ[A-Za-z0-9_.-]+', '<cut>'
                    $desc = $desc.Substring(0, [math]::Min($desc.Length, [int] $Rules.listener.error_description_max_chars))
                    throw (New-Refusal 'signin-error' "refused: the sign-in page answered error '$([string] $form['error'])': $desc")
                }
                $code = if ($form.ContainsKey('code')) { [string] $form['code'] } else { '' }
                if ([string]::IsNullOrWhiteSpace($code)) {
                    Write-SignInHttpResponse -Client $client -Status 400 -Html ([string] $Rules.listener.refused_html)
                    throw (New-Refusal 'signin-no-code' 'refused: the answer carries neither a code nor an error')
                }
                Write-SignInHttpResponse -Client $client -Status 200 -Html ([string] $Rules.listener.success_html)
                return @{ code = $code }
            }
            finally { try { $client.Close() } catch { $null = $_ } }
        }
        throw (New-Refusal 'signin-timeout' ("refused: " + ([string] $Rules.texts.timeout).Replace('{seconds}', [string] $TimeoutSeconds)))
    }
    finally { Stop-SignInListener -Listener $Listener }
}

function Request-OperatorSignInToken {
    # The code-for-token POST through the one transport, as the stamp's own token request goes. Returns the parsed JSON.
    param([Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $TenantId, [Parameter(Mandatory)][string] $Code, [Parameter(Mandatory)] $SignIn, [Parameter(Mandatory)][scriptblock] $Transport)
    $form = @(
        "client_id=$([uri]::EscapeDataString([string] $Rules.client_id))",
        "scope=$([uri]::EscapeDataString([string] $SignIn.scope))",
        "code=$([uri]::EscapeDataString($Code))",
        "redirect_uri=$([uri]::EscapeDataString([string] $SignIn.redirect_uri))",
        "grant_type=$([uri]::EscapeDataString([string] $Rules.grant_type))",
        "code_verifier=$([uri]::EscapeDataString([string] $SignIn.verifier))"
    ) -join '&'
    $url = ([string] $Rules.token_endpoint_template).Replace('{tenant_id}', $TenantId)
    $request = [ordered]@{ method = 'POST'; url = $url; headers = @{}; body = $form; content_type = 'application/x-www-form-urlencoded'; what = 'operator sign-in token request' }
    try { $response = & $Transport $request }
    catch { throw (New-Refusal 'signin-token-request-failed' "refused: the operator sign-in token request could not be sent: $($_.Exception.GetType().Name)") }
    finally { $request = $null; $form = $null }
    Assert-LiveNotRedirected -Response $response -What 'operator sign-in token request'
    $status = [int] $response.status
    if ($status -lt 200 -or $status -ge 300) { throw (New-Refusal 'signin-token-refused' "refused: the operator sign-in token request answered $status. Microsoft says: $(Get-TokenErrorText -Response $response)") }
    $j = ConvertFrom-LiveJson -Response $response -What 'operator sign-in token request'
    if ($null -eq $j) { throw (New-Refusal 'signin-token-shape' 'refused: the token response is empty') }
    return $j
}

function Get-AzSignInIdentity {
    # Who the Azure CLI is signed in as, from its own Graph token (read in memory, not kept): oid and tid. A token without scp is
    # not a user's (a service principal has no matching person): refused by name BEFORE any browser opens.
    param([Parameter(Mandatory)] $AzProvider)
    $token = $AzProvider.Get('graph')
    try {
        try { $decoded = ConvertFrom-Jwt -Jwt ([string] $token) } catch { throw (New-Refusal 'operator-token-shape' 'refused: the Azure CLI token is not a JWT; the signed-in account cannot be read') }
        $claims = $decoded.Claims
        $scp = [string] (Get-LiveField $claims 'scp')
        $oid = [string] (Get-LiveField $claims 'oid')
        if ([string]::IsNullOrWhiteSpace($scp)) { throw (New-Refusal 'operator-not-a-user' 'refused: the Azure CLI is signed in as a service principal (its token carries no scp), and the Graph sign-in needs the person behind the az login. az login as a user first') }
        if (-not (Test-Guid $oid)) { throw (New-Refusal 'operator-token-shape' 'refused: the Azure CLI token carries no oid; the signed-in account cannot be read') }
        return @{ oid = $oid; tid = [string] (Get-LiveField $claims 'tid') }
    } finally { $token = $null }
}

function Get-SignInClaimValue { param([AllowNull()] $Claims, [Parameter(Mandatory)][string[]] $Names) foreach ($n in $Names) { $v = [string] (Get-LiveField $Claims $n); if ($v) { return $v } }; return '' }

function Test-OperatorSignInToken {
    <#
      .SYNOPSIS
      Accepts the token response only when the access token's tid equals the values tenant_id, oid equals the az sign-in's,
      and appid (azp in a v2 token) equals data client_id, each its own named refusal; and the id token carries our nonce, aud
      equal to client_id and the same tid and oid. Returns @{ token; expires_at; scopes; extra } (scopes: scp, short names).
      Nothing here logs a token.
    #>
    param([Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $TenantId, [Parameter(Mandatory)][string] $ExpectedOid, [Parameter(Mandatory)][string] $Nonce, [Parameter(Mandatory)] $Response, [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $ScopesAsked)
    $token = [string] (Get-LiveField $Response 'access_token')
    $expiresIn = Get-LiveField $Response 'expires_in'
    if ([string]::IsNullOrWhiteSpace($token) -or $null -eq $expiresIn) { throw (New-Refusal 'signin-token-shape' 'refused: the token response carries no access_token or expires_in') }
    try { $access = ConvertFrom-Jwt -Jwt $token } catch { throw (New-Refusal 'operator-token-shape' 'refused: the operator token is not a JWT; its claims cannot be read') }
    $c = $access.Claims
    $tid = [string] (Get-LiveField $c 'tid')
    if ($tid -cne $TenantId) { throw (New-Refusal 'signin-tenant-mismatch' "refused: the signed-in account is in tenant '$tid', not the values file's tenant_id; nothing was called with it") }
    $oid = [string] (Get-LiveField $c 'oid')
    if ($oid -cne $ExpectedOid) { throw (New-Refusal 'signin-account-mismatch' 'refused: the account signed in to the browser is not the one behind the current az login (oid differs); pick that account, or az login as this one. Nothing was called with it') }
    $appid = Get-SignInClaimValue -Claims $c -Names @('appid', 'azp')
    if ($appid -cne [string] $Rules.client_id) { throw (New-Refusal 'signin-client-mismatch' "refused: the token was issued to client '$appid', not data client_id; nothing was called with it") }
    $idToken = [string] (Get-LiveField $Response 'id_token')
    if ([string]::IsNullOrWhiteSpace($idToken)) { throw (New-Refusal 'signin-id-token-missing' 'refused: the token response carries no id_token (openid was asked for)') }
    try { $id = ConvertFrom-Jwt -Jwt $idToken } catch { throw (New-Refusal 'signin-id-token-shape' 'refused: the id token is not a JWT') }
    $ic = $id.Claims
    if ([string] (Get-LiveField $ic 'nonce') -cne $Nonce) { throw (New-Refusal 'signin-nonce-mismatch' 'refused: the id token does not carry this sign-in''s nonce; nothing was called with the token') }
    if ([string] (Get-LiveField $ic 'aud') -cne [string] $Rules.client_id) { throw (New-Refusal 'signin-id-token-audience' 'refused: the id token''s aud is not data client_id') }
    if ([string] (Get-LiveField $ic 'tid') -cne $TenantId -or [string] (Get-LiveField $ic 'oid') -cne $ExpectedOid) { throw (New-Refusal 'signin-id-token-mismatch' 'refused: the id token''s tid or oid differs from the access token''s') }
    $scopes = @(([string] (Get-LiveField $c 'scp')) -split ' ' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $extra = @($scopes | Where-Object { $_ -cnotin $ScopesAsked -and $_ -cnotin @($Rules.openid_scopes) })
    return @{ token = $token; expires_at = (Get-TokenEpochNow) + [long] $expiresIn; scopes = $scopes; extra = @($extra); identity = @{ tid = $tid; oid = $oid; appid = $appid } }
}

function Show-OperatorSignInText {
    # The operator is told first, in words from data: which verb asks, the tenant, the permissions, the client's display name,
    # the consent warning, and the URL to paste if no browser opens.
    param([Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $Verb, [Parameter(Mandatory)][string] $TenantId, [Parameter(Mandatory)][string[]] $Scopes, [Parameter(Mandatory)][string] $Url)
    foreach ($line in @($Rules.texts.before)) {
        $text = ([string] $line).Replace('{verb}', $Verb).Replace('{tenant}', $TenantId).Replace('{client}', [string] $Rules.client_display_name).Replace('{url}', $Url)
        if ($text.Contains('{scopes}')) { foreach ($s in $Scopes) { Write-Information -MessageData "    $s" -InformationAction Continue }; continue }
        Write-Information -MessageData $text -InformationAction Continue
    }
}

function Get-OperatorSignInAfterText {
    # The end-of-run lines: the consent stays in the tenant, where to remove it (Learn cited). Callers wrap in @().
    param($Rules)
    if ($null -eq $Rules) { $Rules = Get-OperatorSignInRules }
    return @($Rules.texts.after | ForEach-Object { ([string] $_).Replace('{client}', [string] $Rules.client_display_name).Replace('{remove_learn}', [string] $Rules.texts.remove_learn) })
}

function Invoke-OperatorGraphSignIn {
    # One sign-in, start to finish: the az identity first (before any browser), the listener, the text, the browser, the
    # answer, the code-for-token POST, the claim checks. Returns @{ token; expires_at } for the provider's cache.
    param([Parameter(Mandatory)] $Provider)
    $rules = $Provider.Rules
    $tenant = Get-LiveRequiredValue -Values $Provider.Values -Key 'tenant_id'
    if ($null -eq $Provider.Scopes -or @($Provider.Scopes).Count -eq 0) { throw (New-Refusal 'signin-scopes-undeclared' "refused: the verb did not declare the delegated scopes this run needs before its first Graph call (lib/clients/OperatorSignIn.ps1 Get-OperatorSignInScopes); no sign-in is started") }
    $identity = Get-AzSignInIdentity -AzProvider $Provider.AzProvider
    $listener = Start-SignInListener -Rules $rules
    $signIn = $null
    try {
        $signIn = New-OperatorSignInRequest -Rules $rules -TenantId $tenant -Scopes @($Provider.Scopes) -Port $listener.Port
        Show-OperatorSignInText -Rules $rules -Verb ([string] $Provider.Verb) -TenantId $tenant -Scopes @($Provider.Scopes) -Url $signIn.url
        Write-StampLog "operator sign-in: listening on localhost:$($listener.Port) ($($listener.Addresses -join ' and ')); $(@($Provider.Scopes).Count) scope(s) asked for, plus $(@($rules.openid_scopes) -join ' ')"
        try { & $Provider.Browser $signIn.url } catch { Write-StampLog "operator sign-in: no browser could be opened ($($_.Exception.GetType().Name)); paste the address printed above" }
        $answer = Wait-SignInResponse -Listener $listener -State $signIn.state -Rules $rules -TimeoutSeconds $Provider.TimeoutSeconds
    }
    finally { Stop-SignInListener -Listener $listener }
    $Provider.Answered = $true   # a code came back: the operator consented, whatever is refused from here on
    $response = Request-OperatorSignInToken -Rules $rules -TenantId $tenant -Code $answer.code -SignIn $signIn -Transport $Provider.Transport
    $answer = $null
    $checked = Test-OperatorSignInToken -Rules $rules -TenantId $tenant -ExpectedOid $identity.oid -Nonce $signIn.nonce -Response $response -ScopesAsked @($Provider.Scopes)
    $signIn = $null; $response = $null
    Write-StampLog "operator sign-in: accepted (tenant, account and client all match); $(@($checked.scopes).Count) scope(s) in the token, $(@($checked.extra).Count) beyond the ones asked for (an earlier consent to this client; not treated as asked for)"
    return @{ token = $checked.token; expires_at = $checked.expires_at; identity = $checked.identity; scopes = @($checked.scopes) }
}

function New-OperatorGraphSignInProvider {
    <#
      .SYNOPSIS
      The token provider for the operator's own Graph sign-in, the same Get($Resource) shape as the az provider, for the one
      data resource (graph_operator). Request($Verb, $Scopes) declares, before the first call, what this run asks for; Get()
      signs in lazily on the first call and caches in memory for the run; Count() is the number of accepted browser sign-ins (a run
      longer than the token's life needs a second); Consented() is true once the page answered with a code, also when the
      answer was then refused: the consent is in the tenant either way.
      -AzProvider: the az token provider (the oid behind the current az login, and that it is a user). -Browser: opens a URL
      (default Start-Process; tests script it). -Rules and -TimeoutSeconds exist for tests.
    #>
    param([Parameter(Mandatory)][hashtable] $Values, [Parameter(Mandatory)][scriptblock] $Transport, [Parameter(Mandatory)] $AzProvider, [scriptblock] $Browser, $Rules, [int] $TimeoutSeconds = 0)
    if (-not $Browser) { $Browser = { param([string] $Url) Start-Process $Url | Out-Null } }
    if ($null -eq $Rules) { $Rules = Get-OperatorSignInRules }
    $provider = [pscustomobject]@{ kind = 'operator-signin'; name = 'OperatorSignIn'; Values = $Values; Transport = $Transport; AzProvider = $AzProvider; Browser = $Browser; Rules = $Rules; TimeoutSeconds = $TimeoutSeconds; Verb = $null; Scopes = $null; Cache = $null; SignIns = 0; Answered = $false }
    $provider | Add-Member -MemberType ScriptMethod -Name Request -Value {
        param([string] $Verb, [string[]] $Scopes)
        $this.Verb = $Verb
        $this.Scopes = @($Scopes)
    }
    $provider | Add-Member -MemberType ScriptMethod -Name Get -Value {
        param([string] $Resource)
        if ($Resource -cne [string] $this.Rules.resource) { throw (New-Refusal 'token-resource' "refused: the operator's Graph sign-in serves '$($this.Rules.resource)' only, not '$Resource'") }
        $skew = [int] (Get-LiveClientRules).token.refresh_skew_seconds
        if ($null -ne $this.Cache -and ([long] $this.Cache.expires_at - $skew) -gt (Get-TokenEpochNow)) { return $this.Cache.token }
        $this.Cache = Invoke-OperatorGraphSignIn -Provider $this
        $this.SignIns++
        return $this.Cache.token
    }
    $provider | Add-Member -MemberType ScriptMethod -Name Count -Value { return [int] $this.SignIns }
    $provider | Add-Member -MemberType ScriptMethod -Name Consented -Value { return [bool] $this.Answered }
    $provider | Add-Member -MemberType ScriptMethod -Name Identity -Value {
        # The checked claims of the signed-in token (tid, oid, appid), never the token; $null before a sign-in.
        if ($null -eq $this.Cache) { return $null }
        return $this.Cache.identity
    }
    return $provider
}
