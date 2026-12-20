# Shared helpers for the J3 (identity, signer, endpoint) tests. Dot-sourced from each *.Tests.ps1 BeforeAll.
Set-StrictMode -Version Latest
$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
. (Join-Path $script:RepoRoot 'lib' 'identity' 'IdentityPermissions.ps1')
. (Join-Path $script:RepoRoot 'lib' 'identity' 'Assertion.ps1')
. (Join-Path $script:RepoRoot 'lib' 'identity' 'BootstrapPlan.ps1')
. (Join-Path $script:RepoRoot 'signers' 'Signer.ps1')
. (Join-Path $script:RepoRoot 'lib' 'assertion-endpoint' 'AssertionEndpoint.ps1')

$script:TestTenantId = '00000000-0000-0000-0000-000000000000'
$script:TestClientId = '11111111-1111-1111-1111-111111111111'
$script:TestSubscriptionId = '22222222-2222-2222-2222-222222222222'

function Get-RepoRoot { $script:RepoRoot }

function New-TestSignerPair {
    # The software signer with its test-only in-memory key (valid only under Pester).
    $signer = Get-Signer -Name 'software'
    $info = Get-SignerInfo -Signer $signer -Options @{ KeySource = 'test-in-memory'; ClientId = $script:TestClientId }
    [pscustomobject]@{ Signer = $signer; Info = $info }
}

function New-TestRunDir {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("avd-stamp-j3-" + [guid]::NewGuid().ToString('N').Substring(0, 12))
    New-Item -ItemType Directory -Path $path | Out-Null
    $path
}

function Invoke-EndpointRequest {
    param(
        [Parameter(Mandatory)][string] $Url,
        [string] $Token,
        [string] $Method = 'GET',
        [string] $Audience = 'api://AzureADTokenExchange',
        [switch] $NoAudience,
        [switch] $NoHeader
    )
    $uri = if ($NoAudience) { $Url } else { "$Url`?audience=$([uri]::EscapeDataString($Audience))" }
    $headers = @{ Accept = 'application/json' }
    if (-not $NoHeader) { $headers['Authorization'] = "Bearer $Token" }
    $r = Invoke-WebRequest -Uri $uri -Method $Method -Headers $headers -SkipHttpErrorCheck -UseBasicParsing -TimeoutSec 15
    [pscustomobject]@{ Status = [int] $r.StatusCode; Body = [string] $r.Content }
}

function Get-TrackedFiles {
    param([string] $Root)
    if (-not $Root) { $Root = $script:RepoRoot }
    @(& git -C $Root ls-files)
}
