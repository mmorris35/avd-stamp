#!/usr/bin/env pwsh
<#
.SYNOPSIS
  One scripted stamp cycle against the offline fakes (-Offline, job J7 check 9). It never runs against a real tenant: it ends
  with undo, which would remove a desktop that is in use.
.DESCRIPTION
  cycle.ps1 -Offline [-BundleDir <path>]
  Runs, as separate stamp.ps1 processes: plan, apply, readback, undo, verify-clean, ONE REFUSED re-plan (the deleted VM's
  Entra device is still there; exit 2 asserted, then the device is removed from the fake tenant as the operator would),
  re-apply (plan + apply; after every apply the read-back's changes_not_in_plan must be 0), ONE REFUSED
  enforce (the fake reports reportOnlyFailure for one policy; the refusal exit code 2 is asserted), a passing enforce, readback,
  a plain plan + apply AFTER enforce (review B1: the policies must stay enabled and Security Defaults off, with no CA state
  write), undo, verify-clean; then collects every step's bundle (logs and read-back JSON, counts only) under -BundleDir and scans it
  for secrets. Each step's EXIT CODE is asserted, never its text. Nothing here touches a tenant.

  Exit codes: 0 every step as expected; 1 a step's exit code differed (named); 2 refused (no -Offline).
#>
[CmdletBinding()]
param(
    [switch] $Offline,
    [string] $BundleDir
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

if (-not $Offline) { Write-Error -Message 'refused: give -Offline; the cycle runs against the fakes only' -ErrorAction Continue; exit 2 }

$repo = $PSScriptRoot
foreach ($f in 'Common', 'Values', 'Confirm', 'Freshness', 'PriorRecords', 'StateFirewall', 'Readback', 'Clients', 'TerraformArgs', 'CaReadback', 'Singletons', 'breakglass', 'gates/Gates', 'gates/Enforce', 'readback/Assemble', 'undo/Undo') {
    $libPath = Join-Path $repo 'lib'
    foreach ($part in ($f -split '/')) { $libPath = Join-Path $libPath $part }
    . "$libPath.ps1"
}
$fakes = Join-Path $repo 'tests' 'pester' 'fakes' 'Clients.ps1'
. $fakes

# The offline world: a temp dir outside the repo, the fake tenant that passes every gate, a values file naming it.
. (Join-Path $repo 'tests' 'pester' 'fakes' 'OfflineWorld.ps1')
$world = New-OfflineStampWorld -Root (Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-cycle-" + [guid]::NewGuid().ToString('N').Substring(0, 8)))   # the one shared setup (ui.ps1 -Offline uses it too)
$root = [string] $world.root
$stateDir = [string] $world.state_dir
$values = [string] $world.values
if (-not $BundleDir) { $BundleDir = Join-Path $root 'cycle-bundle' }
New-Item -ItemType Directory -Path $BundleDir -Force | Out-Null

$confirm = Get-StampData 'confirmations'
$applyTyped = @([string] $confirm.phrases.apply)
$pwsh = (Get-Process -Id $PID).Path
$steps = [System.Collections.Generic.List[object]]::new()
$failed = 0

function Invoke-CycleStep {
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][string] $Verb, [string[]] $Typed = @(), [Parameter(Mandatory)][int] $ExpectExit)
    $stdin = ($Typed -join "`n") + "`n"
    $out = $stdin | & $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'stamp.ps1') $Verb -Values $values 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    $ok = ($code -eq $ExpectExit)
    if (-not $ok) { $script:failed++ }
    Write-Information -MessageData ("[cycle] {0,-22} {1,-13} exit {2} (expected {3}) {4}" -f $Name, $Verb, $code, $ExpectExit, $(if ($ok) { 'ok' } else { 'FAILED' }))
    if (-not $ok) { $out | ForEach-Object { Write-Information -MessageData "    $_" } }
    $script:steps.Add([ordered]@{ step = $Name; verb = $Verb; exit = $code; expected = $ExpectExit; ok = $ok })
    return $code
}

function Assert-CycleApplyInPlan {
    # D3 (owner's check): after an apply step, its read-back must count 0 changes that were not in the recorded plan. Read
    # from the read-back JSON, never from text.
    param([Parameter(Mandatory)][string] $Name)
    $latest = Join-Path $stateDir 'readback' 'readback-latest.json'
    $rb = if (Test-Path -LiteralPath $latest) { Read-JsonFile $latest } else { $null }
    $n = if ($null -ne $rb -and $rb.verb -eq 'apply' -and $rb.counts.Contains('changes_not_in_plan')) { [int] $rb.counts.changes_not_in_plan } else { -1 }
    Write-Information -MessageData "[cycle] after $Name`: changes_not_in_plan = $n (must be 0; -1 means the apply read-back was not found)"
    if ($n -ne 0) { $script:failed++ }
}

