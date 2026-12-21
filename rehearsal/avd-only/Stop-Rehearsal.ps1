#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Tears the AVD rehearsal down (job J5, brief check 5): destroy, then VERIFY (the group is gone and nothing carries the
  rehearsal tag; the tag listing is eventually consistent, so it is polled up to data leftover_wait_minutes), then delete the
  state file and its .backup. Refuses a resource group without the rehearsal prefix.
  In existing-group mode (values use_existing_group true) the group is kept: only the tagged-leftover check runs.
.DESCRIPTION
  Stop-Rehearsal.ps1 -Values <path to values.json>
  Reads: the values file, data/avd.json "rehearsal", `az account show`, `az group exists`, `az resource list --tag`,
  `az network watcher list`. Exit codes: 0 clean, 1 error, 2 named refusal (state kept for another attempt).
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string] $Values)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

. (Join-Path $PSScriptRoot 'lib' 'Rehearsal.ps1')
if ($env:STAMP_REHEARSAL_FAKES) {
    $fakesDir = [System.IO.Path]::GetFullPath((Join-Path (Get-RehearsalRepoRoot) 'tests' 'pester' 'fakes')) + [System.IO.Path]::DirectorySeparatorChar
    $fakeFile = [System.IO.Path]::GetFullPath($env:STAMP_REHEARSAL_FAKES)
    if (-not $fakeFile.StartsWith($fakesDir, [System.StringComparison]::Ordinal) -or -not (Test-Path -LiteralPath $fakeFile -PathType Leaf)) {
        Write-Error -Message "refused: STAMP_REHEARSAL_FAKES must be a file under $fakesDir (got $fakeFile)" -ErrorAction Continue; exit 2
    }
    . $fakeFile
}

try {
    $run = Initialize-RehearsalRun -ValuesPath $Values
    $az = $run.clients.az
    $tf = $run.clients.terraform
    $sub = [string] $run.values.subscription_id
    $rg = [string] $run.values.resource_group_name

    $null = Show-RehearsalSubscription -Az $az -ExpectedId $sub
    $varFile = Write-RehearsalVarFile -Values $run.values -Path $run.paths.varfile

    $init = Invoke-RehearsalTerraform -Tf $tf -Arguments (@('init', '-no-color', '-input=false', '-lockfile=readonly') + $run.backendArgs)
    if ($init.exit -ne 0) { throw (New-Refusal 'terraform-init-failed' "terraform init exited $($init.exit)") }
    $destroy = Invoke-RehearsalTerraform -Tf $tf -Arguments @('destroy', '-no-color', '-input=false', '-auto-approve', "-var-file=$varFile")
    if ($destroy.exit -ne 0) { throw (New-Refusal 'terraform-destroy-failed' "terraform destroy exited $($destroy.exit); state kept, run Stop-Rehearsal again") }

    $keep = Test-RehearsalExistingGroup -Values $run.values      # existing-group mode keeps the group (design v2 section 6)
    $clean = Test-RehearsalClean -Az $az -Clock $run.clients.clock -ResourceGroup $rg -Location ([string] $run.values.location) -Rules $run.rules -KeepGroup:$keep
    $removed = Remove-RehearsalState -Paths $run.paths
    Write-StampLog "rehearsal down: group exists $($clean.group_exists) (kept: $keep); leftovers $($clean.leftovers); network watchers left in place $($clean.network_watchers); state files removed $removed"
    exit 0
} catch [StampRefusal] {
    Write-Error -Message "REFUSED: $($_.Exception.Reason): $($_.Exception.Message)" -ErrorAction Continue
    exit 2
}
