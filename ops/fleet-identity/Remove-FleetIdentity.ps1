#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Removes the fleet-test workload identity and everything the bootstrap made (fleet identity design v2 section 5),
  under the operator's EXISTING Azure CLI sign-in, then verifies every count is 0.
.DESCRIPTION
  Remove-FleetIdentity.ps1 -Values <private values file>
  Refuses, before deleting anything, a resource group that does not carry the rehearsal tag or that holds a resource
  without it. Safe to run again after a partial run. Exit codes: 0 removed and verified, 1 error, 2 named refusal.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string] $Values)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'
. (Join-Path $PSScriptRoot 'lib' 'FleetIdentity.ps1')

try {
    $null = Remove-FleetIdentity -Client (New-BootstrapClient) -ValuesPath $Values
    exit 0
} catch [StampRefusal] {
    Write-Error -Message "REFUSED: $($_.Exception.Reason): $($_.Exception.Message)" -ErrorAction Continue
    exit 2
} catch {
    if ($_.Exception.Message -like 'refused: *') { Write-Error -Message "REFUSED: $($_.Exception.Message)" -ErrorAction Continue; exit 2 }
    throw
}
