# TPM signer (design v1m section 14, 18.3; J11 check 1): the machine-bound key in the Microsoft Platform Crypto Provider
# (CNG, TPM-backed), created NON-EXPORTABLE through the Windows PKI module (New-SelfSignedCertificate -Provider
# "Microsoft Platform Crypto Provider" -KeyExportPolicy NonExportable; Learn: pki/new-selfsignedcertificate,
# seccertenroll/cng-key-storage-providers, seccng/key-storage-property-identifiers NCRYPT_EXPORT_POLICY_PROPERTY), its
# self-signed certificate in the current user's store, and the client assertion signed with the FIRST algorithm in data
# tpm.algorithms the key accepts (S1: this TPM refuses RSA-PSS and Entra accepts RS256, so RS256 is first in data). Every
# setting is data/signers.json tpm. What comes back is asserted before use: a CNG key, the data provider, export policy None;
# anything else refuses by name. The TPM signer NEVER falls back to the software signer: without the provider it refuses.
#
# UI protection (design 14 B3(a), W1) is decided in data: tpm.ui_protection.decision is 'deferred', so the key is created with
# -KeyProtection None and the info says UiProtected false; data/live-seam.json deferred names the reason and what it blocks.
#
# Unproven: spike S2 (s2-spike/Test-S2TpmKey.ps1, the operator's PC) has not passed, so the key's non-exportability and this
# signing path are unproven on real hardware; data/live-seam.json known_unbuilt lists this file until it does, and the plan gate
# (data/gates.json fail_closed) refuses every profile but the relaxed one meanwhile.
#
# PROVIDER SEAM: -Provider is an object with IsAvailable(), Create(parameters), Open(storePath, thumbprint) and Remove(cert).
# The default is the live Windows provider below; the offline tests pass a seam that records the creation parameters and
# returns an in-memory key. A seam is accepted only while the Pester harness runs (Test-StampTestHarness, signers/Signer.ps1).
Set-StrictMode -Version Latest

function New-PlatformKeyProvider {
    param([Parameter(Mandatory)] $Settings)
    $p = [pscustomobject]@{ Kind = 'platform'; ProviderName = [string] $Settings.provider }
    $p | Add-Member -MemberType ScriptMethod -Name IsAvailable -Value {
        # Windows, and the Platform Crypto Provider opens: CngKey.Exists asks the provider for a key by name and throws
        # (NTE_NOT_SUPPORTED, NTE_PROV_TYPE_NOT_DEF) where the provider does not exist, which is a host without a TPM path.
        if (-not $IsWindows) { return $false }
        try { $null = [System.Security.Cryptography.CngKey]::Exists('avd-stamp-provider-probe', [System.Security.Cryptography.CngProvider]::new($this.ProviderName)); return $true }
        catch { return $false }
    }
    $p | Add-Member -MemberType ScriptMethod -Name Create -Value {
        param([hashtable] $Parameters)
        $cert = New-SelfSignedCertificate @Parameters
        return (Get-ChildItem -Path ([string] $Parameters.CertStoreLocation) | Where-Object { $_.Thumbprint -eq $cert.Thumbprint } | Select-Object -First 1)
    }
    $p | Add-Member -MemberType ScriptMethod -Name Open -Value {
        param([string] $StorePath, [string] $Thumbprint)
        return (Get-ChildItem -Path $StorePath | Where-Object { $_.Thumbprint -eq $Thumbprint } | Select-Object -First 1)
    }
    $p | Add-Member -MemberType ScriptMethod -Name Remove -Value {
        param($Certificate)
        # The certificate and its private key leave the store together (-DeleteKey): S2's cleanup and the Windows test's.
        Get-ChildItem -Path "Cert:\$([string] $this.StoreLocation)\$([string] $this.StoreName)" | Where-Object { $_.Thumbprint -eq $Certificate.Thumbprint } | Remove-Item -DeleteKey -Force
    }
    $p | Add-Member -MemberType NoteProperty -Name StoreLocation -Value ([string] $Settings.store_location)
    $p | Add-Member -MemberType NoteProperty -Name StoreName -Value ([string] $Settings.store_name)
    return $p
}

