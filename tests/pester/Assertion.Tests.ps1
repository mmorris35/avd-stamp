# Check 4: the assertion. alg = the first of the software signer's data order (RS256, then PS256; design 18.3), x5t#S256, aud = token endpoint, iss = sub = client id, jti, nbf/iat, exp <= iat + 300.
BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    $script:Pair = New-TestSignerPair
    $script:Audience = Get-AssertionAudience -TenantId $script:TestTenantId
    $script:Jwt = New-Assertion -Signer $script:Pair.Signer -SignerInfo $script:Pair.Info -ClientId $script:TestClientId -Audience $script:Audience
    $script:Decoded = ConvertFrom-Jwt -Jwt $script:Jwt
    function New-TamperedJwt {
        # Re-signs with the test key using a header or claims the code never produces: PKCS#1 for the 'wrong alg' twin.
        param([hashtable] $Header, [hashtable] $Claims, [string] $Padding = 'Pss')
        $h = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes(($Header | ConvertTo-Json -Compress)))
        $p = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes(($Claims | ConvertTo-Json -Compress)))
        $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($script:Pair.Info.Certificate)
        $pad = if ($Padding -eq 'Pss') { [System.Security.Cryptography.RSASignaturePadding]::Pss } else { [System.Security.Cryptography.RSASignaturePadding]::Pkcs1 }
        $sig = $key.SignData([Text.Encoding]::UTF8.GetBytes("$h.$p"), [System.Security.Cryptography.HashAlgorithmName]::SHA256, $pad)
        "$h.$p.$(ConvertTo-Base64Url $sig)"
    }
    function ConvertTo-Hashtable { param($Obj) $t = @{}; foreach ($p in $Obj.PSObject.Properties) { $t[$p.Name] = $p.Value }; $t }
}

Describe 'header and claims (unit)' {
    It 'header: alg RS256 (the first of data software.algorithms), typ JWT, x5t#S256 = base64url(SHA-256 of the DER certificate)' {
        $script:Decoded.Header.alg | Should -BeExactly 'RS256'
        @((Get-Content (Join-Path (Get-RepoRoot) 'data' 'signers.json') -Raw | ConvertFrom-Json).software.algorithms) | Should -Be @('RS256', 'PS256')
        $script:Decoded.Header.typ | Should -BeExactly 'JWT'
        $sha = [System.Security.Cryptography.SHA256]::HashData($script:Pair.Info.Certificate.RawData)
        $script:Decoded.Header.'x5t#S256' | Should -BeExactly (ConvertTo-Base64Url $sha)
        $script:Decoded.Header.'x5t#S256' | Should -Not -Match '[+/=]'
    }
    It 'aud is the tenant token endpoint from data' {
        $script:Decoded.Claims.aud | Should -BeExactly "https://login.microsoftonline.com/$($script:TestTenantId)/oauth2/v2.0/token"
    }
    It 'iss = sub = client id; jti is a fresh GUID each time' {
        $script:Decoded.Claims.iss | Should -BeExactly $script:TestClientId
        $script:Decoded.Claims.sub | Should -BeExactly $script:TestClientId
        $script:Decoded.Claims.jti | Should -Match '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
        $second = ConvertFrom-Jwt (New-Assertion -Signer $script:Pair.Signer -SignerInfo $script:Pair.Info -ClientId $script:TestClientId -Audience $script:Audience)
        $second.Claims.jti | Should -Not -Be $script:Decoded.Claims.jti
    }
    It 'nbf = iat about now, exp at most 300 s after iat (data lifetime_seconds)' {
        $now = [long] [math]::Floor(([datetime]::UtcNow - [datetime]::UnixEpoch).TotalSeconds)
        $script:Decoded.Claims.nbf | Should -Be $script:Decoded.Claims.iat
        [math]::Abs($script:Decoded.Claims.iat - $now) | Should -BeLessOrEqual 60
        ($script:Decoded.Claims.exp - $script:Decoded.Claims.iat) | Should -BeLessOrEqual 300
        ($script:Decoded.Claims.exp - $script:Decoded.Claims.iat) | Should -BeGreaterThan 0
        (Get-AssertionSettings).lifetime_seconds | Should -Be 300
    }
    It 'a longer lifetime than data allows is refused' {
        { New-Assertion -Signer $script:Pair.Signer -SignerInfo $script:Pair.Info -ClientId $script:TestClientId -Audience $script:Audience -LifetimeSeconds 301 } | Should -Throw '*assertion-lifetime*'
    }
    It 'a client id that is not a GUID is refused' {
        { New-Assertion -Signer $script:Pair.Signer -SignerInfo $script:Pair.Info -ClientId 'app' -Audience $script:Audience } | Should -Throw '*client-id-shape*'
    }
}

