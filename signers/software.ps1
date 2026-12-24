# Software signer (design v1k section 14 [J2]): an RSA key in the current user's certificate store under the
# Microsoft Software Key Storage Provider, created NON-EXPORTABLE (export policy none). No -KeySpec: that is a
# legacy-CSP parameter and a CNG KSP refuses it (NTE_PROV_TYPE_NOT_DEF, B1). Certificate lifetime
# comes from data/signers.json (default 30 days). Which profiles may use it is Select-Signer's rule, read from data. The
# assertion algorithm is the first of data software.algorithms the key accepts (design 18.3), carried in the info as Algorithm.
#
# TEST-ONLY KEY SOURCE: 'test-in-memory' builds an ephemeral RSA key and self-signed certificate in process memory.
# It exists so the suite runs on Linux and macOS, where there is no Windows certificate store. It is refused by
# name unless Pester itself is on the call stack (Test-StampTestHarness) [J3-3]; nothing outside the harness can
# select it, and no setting turns that off.
Set-StrictMode -Version Latest

[pscustomobject]@{
    Name          = 'software'
    GetSignerInfo = {
        param(
            [string] $KeySource = 'store',
            [string] $Thumbprint,
            [string[]] $AnyOf,
            [string] $ClientId,
            [switch] $Create,
            [int] $LifetimeDays
        )
        $settings = (Get-SignerSettings).software
        if (-not $LifetimeDays) { $LifetimeDays = [int] $settings.certificate_lifetime_days }
        if ($LifetimeDays -lt 1) { throw "refused: software-signer-lifetime: $LifetimeDays days" }
        $subject = if ($ClientId) { "$($settings.subject_prefix) $ClientId" } else { [string] $settings.subject_prefix }
        $now = [datetime]::UtcNow

        switch ($KeySource) {
            'store' {
                if (-not $IsWindows) {
                    throw "refused: software-signer-needs-windows: the certificate-store key source runs on Windows only; this host has no software signer key"
                }
                $storePath = "Cert:\$($settings.store_location)\$($settings.store_name)"
                $cert = $null
                if ($Thumbprint) {
                    $cert = Get-ChildItem -Path $storePath | Where-Object { $_.Thumbprint -eq $Thumbprint } | Select-Object -First 1
                    if (-not $cert) { throw "refused: software-signer-cert-missing: no certificate $Thumbprint in $storePath" }
                }
                elseif ($AnyOf) {
                    # Bootstrap's re-run: the key whose certificate the app registration already carries.
                    # Only a key that lies in THIS signer's provider: with a TPM key's certificate in the same store, that key is the TPM signer's.
                    $cert = Select-CertificatesInProvider -ProviderName ([string] $settings.provider) -Certificates @(Get-ChildItem -Path $storePath | Where-Object { $AnyOf -contains $_.Thumbprint -and $_.NotAfter.ToUniversalTime() -gt $now }) | Sort-Object NotAfter -Descending | Select-Object -First 1
                    if (-not $cert) { throw "refused: software-signer-cert-missing: none of the $($AnyOf.Count) certificate(s) the app registration carries is in $storePath and unexpired" }
                }
                elseif ($Create) {
                    $dates = Get-SignerCertificateDates -LifetimeDays $LifetimeDays
                    $cert = New-SelfSignedCertificate -Subject $subject -CertStoreLocation $storePath `
                        -KeyAlgorithm RSA -KeyLength ([int] $settings.key_length) -HashAlgorithm SHA256 `
                        -KeyExportPolicy NonExportable -Provider ([string] $settings.provider) `
                        -KeyUsage DigitalSignature `
                        -NotBefore $dates.NotBefore -NotAfter $dates.NotAfter
                    $cert = Get-ChildItem -Path $storePath | Where-Object { $_.Thumbprint -eq $cert.Thumbprint } | Select-Object -First 1
                    # One made here that isn't valid now does not stay behind, and never reaches the app registration.
                    $problem = Get-SignerCertificateDateProblem -Certificate $cert
                    if ($problem) {
                        Remove-Item -LiteralPath "$storePath\$($cert.Thumbprint)" -Force
                        throw "refused: software-signer-cert-dates: the new $problem. It was removed again"
                    }
                }
                else {
                    throw 'refused: software-signer-cert-unspecified: give -Thumbprint, or -Create to make a new key'
                }
                $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
                if ($null -eq $key) { throw "refused: software-signer-no-private-key: $($cert.Thumbprint) has no usable RSA private key" }
                # Where the key lies is read from the key, as the TPM signer does: a key in another provider is not this signer's.
                $provider = if ($key -is [System.Security.Cryptography.RSACng]) { [string] $key.Key.Provider.Provider } else { '' }
                if ($provider -cne [string] $settings.provider) { throw "refused: software-signer-wrong-provider: $($cert.Thumbprint) lives in '$provider', not the $($settings.provider)" }
                $exportable = $true
                if ($key -is [System.Security.Cryptography.RSACng]) {
                    $exportable = ($key.Key.ExportPolicy -ne [System.Security.Cryptography.CngExportPolicies]::None)
                }
                if ($exportable) {
                    throw "refused: software-signer-key-exportable: $($cert.Thumbprint) is not a non-exportable software KSP key"
                }
                return [pscustomobject]@{
                    Signer           = 'software'
                    KeySource        = 'store'
                    Certificate      = $cert
                    Thumbprint       = $cert.Thumbprint
                    ThumbprintSha256 = Get-CertificateThumbprintSha256 -Certificate $cert
                    NotAfter         = $cert.NotAfter.ToUniversalTime()
                    Exportable       = $false
                    TestOnly         = $false
                    Provider         = $provider
                    Algorithm        = Select-SignerAlgorithm -Key $key -Order @($settings.algorithms | ForEach-Object { [string] $_ })
                }
            }
            'test-in-memory' {
                if (-not (Test-StampTestHarness)) {
                    throw "refused: test-only-key-outside-tests: the software signer's 'test-in-memory' key source is selectable only while the Pester harness runs"
                }
                $rsa = [System.Security.Cryptography.RSA]::Create([int] $settings.key_length)
                $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                    "$subject (test-only)", $rsa,
                    [System.Security.Cryptography.HashAlgorithmName]::SHA256,
                    [System.Security.Cryptography.RSASignaturePadding]::Pss)
                $cert = $request.CreateSelfSigned($now.AddMinutes(-5), $now.AddDays($LifetimeDays))
                return [pscustomobject]@{
                    Signer           = 'software'
                    KeySource        = 'test-in-memory'
                    Certificate      = $cert
                    Thumbprint       = $cert.Thumbprint
                    ThumbprintSha256 = Get-CertificateThumbprintSha256 -Certificate $cert
                    NotAfter         = $cert.NotAfter.ToUniversalTime()
                    Exportable       = $true
                    TestOnly         = $true
                    Algorithm        = Select-SignerAlgorithm -Key $rsa -Order @($settings.algorithms | ForEach-Object { [string] $_ })
                }
            }
            default { throw "refused: software-signer-key-source: '$KeySource' is not 'store' or 'test-in-memory'" }
        }
    }
    NewAssertion  = {
        param(
            [Parameter(Mandatory)] $SignerInfo,
            [Parameter(Mandatory)][string] $ClientId,
            [Parameter(Mandatory)][string] $Audience,
            [int] $LifetimeSeconds
        )
        if ([string] $SignerInfo.Signer -cne 'software') { throw "refused: signer-info-mismatch: info is for '$($SignerInfo.Signer)', not software" }
        $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2] $SignerInfo.Certificate
        $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
        if ($null -eq $key) { throw "refused: software-signer-no-private-key: $($cert.Thumbprint) has no usable RSA private key" }
        $algorithm = [string] $SignerInfo.Algorithm
        $padding = Get-AssertionPadding -Algorithm $algorithm
        $sign = {
            param([byte[]] $Bytes)
            $key.SignData($Bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, $padding)
        }.GetNewClosure()
        New-ClientAssertion -Certificate $cert -ClientId $ClientId -Audience $Audience -LifetimeSeconds $LifetimeSeconds -SignBytes $sign -Algorithm $algorithm
    }
}
