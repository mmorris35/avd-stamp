#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Spike S2 (design v1m section 14 "Also a gate (S2)"): proves, on the operator's own Windows PC, that the TPM
  signer's key cannot be exported and that it signs a client assertion the certificate verifies. For the operator, not CI.
.DESCRIPTION
  pwsh -File s2-spike/Test-S2TpmKey.ps1
  Steps, each printed PASS or FAIL, the script exiting non-zero on any FAIL:
    1. provider: the Microsoft Platform Crypto Provider is available (signers/tpm.ps1 IsAvailable; data/signers.json tpm)
    2. create:   a throwaway TPM key and its self-signed certificate are created through the TPM signer (-Create, 1 day)
    3. shape:    the key is a CNG key in the data provider with export policy None (read back from the key, never assumed)
       dates:    the certificate is valid now (it starts late when UTC is given where local time is read)
    4. control:  the same export attempts on a throwaway EXPORTABLE software key all SUCCEED; an attempt that fails here
                 proves nothing about the TPM, so it is a FAIL (s2-spike/KeyExport.ps1)
       export:   every one of those attempts on the TPM key FAILS; a success here is the FAIL
    5. sign:     one client assertion is signed with the first algorithm of the data order the key accepts, and the
                 certificate verifies it (lib/identity/Assertion.ps1 Test-ClientAssertion); the algorithm used is printed
    6. ui:       the UI-protection decision from data is printed (deferred: no PIN prompt per signing; design 14 B3(a))
    7. delete:   the key and certificate are removed from the store and no longer found
  READ-ONLY to any tenant: no network call of any kind (no Graph, no token request, no CLI). The documentation client id and a
  documentation tenant id are used for the assertion's claims. Nothing is printed but PASS/FAIL lines, the provider, the
  algorithm, the thumbprint and the export policy; never a key or a signature.
  The TPM signer is in use before this has passed: it asks for a non-exportable key and reads the export policy back as None.
  What this script adds is the attempt itself. Until it has passed on the operator's PC, the README does not claim that the key
  can't be exported.
#>
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $repo 'signers' 'Signer.ps1')
. (Join-Path $PSScriptRoot 'KeyExport.ps1')

$script:failures = 0
function Write-Step { param([string] $Name, [bool] $Ok, [string] $Detail) if (-not $Ok) { $script:failures++ }; Write-Host ("S2 {0,-4} {1,-9} {2}" -f $(if ($Ok) { 'PASS' } else { 'FAIL' }), $Name, $Detail) }

$settings = (Get-SignerSettings).tpm
$clientId = '00000000-0000-0000-0000-000000000000'   # documentation values only: no tenant is touched
$tenantId = '00000000-0000-0000-0000-000000000000'
$signer = Get-Signer -Name 'tpm'
$provider = New-PlatformKeyProvider -Settings $settings
$info = $null

Write-Host "S2: the TPM signer on this PC. Provider '$($settings.provider)'; data order $(@($settings.algorithms) -join ', '); nothing here touches a tenant."
$available = [bool] $provider.IsAvailable()
Write-Step 'provider' $available $(if ($available) { "$($settings.provider) is available" } else { "$($settings.provider) is NOT available on this host (Windows with a TPM key storage provider is needed); nothing created" })
if (-not $available) { exit 1 }

try {
    try {
        $info = Get-SignerInfo -Signer $signer -Options @{ Create = $true; ClientId = $clientId; LifetimeDays = 1 }
        Write-Step 'create' $true "throwaway key and certificate $($info.Thumbprint) created (1 day)"
    } catch { Write-Step 'create' $false $_.Exception.Message; exit 1 }

    $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($info.Certificate)
    $isCng = $key -is [System.Security.Cryptography.RSACng]
    $providerOk = $isCng -and ([string] $key.Key.Provider.Provider -ceq [string] $settings.provider)
    $policy = if ($isCng) { [string] $key.Key.ExportPolicy } else { '(not a CNG key)' }
    $policyOk = $isCng -and ($key.Key.ExportPolicy -eq [System.Security.Cryptography.CngExportPolicies]::None)
    Write-Step 'shape' ($providerOk -and $policyOk) "CNG key $isCng; provider '$(if ($isCng) { $key.Key.Provider.Provider } else { '?' })'; export policy '$policy' (must be None)"

    # Local wall time against UTC: a certificate that starts late can't sign in, and Microsoft calls it expired.
    $dates = Get-SignerCertificateDateProblem -Certificate $info.Certificate
    Write-Step 'dates' ($null -eq $dates) $(if ($dates) { $dates } else { "valid now: from $($info.Certificate.NotBefore.ToUniversalTime().ToString('yyyy-MM-dd HH:mm'))Z to $($info.Certificate.NotAfter.ToUniversalTime().ToString('yyyy-MM-dd HH:mm'))Z" })

    # Export must FAIL on the TPM key, by attempts proven to work on a key that may be exported.
    $control = New-ExportableControlCertificate -KeyLength ([int] $settings.key_length)
    try { $controlRows = @(Get-KeyExportAttempts -Certificate $control) } finally { $control.Dispose() }
    Write-Step 'control' (@($controlRows | Where-Object { -not $_.exported }).Count -eq 0) "exportable software key: $(@($controlRows | ForEach-Object { "$($_.name) $(if ($_.exported) { 'exported' } else { "FAILED ($($_.error)), so it proves nothing" })" }) -join '; ')"
    $rows = @(Get-KeyExportAttempts -Certificate $info.Certificate)
    Write-Step 'export' ($rows.Count -eq $controlRows.Count -and @($rows | Where-Object { $_.exported }).Count -eq 0) "TPM key: $(@($rows | ForEach-Object { "$($_.name) $(if ($_.exported) { 'SUCCEEDED (the key left the TPM)' } else { "refused ($($_.error))" })" }) -join '; ')"

    try {
        $audience = Get-AssertionAudience -TenantId $tenantId
        $jwt = New-Assertion -Signer $signer -SignerInfo $info -ClientId $clientId -Audience $audience
        $check = Test-ClientAssertion -Jwt $jwt -Certificate $info.Certificate -ClientId $clientId -Audience $audience
        $jwt = $null
        Write-Step 'sign' ([bool] $check.Valid) "algorithm $($info.Algorithm) (first of the data order the key accepts); certificate verifies the assertion: $($check.Valid)$(if (-not $check.Valid) { "; reasons: $(@($check.Reasons) -join '; ')" })"
    } catch { Write-Step 'sign' $false $_.Exception.Message }

    $ui = $settings.ui_protection
    Write-Step 'ui' $true "UI protection decision from data: '$($ui.decision)' (key created with -KeyProtection $($ui.key_protection_argument); info UiProtected $($info.UiProtected)); $($ui.reason); blocks: $($ui.blocks)"
}
finally {
    if ($null -ne $info) {
        try {
            $provider.Remove($info.Certificate)
            $left = @(Get-ChildItem -Path "Cert:\$($settings.store_location)\$($settings.store_name)" | Where-Object { $_.Thumbprint -eq $info.Thumbprint }).Count
            Write-Step 'delete' ($left -eq 0) "certificate and key removed; $left left in the store (must be 0)"
        } catch { Write-Step 'delete' $false "removal failed: $($_.Exception.Message); remove certificate $($info.Thumbprint) from Cert:\$($settings.store_location)\$($settings.store_name) by hand" }
    }
}
Write-Host "S2 RESULT: $(if ($script:failures -eq 0) { 'PASS' } else { "FAIL ($script:failures step(s))" })"
exit $(if ($script:failures -eq 0) { 0 } else { 1 })
