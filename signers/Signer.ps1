# The signer interface (design v1k section 14 [K]: the signer is pluggable). A signer is one file in this
# directory that returns an object with Name, GetSignerInfo and NewAssertion. Two implementations: software.ps1
# (certificate store, software key storage provider, non-exportable key) and tpm.ps1 (the Microsoft Platform Crypto Provider:
# the key is made in the PC's TPM, non-exportable).
# Select-Signer is the ONLY reader of allowed_signers and blocked_reason in data/profiles.json [X1]: a profile whose row
# carries a blocked_reason gets no signer at all (profile-blocked), whatever its allowed_signers say.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..' 'lib' 'identity' 'Assertion.ps1')

$script:SignersRoot = $PSScriptRoot

function Get-ProfilesPath {
    (Resolve-Path (Join-Path $PSScriptRoot '..' 'data' 'profiles.json')).Path
}

function Test-StampTestHarness {
    # True only while Pester itself is on the call stack: the loaded Pester module's files appear as callers.
    # Used by the software signer to gate its test-only in-memory key [J3-3]. No environment variable can turn it on.
    $pester = Get-Module -Name Pester
    if (-not $pester) { return $false }
    $base = [string] $pester.ModuleBase
    foreach ($frame in (Get-PSCallStack)) {
        $script = [string] $frame.ScriptName
        if ($script -and $script.StartsWith($base, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Remove-CertificateAndKey {
    # The one place a certificate leaves the store together with its private key. -DeleteKey belongs to the certificate
    # provider: PowerShell knows it only when the command names a Cert: path. Piped objects bring the path too late
    # ("A parameter cannot be found that matches parameter name 'DeleteKey'", Windows, 2026-12-24). Nothing there: nothing to do.
    # Learn: powershell/module/microsoft.powershell.security/about/about_certificate_provider (Remove-Item -Path Cert:\... -DeleteKey)
    param([Parameter(Mandatory)][string] $StorePath, [Parameter(Mandatory)][ValidatePattern('^[0-9A-Fa-f]{40}$')][string] $Thumbprint)
    $path = "$StorePath\$Thumbprint"
    if (Test-Path -LiteralPath $path) { Remove-Item -Path $path -DeleteKey -Force }
}

# ---- The TPM signer's provider seam (used by signers/tpm.ps1, s2-spike/Test-S2TpmKey.ps1 and the tests).
# Lives here because tpm.ps1 runs through & and keeps no functions. Every value is data/signers.json tpm.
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
        Remove-CertificateAndKey -StorePath "Cert:\$([string] $this.StoreLocation)\$([string] $this.StoreName)" -Thumbprint $Certificate.Thumbprint
    }
    $p | Add-Member -MemberType NoteProperty -Name StoreLocation -Value ([string] $Settings.store_location)
    $p | Add-Member -MemberType NoteProperty -Name StoreName -Value ([string] $Settings.store_name)
    return $p
}

function New-TpmKeyParameters {
    # The creation parameters, every one from data (asserted by the offline tests: export policy, provider, algorithm, length,
    # protection). Returned as the hashtable New-SelfSignedCertificate receives, so the seam records exactly what the live call gets.
    param([Parameter(Mandatory)] $Settings, [Parameter(Mandatory)][string] $Subject, [Parameter(Mandatory)][string] $StorePath, [Parameter(Mandatory)][int] $LifetimeDays)
    $dates = Get-SignerCertificateDates -LifetimeDays $LifetimeDays   # local times, as New-SelfSignedCertificate reads them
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
        NotBefore         = $dates.NotBefore
        NotAfter          = $dates.NotAfter
    }
}

function Get-SignerKeyProviderName {
    # Where a certificate's private key lies: the name of its CNG key storage provider, read from the KEY itself. '' when the
    # key can't be opened or is not a CNG key. Never decided by a signer's name or a certificate's subject.
    param([Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate)
    try {
        $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Certificate)
        if ($key -is [System.Security.Cryptography.RSACng]) { return [string] $key.Key.Provider.Provider }
    } catch { $null = $_ }
    return ''
}

function Get-SignerNameOfProvider {
    # The signer whose keys lie in that provider (data/signers.json <signer>.provider), or '' for any other place.
    param([AllowNull()][AllowEmptyString()][string] $ProviderName)
    if ([string]::IsNullOrWhiteSpace($ProviderName)) { return '' }
    $settings = Get-SignerSettings
    foreach ($name in 'software', 'tpm') { if ([string] $settings.$name.provider -ceq $ProviderName) { return $name } }
    return ''
}

function Select-CertificatesInProvider {
    # Of the given certificates, the ones whose private key lies in the named provider. -ProviderOf (tests) answers for the
    # key instead of the read from the key. Callers wrap the result in @().
    param([AllowEmptyCollection()][object[]] $Certificates = @(), [Parameter(Mandatory)][string] $ProviderName, [scriptblock] $ProviderOf)
    if (-not $ProviderOf) { $ProviderOf = { param($Certificate) Get-SignerKeyProviderName -Certificate $Certificate } }
    return @($Certificates | Where-Object { $null -ne $_ -and [string] (& $ProviderOf $_) -ceq $ProviderName })
}

function Get-LocalSignerCertificates {
    <#
      .SYNOPSIS
      The stamp's own certificates on THIS PC for one client id: rows @{ Signer; Thumbprint; NotBefore; NotAfter (UTC) },
      newest first. Read from the current user's store by the subject the signers give their certificates (data/signers.json
      <signer>.subject_prefix + the client id); only certificates with a private key count. Signer says where the KEY lies,
      read from its provider (Get-SignerNameOfProvider), never from the subject; a key in any other place is left out.
      No network call. A host that is not Windows has no store and returns nothing. Callers wrap the result in @().
    #>
    param([Parameter(Mandatory)][string] $ClientId)
    if (-not $IsWindows) { return @() }
    $settings = Get-SignerSettings
    $subjects = @('software', 'tpm' | ForEach-Object { "$($settings.$_.subject_prefix) $ClientId" -replace '^CN=', '' })
    $stores = @('software', 'tpm' | ForEach-Object { "Cert:\$($settings.$_.store_location)\$($settings.$_.store_name)" } | Sort-Object -Unique)
    $rows = @()
    foreach ($store in $stores) {
        foreach ($c in @(Get-ChildItem -Path $store)) {
            if (-not $c.HasPrivateKey) { continue }
            if ($subjects -cnotcontains $c.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)) { continue }
            $name = Get-SignerNameOfProvider -ProviderName (Get-SignerKeyProviderName -Certificate $c)
            if (-not $name) { continue }
            $rows += [pscustomobject]@{ Signer = $name; Thumbprint = [string] $c.Thumbprint; NotBefore = $c.NotBefore.ToUniversalTime(); NotAfter = $c.NotAfter.ToUniversalTime() }
        }
    }
    return @($rows | Sort-Object NotBefore -Descending)
}