function New-TpmKeyParameters {
    # The creation parameters, every one from data (asserted by the offline tests: export policy, provider, algorithm, length,
    # protection). Returned as the hashtable New-SelfSignedCertificate receives, so the seam records exactly what the live call gets.
    param([Parameter(Mandatory)] $Settings, [Parameter(Mandatory)][string] $Subject, [Parameter(Mandatory)][string] $StorePath, [Parameter(Mandatory)][int] $LifetimeDays, [Parameter(Mandatory)][datetime] $Now)
    $ui = $Settings.ui_protection
    $protection = if ([string] $ui.decision -ceq 'ui-protected') { [string] $ui.key_protection_when_decided } else { [string] $ui.key_protection_argument }
    return @{
        Subject           = $Subject
        CertStoreLocation = $StorePath
        KeyAlgorithm      = [string] $Settings.key_algorithm
        KeyLength         = [int] $Settings.key_length
        HashAlgorithm     = [string] $Settings.hash_algorithm
        KeyExportPolicy   = [string] $Settings.key_export_policy
        Provider          = [string] $Settings.provider
        KeyUsage          = [string] $Settings.key_usage
        KeyProtection     = $protection
        NotBefore         = $Now.AddMinutes(-5)
        NotAfter          = $Now.AddDays($LifetimeDays)
    }
}

[pscustomobject]@{
    Name          = 'tpm'
    GetSignerInfo = {
        param(
            [string] $Thumbprint,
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
            throw "refused: tpm-signer-unavailable: the $($settings.provider) is not available on this host (no TPM key storage provider, or not Windows); the TPM signer never falls back to the software signer. Use the software signer only where data/profiles.json allows it"
        }
        $subject = if ($ClientId) { "$($settings.subject_prefix) $ClientId" } else { [string] $settings.subject_prefix }
        $storePath = "Cert:\$($settings.store_location)\$($settings.store_name)"
        $now = [datetime]::UtcNow
        $cert = $null
        if ($Thumbprint) {
            $cert = $Provider.Open($storePath, $Thumbprint)
            if (-not $cert) { throw "refused: tpm-signer-cert-missing: no certificate $Thumbprint in $storePath" }
        }
        elseif ($Create) {
            $cert = $Provider.Create((New-TpmKeyParameters -Settings $settings -Subject $subject -StorePath $storePath -LifetimeDays $LifetimeDays -Now $now))
            if (-not $cert) { throw 'refused: tpm-signer-create-failed: the provider returned no certificate' }
        }
        else { throw 'refused: tpm-signer-cert-unspecified: give -Thumbprint, or -Create to make a new TPM key' }

        $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
        if ($null -eq $key) { throw "refused: tpm-signer-no-private-key: $($cert.Thumbprint) has no usable RSA private key" }
        # What came back is asserted, never assumed: a CNG key in the data provider whose export policy is None. The test seam's
        # in-memory key is not a CNG key and is accepted only under the harness.
        if ($key -is [System.Security.Cryptography.RSACng]) {
            if ([string] $key.Key.Provider.Provider -cne [string] $settings.provider) { throw "refused: tpm-signer-wrong-provider: $($cert.Thumbprint) lives in '$($key.Key.Provider.Provider)', not the $($settings.provider)" }
            if ($key.Key.ExportPolicy -ne [System.Security.Cryptography.CngExportPolicies]::None) { throw "refused: tpm-signer-key-exportable: $($cert.Thumbprint) has export policy '$($key.Key.ExportPolicy)', not None; a TPM signer key is never exportable" }
        }
        elseif (-not $seam) { throw "refused: tpm-signer-not-cng: $($cert.Thumbprint) is not a CNG key; the TPM signer uses the $($settings.provider) only" }
        $algorithm = Select-SignerAlgorithm -Key $key -Order @($settings.algorithms | ForEach-Object { [string] $_ })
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
