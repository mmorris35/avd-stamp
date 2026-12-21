#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Licence-free AVD spin-up rehearsal (job J5, brief check 5): plan, typed confirmation of the subscription id, apply,
  then read back that the session host registered (a heartbeat at or after the apply began) and is healthy except the domain
  checks an unjoined host is expected to fail (data rehearsal.session_host_pass). A pre-S1 test harness, never the product path.
.DESCRIPTION
  Start-Rehearsal.ps1 -Values <path to values.json>
  Reads: the values file (subscription_id, resource_group_name, location, state_dir, vm_size), data/avd.json
  "rehearsal", `az account show`, `az provider show`, the ARM session hosts list. Writes: <state_dir>/rehearsal.tfvars.json
  and the Terraform state in <state_dir> (private, outside the repo). Exit codes: 0 ok, 1 error, 2 named refusal or failure.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string] $Values)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

. (Join-Path $PSScriptRoot 'lib' 'Rehearsal.ps1')
if ($env:STAMP_REHEARSAL_FAKES) {
    # Offline harness only: fake az, terraform and clock from the repo's own tests/pester/fakes/, nowhere else.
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

    Test-DesktopVirtualizationProvider -Az $az | Out-Null
    $null = Show-RehearsalSubscription -Az $az -ExpectedId $sub           # [S3] name and id, before anything is planned
    $varFile = Write-RehearsalVarFile -Values $run.values -Path $run.paths.varfile

    $init = Invoke-RehearsalTerraform -Tf $tf -Arguments (@('init', '-no-color', '-input=false', '-lockfile=readonly') + $run.backendArgs)
    if ($init.exit -ne 0) { throw (New-Refusal 'terraform-init-failed' "terraform init exited $($init.exit)") }
    $plan = Invoke-RehearsalTerraform -Tf $tf -Arguments @('plan', '-no-color', '-input=false', "-var-file=$varFile")
    if ($plan.exit -ne 0) { throw (New-Refusal 'terraform-plan-failed' "terraform plan exited $($plan.exit)") }

    Confirm-RehearsalSubscriptionId -ExpectedId $sub | Out-Null       # the typed gate, after the plan was shown
    $applyBegan = [datetime] $run.clients.clock.Now()                 # the heartbeat reference: registration happens during the apply
    $apply = Invoke-RehearsalTerraform -Tf $tf -Arguments @('apply', '-no-color', '-input=false', '-auto-approve', "-var-file=$varFile")
    if ($apply.exit -ne 0) { throw (New-Refusal 'terraform-apply-failed' "terraform apply exited $($apply.exit); run Stop-Rehearsal to clean up") }

    $hostPool = Get-RehearsalOutput -Tf $tf -Name 'host_pool_name'
    $extCount = Get-RehearsalOutput -Tf $tf -Name 'entra_join_extension_count'
    Write-StampLog "applied: resource group $rg, host pool $hostPool, entra_join_extension_count $extCount"
    if ($extCount -cne '0') { throw (New-Refusal 'entra-join-extension-present' "failed: entra_join_extension_count is $extCount, not 0; run Stop-Rehearsal to clean up") }

    # [S1] Spin-up proof: the agent registered and is healthy except the expected unjoined checks (counts only). Not
    # proof that a user can connect: the rehearsal host joins nothing.
    $sh = Wait-RehearsalSessionHost -Az $az -Clock $run.clients.clock -SubscriptionId $sub -ResourceGroup $rg -HostPool $hostPool -Rules $run.rules -Since $applyBegan
    Write-StampLog "rehearsal up: $($sh.registered) session host(s), status $($sh.status), registered and healthy except the expected unjoined checks. Tear down with Stop-Rehearsal.ps1 -Values $Values"
    exit 0
} catch [StampRefusal] {
    Write-Error -Message "REFUSED: $($_.Exception.Reason): $($_.Exception.Message)" -ErrorAction Continue
    exit 2
}