function Remove-LocalSignerCertificate {
    <#
      .SYNOPSIS
      Deletes one of the stamp's own certificates from THIS PC's store TOGETHER WITH ITS PRIVATE KEY (Remove-Item -DeleteKey;
      Learn: powershell/module/microsoft.powershell.security/about/about_certificate_provider, "-DeleteKey"). Only a
      certificate Get-LocalSignerCertificates lists for this client id is ever touched. Returns $true when it is gone.
    #>
    param([Parameter(Mandatory)][string] $ClientId, [Parameter(Mandatory)][string] $Thumbprint)
    if ($Thumbprint -notmatch '^[0-9A-Fa-f]{40}$') { throw "refused: signer-thumbprint-shape: '$Thumbprint' is not a certificate thumbprint" }
    $mine = @(Get-LocalSignerCertificates -ClientId $ClientId | Where-Object { $_.Thumbprint -eq $Thumbprint })
    if ($mine.Count -eq 0) { throw "refused: signer-cert-not-local: certificate $Thumbprint is not one of the stamp's own certificates on this PC" }
    $s = (Get-SignerSettings).([string] $mine[0].Signer)
    $storePath = "Cert:\$($s.store_location)\$($s.store_name)"
    Remove-CertificateAndKey -StorePath $storePath -Thumbprint $Thumbprint
    return (@(Get-ChildItem -Path $storePath | Where-Object { $_.Thumbprint -eq $Thumbprint }).Count -eq 0)
}

function Get-SignerCertificateDates {
    # NotBefore (five minutes back, for clock differences) and NotAfter for a new certificate, as LOCAL times: New-SelfSignedCertificate
    # reads -NotBefore and -NotAfter as local wall time whatever the value's Kind, so a UTC value started the first live
    # certificate 8 hours in the future on a PC in Pacific time.
    param([Parameter(Mandatory)][int] $LifetimeDays)
    $now = [datetime]::Now
    return [ordered]@{ NotBefore = $now.AddMinutes(-5); NotAfter = $now.AddDays($LifetimeDays) }
}

