# TPM signer: the machine-bound key in the Microsoft Platform Crypto Provider (CNG, TPM-backed), created NON-EXPORTABLE
# through the Windows PKI module (New-SelfSignedCertificate -Provider "Microsoft Platform Crypto Provider" -KeyExportPolicy
# NonExportable; Learn: powershell/module/pki/new-selfsignedcertificate, windows/win32/seccertenroll/cng-key-storage-providers,
# windows/win32/seccng/key-storage-property-identifiers NCRYPT_EXPORT_POLICY_PROPERTY), its self-signed certificate in the
# current user's store, and the client assertion signed with the FIRST algorithm in data tpm.algorithms the key accepts.
# Every setting is data/signers.json tpm. What comes back is asserted before use: a CNG key, the data provider, export
# policy None; anything else refuses by name. The TPM signer NEVER falls back to the software signer: without the provider
# it refuses (tpm-signer-unavailable) and says how to choose the software signer where the profile allows it.
#
# PROVEN: signing with RS256. One real TPM refused RSA-PSS ("Invalid flags specified") and signed RS256, and Entra took the
# RS256 certificate assertion (seen live in a spike, 2026-12-20; Learn: entra/identity-platform/certificate-credentials).
# So RS256 is first in data tpm.algorithms.
# NOT PROVEN: that the key can't be exported. The key is asked for as non-exportable and its export policy is read back as
# None, but the attempt to take it out (spike S2, s2-spike/Test-S2TpmKey.ps1, on the operator's own PC) has not been run yet.
#
# No PIN and no prompt: data tpm.ui_protection.decision is 'deferred', so the key is created with -KeyProtection None and the
# info says UiProtected false. A program that runs as this user on this PC can use the key; it cannot copy it.
#
# PROVIDER SEAM: -Provider is an object with IsAvailable(), Create(parameters), Open(storePath, thumbprint) and Remove(cert).
# The default is the live Windows provider (New-PlatformKeyProvider in signers/Signer.ps1, with New-TpmKeyParameters: this
# file runs through & and keeps no functions of its own); the offline tests pass a seam that records the creation parameters
# and returns an in-memory key. A seam is accepted only while the Pester harness runs (Test-StampTestHarness, signers/Signer.ps1).
Set-StrictMode -Version Latest