Describe 'verification against the public certificate (unit, twins)' {
    It 'the signature verifies with the public certificate (no private key)' {
        $public = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($script:Pair.Info.Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert))
        $public.HasPrivateKey | Should -BeFalse
        $r = Test-ClientAssertion -Jwt $script:Jwt -Certificate $public -ClientId $script:TestClientId -Audience $script:Audience
        $r.Reasons | Should -BeNullOrEmpty
        $r.Valid | Should -BeTrue
    }
    It 'twin: an alg outside the data list (ES256, with a PKCS#1 signature) is detected' {
        $hdr = ConvertTo-Hashtable $script:Decoded.Header; $hdr['alg'] = 'ES256'
        $bad = New-TamperedJwt -Header $hdr -Claims (ConvertTo-Hashtable $script:Decoded.Claims) -Padding 'Pkcs1'
        $r = Test-ClientAssertion -Jwt $bad -Certificate $script:Pair.Info.Certificate -ClientId $script:TestClientId -Audience $script:Audience
        $r.Valid | Should -BeFalse
        ($r.Reasons -join ' ') | Should -Match "alg: 'ES256' is not one of PS256, RS256"
        ($r.Reasons -join ' ') | Should -Match 'signature'
    }
    It 'twin: a listed alg whose signature uses the other padding (RS256 header, PSS bytes) is detected' {
        $hdr = ConvertTo-Hashtable $script:Decoded.Header; $hdr['alg'] = 'RS256'
        $bad = New-TamperedJwt -Header $hdr -Claims (ConvertTo-Hashtable $script:Decoded.Claims) -Padding 'Pss'
        $r = Test-ClientAssertion -Jwt $bad -Certificate $script:Pair.Info.Certificate -ClientId $script:TestClientId -Audience $script:Audience
        $r.Valid | Should -BeFalse
        ($r.Reasons -join ' ') | Should -Match 'signature: RS256'
    }
    It 'design 18.3: <_> verifies, and the header names it' -ForEach @('RS256', 'PS256') {
        $hdr = ConvertTo-Hashtable $script:Decoded.Header; $hdr['alg'] = $_
        $rs = New-TamperedJwt -Header $hdr -Claims (ConvertTo-Hashtable $script:Decoded.Claims) -Padding ([string] (Get-AssertionSettings).paddings.$_)
        $r = Test-ClientAssertion -Jwt $rs -Certificate $script:Pair.Info.Certificate -ClientId $script:TestClientId -Audience $script:Audience
        $r.Valid | Should -BeTrue -Because ($r.Reasons -join '; ')
        $r.Header.alg | Should -BeExactly $_
        @((Get-AssertionSettings).algorithms) | Should -Be @('PS256', 'RS256')
    }
    It 'twin: an expired assertion is detected' {
        $r = Test-ClientAssertion -Jwt $script:Jwt -Certificate $script:Pair.Info.Certificate -ClientId $script:TestClientId -Audience $script:Audience -Now ([datetime]::UtcNow.AddSeconds(301))
        $r.Valid | Should -BeFalse
        ($r.Reasons -join ' ') | Should -Match 'expired'
    }
    It 'twin: a tampered payload fails the signature' {
        $parts = $script:Jwt.Split('.')
        $claims = ConvertTo-Hashtable $script:Decoded.Claims; $claims['sub'] = '99999999-9999-9999-9999-999999999999'; $claims['iss'] = $claims['sub']
        $p = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes(($claims | ConvertTo-Json -Compress)))
        $r = Test-ClientAssertion -Jwt "$($parts[0]).$p.$($parts[2])" -Certificate $script:Pair.Info.Certificate -ClientId $claims['sub'] -Audience $script:Audience
        $r.Valid | Should -BeFalse
        ($r.Reasons -join ' ') | Should -Match 'signature'
    }
    It 'twin: another certificate does not verify it and the thumbprint mismatch is named' {
        $other = (New-TestSignerPair).Info.Certificate
        $r = Test-ClientAssertion -Jwt $script:Jwt -Certificate $other -ClientId $script:TestClientId -Audience $script:Audience
        $r.Valid | Should -BeFalse
        ($r.Reasons -join ' ') | Should -Match 'x5t#S256'
        ($r.Reasons -join ' ') | Should -Match 'signature'
    }
    It 'twin: wrong audience and wrong client id are named' {
        $r = Test-ClientAssertion -Jwt $script:Jwt -Certificate $script:Pair.Info.Certificate -ClientId '33333333-3333-3333-3333-333333333333' -Audience 'https://login.microsoftonline.com/other/oauth2/v2.0/token'
        $r.Valid | Should -BeFalse
        ($r.Reasons -join ' ') | Should -Match 'aud:'
        ($r.Reasons -join ' ') | Should -Match 'iss:'
    }
    It 'twin: a lifetime over 300 s in the claims is detected even when signed correctly' {
        $claims = ConvertTo-Hashtable $script:Decoded.Claims; $claims['exp'] = [long] $claims['iat'] + 3600
        $bad = New-TamperedJwt -Header (ConvertTo-Hashtable $script:Decoded.Header) -Claims $claims
        $r = Test-ClientAssertion -Jwt $bad -Certificate $script:Pair.Info.Certificate -ClientId $script:TestClientId -Audience $script:Audience
        $r.Valid | Should -BeFalse
        ($r.Reasons -join ' ') | Should -Match 'lifetime'
    }
}
