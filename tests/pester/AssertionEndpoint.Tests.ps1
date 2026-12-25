# Check 5: the 127.0.0.1 endpoint ([K] contract) and its per-run token file [J3-s1].
BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    $script:Pair = New-TestSignerPair
    $script:Audience = Get-AssertionAudience -TenantId $script:TestTenantId
    function Start-TestEndpoint {
        param([string] $RunDir = (New-TestRunDir))
        Start-AssertionEndpoint -Signer $script:Pair.Signer -SignerInfo $script:Pair.Info -ClientId $script:TestClientId -TenantId $script:TestTenantId -RunDir $RunDir
    }
    function Read-Token { param($Endpoint) (Get-Content -LiteralPath $Endpoint.TokenPath -Raw).Trim() }
}

Describe 'a listener on this computer (unit)' {
    It 'a port that somebody took is left to them and another one is opened; twin: with -OnlyFirst it is an error' {
        $first = Open-LoopbackListener
        try {
            $first.listener.IsListening | Should -BeTrue
            $second = Open-LoopbackListener -First $first.port
            try { $second.listener.IsListening | Should -BeTrue; $second.port | Should -Not -Be $first.port } finally { $second.listener.Close() }
            { Open-LoopbackListener -First $first.port -OnlyFirst } | Should -Throw
            $first.listener.IsListening | Should -BeTrue
        } finally { $first.listener.Close() }
    }
}

