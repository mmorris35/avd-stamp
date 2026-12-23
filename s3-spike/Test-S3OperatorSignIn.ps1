#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Spike S3 (J12 check 9): proves, on the operator's own machine against the real tenant, that the operator's own Graph sign-in
  works end to end and READ-ONLY: Policy.Read.All only, the browser, the loopback answer, the token's tenant, account and
  client checks, and one read, the Conditional Access policy COUNT. For the operator, not CI. PR #20 stays draft until this
  passes on a real tenant.
.DESCRIPTION
  pwsh -File s3-spike/Test-S3OperatorSignIn.ps1 -Values <path>      (az login first, as the operator; the values file names tenant_id)
  Steps, each printed PASS or FAIL, the script exiting non-zero on any FAIL or refusal:
    1. values:   tenant_id read from the values file
    2. scopes:   the sign-in happens here (the browser opens; the page names the data client); the token's scope NAMES are
                 listed and must include every scope asked for (data/identity-fence.json delegated_scopes.read: Policy.Read.All)
    3. tenant:   the token's tid equals the values tenant_id (the lib refuses a mismatch by name before anything is called)
    4. client:   the token's appid equals data/operator-signin.json client_id
    5. policies: GET /identity/conditionalAccess/policies through the bootstrap client (the same cached sign-in): the COUNT only
  Nothing is written anywhere; nothing is printed but PASS/FAIL lines, scope names, the compared ids and the count: never a
  token, a code or a verifier. -Seams <file under tests/pester/fakes/> is the offline test's hook: it must define New-S3Seams
  returning @{ Transport; AzInvoker; Browser }, the same three seams New-StampClients takes.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string] $Values, [string] $Seams)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
foreach ($f in 'Common', 'Values', 'Readback', 'Clients') { . (Join-Path $repo 'lib' "$f.ps1") }

$script:failures = 0
$clients = $null
function Write-Step { param([string] $Name, [bool] $Ok, [string] $Detail) if (-not $Ok) { $script:failures++ }; Write-Host ("S3 {0,-4} {1,-9} {2}" -f $(if ($Ok) { 'PASS' } else { 'FAIL' }), $Name, $Detail) }

try {
    if ($env:STAMP_FAKE_CLIENTS) { throw (New-Refusal 'fakes-set' 'refused: STAMP_FAKE_CLIENTS is set; the S3 spike runs the LIVE client set (with -Seams scripted, or against the tenant), never the fakes') }
    $v = Get-StampValues -Path $Values
    $tenant = [string] $v['tenant_id']
    Write-Step 'values' (-not [string]::IsNullOrWhiteSpace($tenant)) "tenant_id $tenant"
    $seamArgs = @{}
    if ($Seams) {
        $fakesDir = [System.IO.Path]::GetFullPath((Join-Path $repo 'tests' 'pester' 'fakes')) + [System.IO.Path]::DirectorySeparatorChar
        $seamFile = [System.IO.Path]::GetFullPath($Seams)
        if (-not $seamFile.StartsWith($fakesDir, [System.StringComparison]::Ordinal)) { throw (New-Refusal 'seams-outside-fakes' "refused: -Seams must be a file under $fakesDir") }
        . $seamFile
        $s = New-S3Seams -Values $v
        $seamArgs = @{ Transport = $s.Transport; AzInvoker = $s.AzInvoker; Browser = $s.Browser }
        Write-Host 'S3 seams: scripted (offline test); no tenant is touched'
    }
    $clients = New-StampClients -Values $v @seamArgs
    $asked = @(Get-OperatorSignInScopes -Verb 'fence-read')
    $clients.signin.Request('S3 spike (read-only)', $asked)
    Write-Host "S3: asking for $($asked -join ', ') only (data/identity-fence.json delegated_scopes.read); the browser opens now"
    $scopes = @($clients.operator.GetScopes())
    $missing = @($asked | Where-Object { $_ -cnotin $scopes })
    Write-Step 'scopes' ($missing.Count -eq 0) "token scopes: $($scopes -join ' ')$(if ($missing.Count -gt 0) { "; MISSING $($missing -join ', ')" })"
    $id = $clients.signin.Identity()
    $clientId = [string] (Get-StampData 'operator-signin').client_id
    Write-Step 'tenant' ([string] $id.tid -ceq $tenant) "token tid $($id.tid); values tenant_id $tenant"
    Write-Step 'client' ([string] $id.appid -ceq $clientId) "token appid $($id.appid); data client_id $clientId"
    $count = @($clients.bootstrap.List('https://graph.microsoft.com/v1.0/identity/conditionalAccess/policies')).Count
    Write-Step 'policies' $true "Conditional Access policies in the tenant: $count (count only; nothing written)"
    Write-Step 'signins' ([int] $clients.signin.Count() -eq 1) "browser sign-ins this run: $($clients.signin.Count()) (must be 1)"
} catch {
    $ex = $_.Exception
    while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
    if ($ex -is [StampRefusal]) { Write-Step 'refused' $false "$($ex.Reason): $($ex.Message)" } else { Write-Step 'error' $false $_.Exception.Message }
}
if ($null -ne $clients -and $clients.signin.Consented()) { foreach ($line in @(Get-OperatorSignInAfterText)) { Write-Host "S3: $line" } }   # also after a refusal: the consent was given
if ($script:failures -gt 0) { Write-Host "S3: FAIL ($script:failures)"; exit 1 }
Write-Host 'S3: PASS'
exit 0