function Get-SignerCertificateDateProblem {
    # Why a certificate can't sign in now, in UTC, or $null. Microsoft's answer says "expired" for both cases.
    param([Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate, [datetime] $Now = [datetime]::UtcNow)
    $from = $Certificate.NotBefore.ToUniversalTime(); $to = $Certificate.NotAfter.ToUniversalTime(); $at = $Now.ToUniversalTime()
    if ($from -gt $at) { return "certificate $($Certificate.Thumbprint) is not valid until $($from.ToString('yyyy-MM-dd HH:mm:ss'))Z; it is $($at.ToString('yyyy-MM-dd HH:mm:ss'))Z now. It works by itself from then: make no new one" }
    if ($to -le $at) { return "certificate $($Certificate.Thumbprint) expired at $($to.ToString('yyyy-MM-dd HH:mm:ss'))Z; it is $($at.ToString('yyyy-MM-dd HH:mm:ss'))Z now" }
    return $null
}

function Get-Signer {
    param([Parameter(Mandatory)][string] $Name)
    if ($Name -cnotmatch '^[a-z]+$') { throw "refused: signer-unknown: '$Name' is not a signer name" }
    $file = Join-Path $script:SignersRoot "$Name.ps1"
    if (-not (Test-Path -LiteralPath $file)) { throw "refused: signer-unknown: no signer named '$Name' in signers/" }
    $signer = & $file
    foreach ($member in 'Name', 'GetSignerInfo', 'NewAssertion') {
        if (-not $signer.PSObject.Properties[$member]) { throw "signer '$Name' does not implement $member" }
    }
    if ([string] $signer.Name -cne $Name) { throw "signer file '$Name.ps1' names itself '$($signer.Name)'" }
    $signer
}

function Select-Signer {
    <#
      .SYNOPSIS
      The one rule for which signer a profile may use: allowed_signers in data/profiles.json [X1], and
      blocked_reason in the same row, which refuses the whole profile by name (profile-blocked).
    #>
    param(
        [Parameter(Mandatory)][string] $ProfileName,
        [Parameter(Mandatory)][string] $Name,
        [string] $ProfilesPath
    )
    if (-not $ProfilesPath) { $ProfilesPath = Get-ProfilesPath }
    $data = Get-Content -LiteralPath $ProfilesPath -Raw | ConvertFrom-Json
    $match = $null
    if ($data.PSObject.Properties['profiles']) { $match = @($data.profiles.PSObject.Properties | Where-Object { $_.Name -ceq $ProfileName }) }
    if (-not $match -or $match.Count -ne 1) {
        throw "refused: profile-not-allowed: '$ProfileName' is not a profile in $ProfilesPath (names are case-sensitive)"
    }
    $entry = $match[0].Value
    if (-not $entry.PSObject.Properties['allowed_signers']) {
        throw "refused: signer-rule-missing: profile '$ProfileName' has no allowed_signers in $ProfilesPath"
    }
    $allowed = @($entry.allowed_signers | ForEach-Object { [string] $_ })
    if ($allowed -cnotcontains $Name) {
        throw "refused: signer-not-allowed: profile '$ProfileName' allows signers [$($allowed -join ', ')]; the '$Name' signer is not among them"
    }
    # A profile that is blocked gets no signer, not even one it allows: its row says why. Without this rule a working TPM signer
    # would open a profile whose other guards are still missing (data/live-seam.json known_unbuilt).
    if ($entry.PSObject.Properties['blocked_reason'] -and -not [string]::IsNullOrWhiteSpace([string] $entry.blocked_reason)) {
        throw "refused: profile-blocked: profile '$ProfileName' cannot be used yet: $([string] $entry.blocked_reason)"
    }
    Get-Signer -Name $Name
}

function Get-SignerInfo {
    <#
      .SYNOPSIS
      Interface method 1: where the key is, as an object with Signer, KeySource, Certificate, Thumbprint,
      ThumbprintSha256, NotAfter, Exportable and TestOnly. Options are passed through to the implementation.
    #>
    param([Parameter(Mandatory)] $Signer, [hashtable] $Options = @{})
    & $Signer.GetSignerInfo @Options
}

function New-Assertion {
    <#
      .SYNOPSIS
      Interface method 2: a fresh certificate client assertion (JWT) signed by this signer's key.
    #>
    param(
        [Parameter(Mandatory)] $Signer,
        [Parameter(Mandatory)] $SignerInfo,
        [Parameter(Mandatory)][string] $ClientId,
        [Parameter(Mandatory)][string] $Audience,
        [int] $LifetimeSeconds
    )
    & $Signer.NewAssertion -SignerInfo $SignerInfo -ClientId $ClientId -Audience $Audience -LifetimeSeconds $LifetimeSeconds
}
