# Certificate client assertion (design v1k section 14): the JWT the Microsoft identity platform documents for
# certificate credentials (learn.microsoft.com/entra/identity-platform/certificate-credentials): header alg PS256,
# typ JWT, x5t#S256; claims aud (the tenant's token endpoint), iss = sub = client id, jti, nbf, iat, exp.
# The signature is supplied by the signer (signers/), so the key never has to leave where it lives.
Set-StrictMode -Version Latest

function ConvertTo-Base64Url {
    param([Parameter(Mandatory)][byte[]] $Bytes)
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function ConvertFrom-Base64Url {
    param([Parameter(Mandatory)][string] $Text)
    $s = $Text.Replace('-', '+').Replace('_', '/')
    switch ($s.Length % 4) {
        0 { }
        2 { $s += '==' }
        3 { $s += '=' }
        default { throw "base64url: bad length $($Text.Length)" }
    }
    [Convert]::FromBase64String($s)
}

function Get-SignerSettingsPath {
    (Resolve-Path (Join-Path $PSScriptRoot '..' '..' 'data' 'signers.json')).Path
}

function Get-SignerSettings {
    param([string] $Path)
    if (-not $Path) { $Path = Get-SignerSettingsPath }
    Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
}

function Get-AssertionSettings {
    (Get-SignerSettings).assertion
}

function Get-AssertionAudience {
    # aud = the tenant's token endpoint (Learn, certificate-credentials: https://login.microsoftonline.com/{tenantId}/oauth2/v2.0/token).
    param([Parameter(Mandatory)][string] $TenantId)
    if ($TenantId -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') {
        throw "refused: tenant-id-shape: '$TenantId' is not a lowercase GUID"
    }
    ([string] (Get-AssertionSettings).audience_template).Replace('{tenant_id}', $TenantId)
}

function Get-CertificateThumbprintSha256 {
    # x5t#S256: base64url of the SHA-256 hash of the certificate's DER encoding.
    param([Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate)
    ConvertTo-Base64Url ($Certificate.GetCertHash([System.Security.Cryptography.HashAlgorithmName]::SHA256))
}

function New-ClientAssertion {
    <#
      .SYNOPSIS
      Builds and signs a certificate client assertion. SignBytes receives the UTF-8 bytes of "<header>.<payload>"
      and returns the RSA-PSS SHA-256 signature bytes; the signer decides where the key is.
    #>
    param(
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate,
        [Parameter(Mandatory)][string] $ClientId,
        [Parameter(Mandatory)][string] $Audience,
        [Parameter(Mandatory)][scriptblock] $SignBytes,
        [int] $LifetimeSeconds,
        [datetime] $Now = [datetime]::UtcNow
    )
    $settings = Get-AssertionSettings
    $max = [int] $settings.lifetime_seconds
    if (-not $LifetimeSeconds) { $LifetimeSeconds = $max }
    if ($LifetimeSeconds -lt 1 -or $LifetimeSeconds -gt $max) {
        throw "refused: assertion-lifetime: $LifetimeSeconds s requested; data allows 1 to $max s"
    }
    if ($ClientId -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') {
        throw "refused: client-id-shape: '$ClientId' is not a lowercase GUID"
    }
    $iat = [long] [math]::Floor(($Now.ToUniversalTime() - [datetime]::UnixEpoch).TotalSeconds)
    $header = [ordered]@{
        alg        = [string] $settings.algorithm
        typ        = 'JWT'
        'x5t#S256' = Get-CertificateThumbprintSha256 -Certificate $Certificate
    }
    $claims = [ordered]@{
        aud = $Audience
        exp = $iat + $LifetimeSeconds
        iss = $ClientId
        jti = [guid]::NewGuid().ToString()
        nbf = $iat
        iat = $iat
        sub = $ClientId
    }
    $h = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes(($header | ConvertTo-Json -Compress)))
    $p = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes(($claims | ConvertTo-Json -Compress)))
    $signingInput = [Text.Encoding]::UTF8.GetBytes("$h.$p")
    $signature = [byte[]] (& $SignBytes $signingInput)
    if (-not $signature -or $signature.Length -eq 0) { throw 'refused: assertion-unsigned: the signer returned no signature' }
    "$h.$p.$(ConvertTo-Base64Url $signature)"
}