[pscustomobject]@{
    Name          = 'tpm'
    GetSignerInfo = {
        param(
            [string] $Thumbprint,
            [string[]] $AnyOf,
            [string] $ClientId,
            [switch] $Create,
            [int] $LifetimeDays,
            $Provider
        )
        $settings = (Get-SignerSettings).tpm
        if (-not $LifetimeDays) { $LifetimeDays = [int] $settings.certificate_lifetime_days }
        if ($LifetimeDays -lt 1) { throw "refused: tpm-signer-lifetime: $LifetimeDays days" }
        $seam = $false
        if ($null -ne $Provider) {
            if (-not (Test-StampTestHarness)) { throw "refused: tpm-signer-seam-outside-tests: a provider seam is accepted only while the Pester harness runs; outside it the signer uses the $($settings.provider)" }
            $seam = $true
        }
        else { $Provider = New-PlatformKeyProvider -Settings $settings }
        if (-not $Provider.IsAvailable()) {
            throw "refused: tpm-signer-unavailable: the $($settings.provider) is not available on this host (no TPM key storage provider, or not Windows); the TPM signer never falls back to the software signer. Where the profile allows the software signer (data/profiles.json allowed_signers), choose it by putting `"signer`": `"software`" into the values file"
        }
        $subject = if ($ClientId) { "$($settings.subject_prefix) $ClientId" } else { [string] $settings.subject_prefix }
        $storePath = "Cert:\$($settings.store_location)\$($settings.store_name)"
        $now = [datetime]::UtcNow
        $cert = $null
        if ($Thumbprint) {
            $cert = $Provider.Open($storePath, $Thumbprint)
            if (-not $cert) { throw "refused: tpm-signer-cert-missing: no certificate $Thumbprint in $storePath" }
        }
        elseif ($AnyOf) {
            # Bootstrap's re-run: the key whose certificate the app registration already carries.
            $cert = @(foreach ($t in $AnyOf) { $Provider.Open($storePath, $t) }) | Where-Object { $null -ne $_ -and $_.NotAfter.ToUniversalTime() -gt $now } | Sort-Object NotAfter -Descending | Select-Object -First 1
            if (-not $cert) { throw "refused: tpm-signer-cert-missing: none of the $($AnyOf.Count) certificate(s) the app registration carries is in $storePath and unexpired" }
        }
        elseif ($Create) {
            $cert = $Provider.Create((New-TpmKeyParameters -Settings $settings -Subject $subject -StorePath $storePath -LifetimeDays $LifetimeDays))
            if (-not $cert) { throw 'refused: tpm-signer-create-failed: the provider returned no certificate' }
        }
        else { throw 'refused: tpm-signer-cert-unspecified: give -Thumbprint, or -Create to make a new TPM key' }

        try {
            # One made here that isn't valid now does not stay behind (the catch below), and never reaches the app registration.
            if ($Create -and -not $Thumbprint -and -not $AnyOf) {
                $problem = Get-SignerCertificateDateProblem -Certificate $cert
                if ($problem) { throw "refused: tpm-signer-cert-dates: the new $problem. It was removed again" }
            }
            $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
            if ($null -eq $key) { throw "refused: tpm-signer-no-private-key: $($cert.Thumbprint) has no usable RSA private key" }
            # What came back is asserted, never assumed: a CNG key in the data provider whose export policy is None. The test seam's
            # in-memory key (accepted only under the harness) is exempt: on Windows an in-memory RSA is itself a CNG key in the
            # software provider, so the live assertions would refuse the seam; the seam proves the creation PARAMETERS instead.
            if (-not $seam) {
                if ($key -isnot [System.Security.Cryptography.RSACng]) { throw "refused: tpm-signer-not-cng: $($cert.Thumbprint) is not a CNG key; the TPM signer uses the $($settings.provider) only" }
                if ([string] $key.Key.Provider.Provider -cne [string] $settings.provider) { throw "refused: tpm-signer-wrong-provider: $($cert.Thumbprint) lives in '$($key.Key.Provider.Provider)', not the $($settings.provider)" }
                if ($key.Key.ExportPolicy -ne [System.Security.Cryptography.CngExportPolicies]::None) { throw "refused: tpm-signer-key-exportable: $($cert.Thumbprint) has export policy '$($key.Key.ExportPolicy)', not None; a TPM signer key is never exportable" }
            }
            $algorithm = Select-SignerAlgorithm -Key $key -Order @($settings.algorithms | ForEach-Object { [string] $_ })
        }
        catch {
            # A key this call made and will not use does not stay behind; one that was already there is never touched.
            if ($Create -and -not $Thumbprint -and -not $AnyOf) { $Provider.Remove($cert) }
            throw
        }
        return [pscustomobject]@{
            Signer           = 'tpm'
            KeySource        = $(if ($seam) { 'test-seam' } else { 'platform' })
            Certificate      = $cert
            Thumbprint       = $cert.Thumbprint
            ThumbprintSha256 = Get-CertificateThumbprintSha256 -Certificate $cert
            NotAfter         = $cert.NotAfter.ToUniversalTime()
            Exportable       = $false
            TestOnly         = $seam
            Algorithm        = $algorithm
            Provider         = [string] $settings.provider
            UiProtected      = ([string] $settings.ui_protection.decision -ceq 'ui-protected')
        }
    }
    NewAssertion  = {
        param(
            [Parameter(Mandatory)] $SignerInfo,
            [Parameter(Mandatory)][string] $ClientId,
            [Parameter(Mandatory)][string] $Audience,
            [int] $LifetimeSeconds
        )
        if ([string] $SignerInfo.Signer -cne 'tpm') { throw "refused: signer-info-mismatch: info is for '$($SignerInfo.Signer)', not tpm" }
        $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2] $SignerInfo.Certificate
        $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
        if ($null -eq $key) { throw "refused: tpm-signer-no-private-key: $($cert.Thumbprint) has no usable RSA private key" }
        $algorithm = [string] $SignerInfo.Algorithm
        $padding = Get-AssertionPadding -Algorithm $algorithm
        $sign = {
            param([byte[]] $Bytes)
            $key.SignData($Bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, $padding)   # the key never leaves the provider
        }.GetNewClosure()
        New-ClientAssertion -Certificate $cert -ClientId $ClientId -Audience $Audience -LifetimeSeconds $LifetimeSeconds -SignBytes $sign -Algorithm $algorithm
    }
}
