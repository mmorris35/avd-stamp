# The signer interface (design v1k section 14 [K]: the signer is pluggable). A signer is one file in this
# directory that returns an object with Name, GetSignerInfo and NewAssertion. Two implementations: software.ps1
# (certificate store, non-exportable key) and tpm.ps1 (a stub that refuses until spike S2 passes).
# Select-Signer is the ONLY reader of allowed_signers in data/profiles.json [X1].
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
      The one rule for which signer a profile may use: allowed_signers in data/profiles.json [X1].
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