function ConvertFrom-Jwt {
    param([Parameter(Mandatory)][string] $Jwt)
    $parts = $Jwt.Split('.')
    if ($parts.Count -ne 3) { throw "jwt: expected 3 parts, got $($parts.Count)" }
    [pscustomobject]@{
        Header       = [Text.Encoding]::UTF8.GetString((ConvertFrom-Base64Url $parts[0])) | ConvertFrom-Json
        Claims       = [Text.Encoding]::UTF8.GetString((ConvertFrom-Base64Url $parts[1])) | ConvertFrom-Json
        Signature    = ConvertFrom-Base64Url $parts[2]
        SigningInput = [Text.Encoding]::UTF8.GetBytes("$($parts[0]).$($parts[1])")
    }
}

function Test-ClientAssertion {
    <#
      .SYNOPSIS
      Decodes an assertion and checks header, claims and signature against the public certificate.
      Returns an object with Valid and Reasons (empty when valid); never throws on a bad assertion.
    #>
    param(
        [Parameter(Mandatory)][string] $Jwt,
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate,
        [Parameter(Mandatory)][string] $ClientId,
        [Parameter(Mandatory)][string] $Audience,
        [datetime] $Now = [datetime]::UtcNow
    )
    $settings = Get-AssertionSettings
    $reasons = [System.Collections.Generic.List[string]]::new()
    try { $decoded = ConvertFrom-Jwt -Jwt $Jwt } catch { return [pscustomobject]@{ Valid = $false; Reasons = @("malformed: $_"); Header = $null; Claims = $null } }
    $hdr = $decoded.Header
    $clm = $decoded.Claims
    $alg = if ($hdr.PSObject.Properties['alg']) { [string] $hdr.alg } else { '' }
    if ($alg -cne [string] $settings.algorithm) { $reasons.Add("alg: '$alg' is not $($settings.algorithm)") }
    if (-not $hdr.PSObject.Properties['typ'] -or [string] $hdr.typ -cne 'JWT') { $reasons.Add('typ: not JWT') }
    $expectedX5t = Get-CertificateThumbprintSha256 -Certificate $Certificate
    if (-not $hdr.PSObject.Properties['x5t#S256'] -or [string] $hdr.'x5t#S256' -cne $expectedX5t) { $reasons.Add('x5t#S256: does not match the certificate') }
    foreach ($c in 'aud', 'exp', 'iss', 'jti', 'nbf', 'iat', 'sub') {
        if (-not $clm.PSObject.Properties[$c]) { $reasons.Add("claim missing: $c") }
    }
    if ($reasons.Count -eq 0) {
        $nowEpoch = [long] [math]::Floor(($Now.ToUniversalTime() - [datetime]::UnixEpoch).TotalSeconds)
        if ([string] $clm.aud -cne $Audience) { $reasons.Add("aud: '$($clm.aud)' is not '$Audience'") }
        if ([string] $clm.iss -cne $ClientId) { $reasons.Add('iss: not the client id') }
        if ([string] $clm.sub -cne $ClientId) { $reasons.Add('sub: not the client id') }
        if ([string] $clm.jti -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { $reasons.Add('jti: not a GUID') }
        if ([long] $clm.exp -le $nowEpoch) { $reasons.Add("expired: exp $($clm.exp) <= now $nowEpoch") }
        if ([long] $clm.nbf -gt $nowEpoch) { $reasons.Add("nbf: $($clm.nbf) is in the future") }
        if (([long] $clm.exp - [long] $clm.iat) -gt [int] $settings.lifetime_seconds) { $reasons.Add("lifetime: exp - iat exceeds $($settings.lifetime_seconds) s") }
        if ([long] $clm.exp -le [long] $clm.iat) { $reasons.Add('lifetime: exp is not after iat') }
    }
    # The signature is checked whatever the header says, with the algorithm the data file requires: a header
    # naming another algorithm is already a reason above and never changes how the bytes are verified.
    $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($Certificate)
    if ($null -eq $rsa) { $reasons.Add('certificate: no RSA public key') }
    else {
        $ok = $false
        try {
            $ok = $rsa.VerifyData($decoded.SigningInput, $decoded.Signature, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)
        } catch { $ok = $false }
        if (-not $ok) { $reasons.Add('signature: RSA-PSS SHA-256 verification failed') }
    }
    [pscustomobject]@{ Valid = ($reasons.Count -eq 0); Reasons = @($reasons); Header = $hdr; Claims = $clm }
}