Invoke-CycleStep -Name 'plan' -Verb plan -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 'apply' -Verb apply -Typed $applyTyped -ExpectExit 0 | Out-Null
Assert-CycleApplyInPlan -Name 'apply'
Invoke-CycleStep -Name 'readback' -Verb readback -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 'undo' -Verb undo -Typed @([string] $confirm.phrases.undo) -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 'verify-clean' -Verb verify-clean -ExpectExit 0 | Out-Null
# C5: undo deleted the VM, and its Entra device is still there (the fake leaves it, as the service does). A second stamp
# could not join, so the plan must refuse (exit 2) until the operator has deleted the device. The cycle asserts the
# refusal, does the operator's step on the fake tenant, and plans again.
Invoke-CycleStep -Name 're-plan (refused)' -Verb plan -ExpectExit 2 | Out-Null
$vmName = [string] (Get-StampData 'avd').session_host.vm_name
$s = Read-FakeState
$gone = @($s.devices | Where-Object { $_.displayName -eq $vmName } | ForEach-Object { [string] $_.id })
$leftoverDevices = $gone.Count
$s.devices = @($s.devices | Where-Object { [string] $_.id -notin $gone })
foreach ($g in $s.groups) { $g.members = @($g.members | Where-Object { [string] $_ -notin $gone }) }   # as in Entra
Save-FakeState $s
Write-Information -MessageData "[cycle] the operator's step: $leftoverDevices leftover device(s) with the session host's name removed from the fake tenant (must be 1)"
if ($leftoverDevices -ne 1) { $failed++ }
Invoke-CycleStep -Name 're-plan' -Verb plan -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 're-apply' -Verb apply -Typed $applyTyped -ExpectExit 0 | Out-Null
Assert-CycleApplyInPlan -Name 're-apply'
# Review N2: ONE refused enforce inside the cycle. The fake sign-in log shows reportOnlyFailure for one stamped policy
# (the operator would have been prompted): enforce must refuse (exit 2) and change nothing.
$s = Read-FakeState
$firstPolicy = [string] (@($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') })[0].id)
$hit = 0
foreach ($row in $s.sign_ins) { foreach ($a in @($row.appliedConditionalAccessPolicies)) { if ($a.id -eq $firstPolicy -and $hit -eq 0) { $a.result = 'reportOnlyFailure'; $hit = 1 } } }
Save-FakeState $s
Invoke-CycleStep -Name 'enforce (refused)' -Verb enforce -Typed @([string] $confirm.phrases.enforce) -ExpectExit 2 | Out-Null
$afterRefusal = Read-FakeState
$sdStillOn = [bool] $afterRefusal.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled
$anyEnabled = @($afterRefusal.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') -and $_.state -eq 'enabled' }).Count
Write-Information -MessageData "[cycle] after the refused enforce: Security Defaults on = $sdStillOn; stamped policies enabled = $anyEnabled (both must be unchanged)"
if (-not $sdStillOn -or $anyEnabled -ne 0) { $failed++ }
# Clear the failure row, then the passing enforce.
$s = Read-FakeState
foreach ($row in $s.sign_ins) { foreach ($a in @($row.appliedConditionalAccessPolicies)) { if ($a.result -eq 'reportOnlyFailure') { $a.result = [string] $s.signin_result_default } } }
Save-FakeState $s
Invoke-CycleStep -Name 'enforce' -Verb enforce -Typed @([string] $confirm.phrases.enforce) -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 'readback (enforced)' -Verb readback -ExpectExit 0 | Out-Null
# Review B1 (fix round): a plain plan + apply AFTER the passing enforce. Terraform is the only writer of CA state and the
# apply carries the recorded flag, so every stamped policy stays enabled, Security Defaults stays off, and the fake
# Terraform writes no CA state at all (asserted from the fake tenant and its call log, never from text).
Invoke-CycleStep -Name 're-plan (enforced)' -Verb plan -ExpectExit 0 | Out-Null
$callsBeforeReapply = @((Read-FakeState).calls).Count
Invoke-CycleStep -Name 're-apply (enforced)' -Verb apply -Typed $applyTyped -ExpectExit 0 | Out-Null
Assert-CycleApplyInPlan -Name 're-apply (enforced)'
$afterReapply = Read-FakeState
$sdStillOff = -not [bool] $afterReapply.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled
$stamped = @($afterReapply.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') })
$stillEnabled = @($stamped | Where-Object { $_.state -eq 'enabled' }).Count
$caStateWrites = @($afterReapply.calls | Select-Object -Skip $callsBeforeReapply | Where-Object { $_ -like 'terraform ca-policy *' }).Count
Write-Information -MessageData "[cycle] after the plain re-apply: Security Defaults off = $sdStillOff; stamped policies enabled = $stillEnabled of $($stamped.Count); CA state writes = $caStateWrites (must be 0)"
if (-not $sdStillOff -or $stamped.Count -eq 0 -or $stillEnabled -ne $stamped.Count -or $caStateWrites -ne 0) { $failed++ }
# After enforce, Security Defaults is off and undo restores it (the record says on), so no extra phrase is asked.
Invoke-CycleStep -Name 'undo (after enforce)' -Verb undo -Typed @([string] $confirm.phrases.undo) -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 'verify-clean (final)' -Verb verify-clean -ExpectExit 0 | Out-Null

# The bundle: every step's run bundle (log + read-back JSON) copied under one dir, plus the step table; scanned for secrets.
$runBundles = Join-Path $stateDir ([string] (Get-StampData 'gates').bundle.dir)
if (Test-Path -LiteralPath $runBundles) { Copy-Item -LiteralPath $runBundles -Destination (Join-Path $BundleDir 'runs') -Recurse -Force }
Write-JsonFile -Path (Join-Path $BundleDir 'steps.json') -Value @{ steps = @($steps); failed = $failed; written_utc = (Get-Date).ToUniversalTime().ToString('o') }
$hits = Test-RunBundle -Dir $BundleDir
Write-Information -MessageData "[cycle] bundle $BundleDir : $(@(Get-ChildItem -LiteralPath $BundleDir -Recurse -File).Count) file(s); forbidden-pattern hits $hits"
if ($hits -gt 0) { $failed++ }
Write-Information -MessageData "[cycle] steps $($steps.Count), failed $failed"
exit $(if ($failed -eq 0) { 0 } else { 1 })