Describe 'per-run token file (unit)' {
    BeforeAll { $script:Ep = Start-TestEndpoint; $script:Token = Read-Token $script:Ep }
    AfterAll { Stop-AssertionEndpoint -Endpoint $script:Ep }
    It 'the token is random and at least 32 bytes' {
        (ConvertFrom-Base64Url $script:Token).Length | Should -BeGreaterOrEqual 32
        $other = New-RunToken
        $other | Should -Not -Be $script:Token
        { New-RunToken -Bytes 16 } | Should -Throw '*run-token-short*'
    }
    It '[J3-s1] the file is readable by the current user only: actual permissions, not just existence' {
        Test-Path $script:Ep.TokenPath | Should -BeTrue
        Test-PrivateFile -Path $script:Ep.TokenPath | Should -BeTrue
        if ($IsWindows) {
            $acl = Get-Acl -LiteralPath $script:Ep.TokenPath
            $acl.AreAccessRulesProtected | Should -BeTrue
            $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            foreach ($rule in @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) { $rule.IdentityReference.Value | Should -Be $me }
        }
        else {
            $mode = [System.IO.File]::GetUnixFileMode($script:Ep.TokenPath)
            ([int] $mode -band 63) | Should -Be 0
            ([int] $mode -band 256) | Should -Not -Be 0
            (Get-Item -LiteralPath $script:Ep.TokenPath).User | Should -Be ([Environment]::UserName)
        }
    }
    It '[J3-s1] twin: a file readable by others is NOT private' -Skip:$IsWindows {
        $p = Join-Path $script:Ep.RunDir 'wide'
        'x' | Set-Content -LiteralPath $p
        [System.IO.File]::SetUnixFileMode($p, [System.IO.UnixFileMode] 'UserRead, UserWrite, GroupRead, OtherRead')
        Test-PrivateFile -Path $p | Should -BeFalse
        [System.IO.File]::SetUnixFileMode($p, [System.IO.UnixFileMode] 'UserRead, UserWrite, GroupRead')
        Test-PrivateFile -Path $p | Should -BeFalse
    }
    It '[J3-s1] twin: a file with an inherited or second-principal ACL is NOT private' -Skip:(-not $IsWindows) {
        $p = Join-Path $script:Ep.RunDir 'wide'
        'x' | Set-Content -LiteralPath $p
        $acl = Get-Acl -LiteralPath $p
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new([System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-545'), 'Read', 'Allow'))
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new([System.Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl', 'Allow'))
        Set-Acl -LiteralPath $p -AclObject $acl
        Test-PrivateFile -Path $p | Should -BeFalse
    }
    It 'the run directory is private too' -Skip:$IsWindows {
        ([int] [System.IO.File]::GetUnixFileMode($script:Ep.RunDir) -band 63) | Should -Be 0
    }
}

Describe 'the [K] contract (end-to-end over HTTP)' {
    BeforeAll { $script:Ep = Start-TestEndpoint; $script:Token = Read-Token $script:Ep }
    AfterAll { Stop-AssertionEndpoint -Endpoint $script:Ep }
    It 'listens on 127.0.0.1 and a random port' {
        $script:Ep.Url | Should -Match '^http://127\.0\.0\.1:\d+/assertion$'
        $script:Ep.Port | Should -BeGreaterThan 1024
        $second = Start-TestEndpoint
        try { $second.Port | Should -Not -Be $script:Ep.Port } finally { Stop-AssertionEndpoint -Endpoint $second }
    }
    It 'GET ?audience=api://AzureADTokenExchange with the per-run Authorization token answers {"value":"<jwt>"} that verifies' {
        $r = Invoke-EndpointRequest -Url $script:Ep.Url -Token $script:Token
        $r.Status | Should -Be 200
        $json = $r.Body | ConvertFrom-Json
        @($json.PSObject.Properties.Name) | Should -Be @('value')
        $check = Test-ClientAssertion -Jwt $json.value -Certificate $script:Pair.Info.Certificate -ClientId $script:TestClientId -Audience $script:Audience
        $check.Reasons | Should -BeNullOrEmpty
        $check.Valid | Should -BeTrue
        $check.Header.alg | Should -Be 'PS256'
    }
    It 'every request mints a fresh assertion (new jti)' {
        $a = ((Invoke-EndpointRequest -Url $script:Ep.Url -Token $script:Token).Body | ConvertFrom-Json).value
        $b = ((Invoke-EndpointRequest -Url $script:Ep.Url -Token $script:Token).Body | ConvertFrom-Json).value
        (ConvertFrom-Jwt $a).Claims.jti | Should -Not -Be (ConvertFrom-Jwt $b).Claims.jti
    }
    It 'twin: no Authorization header refuses (401) with no assertion in the body' {
        $r = Invoke-EndpointRequest -Url $script:Ep.Url -NoHeader
        $r.Status | Should -Be 401
        $r.Body | Should -Not -Match 'eyJ'
    }
    It 'twin: a wrong token refuses (401), including a one-character change and a prefix' {
        (Invoke-EndpointRequest -Url $script:Ep.Url -Token (New-RunToken)).Status | Should -Be 401
        $flipped = if ($script:Token[0] -eq 'A') { 'B' + $script:Token.Substring(1) } else { 'A' + $script:Token.Substring(1) }
        (Invoke-EndpointRequest -Url $script:Ep.Url -Token $flipped).Status | Should -Be 401
        (Invoke-EndpointRequest -Url $script:Ep.Url -Token $script:Token.Substring(0, 20)).Status | Should -Be 401
        (Invoke-EndpointRequest -Url $script:Ep.Url -Token '').Status | Should -Be 401
    }
    It 'property: 120 generated wrong tokens (random, prefixes, extensions, case flips, substitutions, insertions) all refuse (seed 20261220)' {
        $rng = [System.Random]::new(20261220)
        $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_'
        $refused = 0
        for ($i = 0; $i -lt 120; $i++) {
            $t = $script:Token
            switch ($i % 6) {
                0 { $t = -join (1..$t.Length | ForEach-Object { $alphabet[$rng.Next($alphabet.Length)] }) }
                1 { $t = $t.Substring(0, $rng.Next(1, $t.Length)) }
                2 { $t = $t + $alphabet[$rng.Next($alphabet.Length)] }
                3 { $k = $rng.Next($t.Length); $c = $t[$k]; $f = if ([char]::IsUpper($c)) { [char]::ToLower($c) } elseif ([char]::IsLower($c)) { [char]::ToUpper($c) } else { 'x' }; $t = $t.Substring(0, $k) + $f + $t.Substring($k + 1) }
                4 { $k = $rng.Next($t.Length); $r = $alphabet[$rng.Next($alphabet.Length)]; if ($r -eq $t[$k]) { $r = if ($r -eq 'A') { 'B' } else { 'A' } }; $t = $t.Substring(0, $k) + $r + $t.Substring($k + 1) }
                # No whitespace variants: the HTTP client normalises header whitespace before the server sees it.
                5 { $k = $rng.Next(1, $t.Length - 1); $t = $t.Substring(0, $k) + $alphabet[$rng.Next($alphabet.Length)] + $t.Substring($k) }
            }
            if ($t -ceq $script:Token) { continue }
            if ((Invoke-EndpointRequest -Url $script:Ep.Url -Token $t).Status -eq 401) { $refused++ } else { throw "token variant $i was accepted: '$t'" }
        }
        Write-Host "token property: $refused variants refused"
        $refused | Should -BeGreaterOrEqual 110
    }
    It 'twin: POST refuses (405) even with the right token' {
        (Invoke-EndpointRequest -Url $script:Ep.Url -Token $script:Token -Method POST).Status | Should -Be 405
    }
    It 'twin: another audience, or none, refuses (400)' {
        (Invoke-EndpointRequest -Url $script:Ep.Url -Token $script:Token -Audience 'https://graph.microsoft.com').Status | Should -Be 400
        (Invoke-EndpointRequest -Url $script:Ep.Url -Token $script:Token -NoAudience).Status | Should -Be 400
    }
    It 'the endpoint counted every request and served only the good ones' {
        $script:Ep.State.Requests | Should -BeGreaterThan 8
        $script:Ep.State.Served | Should -Be 3
        $script:Ep.State.Refused | Should -Be ($script:Ep.State.Requests - 3)
        @($script:Ep.State.Errors).Count | Should -Be 0
    }
}

Describe 'bind, lifecycle and prior runs (end-to-end, twins)' {
    It 'twin: a non-loopback bind refuses by name and starts nothing' {
        $dir = New-TestRunDir
        foreach ($addr in '0.0.0.0', '+', '*', 'localhost', '::1', '192.0.2.5') {
            { Start-AssertionEndpoint -Signer $script:Pair.Signer -SignerInfo $script:Pair.Info -ClientId $script:TestClientId -TenantId $script:TestTenantId -RunDir $dir -BindAddress $addr } | Should -Throw "*endpoint-bind-not-loopback*'$addr'*"
        }
        Test-Path (Join-Path $dir 'assertion-token') | Should -BeFalse
    }
    It 'the listener prefix is loopback only (no wildcard host)' {
        $ep = Start-TestEndpoint
        try { @($ep.Listener.Prefixes) | Should -Be @("http://127.0.0.1:$($ep.Port)/assertion/") } finally { Stop-AssertionEndpoint -Endpoint $ep }
    }
    It 'after the run ends the port is closed and the token file is deleted' {
        $ep = Start-TestEndpoint
        $token = Read-Token $ep
        (Invoke-EndpointRequest -Url $ep.Url -Token $token).Status | Should -Be 200
        Stop-AssertionEndpoint -Endpoint $ep
        Test-Path $ep.TokenPath | Should -BeFalse
        $ep.Listener.IsListening | Should -BeFalse
        { Invoke-WebRequest -Uri "$($ep.Url)?audience=api://AzureADTokenExchange" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 5 -UseBasicParsing } | Should -Throw
        $ep.Stopped | Should -BeTrue
        { Stop-AssertionEndpoint -Endpoint $ep } | Should -Not -Throw
    }
    It 'twin: a token from a prior run is refused by the next run' {
        $dir = New-TestRunDir
        $first = Start-TestEndpoint -RunDir $dir
        $old = Read-Token $first
        Stop-AssertionEndpoint -Endpoint $first
        $second = Start-TestEndpoint -RunDir $dir
        try {
            $new = Read-Token $second
            $new | Should -Not -Be $old
            (Invoke-EndpointRequest -Url $second.Url -Token $old).Status | Should -Be 401
            (Invoke-EndpointRequest -Url $second.Url -Token $new).Status | Should -Be 200
        }
        finally { Stop-AssertionEndpoint -Endpoint $second }
    }
    It 'a leftover token file from a killed run is removed at the next run start' {
        $dir = New-TestRunDir
        $leftover = Join-Path $dir 'assertion-token'
        'stale-token-from-a-killed-run' | Set-Content -LiteralPath $leftover
        $ep = Start-TestEndpoint -RunDir $dir
        try {
            $ep.LeftoverRemoved | Should -BeTrue
            (Read-Token $ep) | Should -Not -Be 'stale-token-from-a-killed-run'
            (Invoke-EndpointRequest -Url $ep.Url -Token 'stale-token-from-a-killed-run').Status | Should -Be 401
        }
        finally { Stop-AssertionEndpoint -Endpoint $ep }
    }
    It 'Invoke-WithAssertionEndpoint stops the endpoint when the body throws' {
        $dir = New-TestRunDir
        $captured = $null
        $params = @{ Signer = $script:Pair.Signer; SignerInfo = $script:Pair.Info; ClientId = $script:TestClientId; TenantId = $script:TestTenantId; RunDir = $dir }
        { Invoke-WithAssertionEndpoint -StartParameters $params -ScriptBlock { param($ep) $script:Captured = $ep; throw 'body failed' } } | Should -Throw 'body failed'
        $captured = $script:Captured
        $captured.Stopped | Should -BeTrue
        Test-Path $captured.TokenPath | Should -BeFalse
        $captured.Listener.IsListening | Should -BeFalse
    }
    It 'the token never appears on the endpoint object or in a URL' {
        $ep = Start-TestEndpoint
        try {
            $token = Read-Token $ep
            ($ep | ConvertTo-Json -Depth 1 -WarningAction SilentlyContinue) | Should -Not -Match ([regex]::Escape($token))
            $ep.Url | Should -Not -Match ([regex]::Escape($token))
        }
        finally { Stop-AssertionEndpoint -Endpoint $ep }
    }
}
