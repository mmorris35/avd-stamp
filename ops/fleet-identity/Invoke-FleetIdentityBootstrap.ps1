#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Creates the fleet-test workload identity (fleet identity design v2 section 4) under the operator's EXISTING Azure CLI
  sign-in (device code). This script never signs in and never handles a token: every call goes through the repository's
  one REST transport (lib/identity/BootstrapClient.ps1 on lib/clients) with the operator's delegated token held in memory there.
.DESCRIPTION
  Invoke-FleetIdentityBootstrap.ps1 -Values <private values file> -Certificate <public .cer>
  Invoke-FleetIdentityBootstrap.ps1 -Values <private values file> -EnableLocationPolicy
  The first form: pre-checks, resource group, the J3 plan with -Profile fleet-test, the named location and the
  report-only location policy, the section 2 read-back. The second form, run only after the section 7 proof, switches
  the location policy on after a typed confirmation of the tenant. Exit codes: 0 ok, 1 error, 2 named refusal.
#>
[CmdletBinding(DefaultParameterSetName = 'Create')]
param(
    [Parameter(Mandatory)][string] $Values,
    [Parameter(Mandatory, ParameterSetName = 'Create')][string] $Certificate,
    [Parameter(Mandatory, ParameterSetName = 'Enable')][switch] $EnableLocationPolicy
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'
. (Join-Path $PSScriptRoot 'lib' 'FleetIdentity.ps1')

try {
    $client = New-BootstrapClient
    if ($EnableLocationPolicy) {
        $null = Invoke-FleetIdentityBootstrap -Client $client -ValuesPath $Values -EnableLocationPolicy
    } else {
        $null = Invoke-FleetIdentityBootstrap -Client $client -ValuesPath $Values -CertificatePath $Certificate
    }
    exit 0
} catch [StampRefusal] {
    Write-Error -Message "REFUSED: $($_.Exception.Reason): $($_.Exception.Message)" -ErrorAction Continue
    exit 2
} catch {
    if ($_.Exception.Message -like 'refused: *') { Write-Error -Message "REFUSED: $($_.Exception.Message)" -ErrorAction Continue; exit 2 }
    throw
}
