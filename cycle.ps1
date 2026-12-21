#!/usr/bin/env pwsh
<#
.SYNOPSIS
  One scripted stamp cycle against the offline fakes (job J7 check 9; MVP-PLAN row J7).
.DESCRIPTION
  cycle.ps1 -Offline [-BundleDir <path>]
  Runs, as separate stamp.ps1 processes: plan, apply, readback, undo, verify-clean, re-apply (plan + apply), ONE REFUSED
  enforce (the fake reports reportOnlyFailure for one policy; the refusal exit code 2 is asserted), a passing enforce, readback,
  a plain plan + apply AFTER enforce (review B1: the policies must stay enabled and Security Defaults off, with no CA state
  write), undo, verify-clean; then collects every step's bundle (logs and read-back JSON, counts only) under -BundleDir and scans it
  for secrets. Each step's EXIT CODE is asserted, never its text. Nothing here touches a tenant: -Offline is the only mode
  built (a live cycle is the operator's L1/L2 session, MVP-PLAN rows L1 and L2).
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

if (-not $Offline) { Write-Error -Message 'refused: only -Offline is built (the fakes); a live cycle is the operator''s session (MVP-PLAN L1/L2)' -ErrorAction Continue; exit 2 }

$repo = $PSScriptRoot
foreach ($f in 'Common', 'Values', 'Confirm', 'Freshness', 'PriorRecords', 'StateFirewall', 'Readback', 'Clients', 'TerraformArgs', 'CaReadback', 'Singletons', 'breakglass', 'gates/Gates', 'gates/Enforce', 'readback/Assemble', 'undo/Undo') {
    $libPath = Join-Path $repo 'lib'
    foreach ($part in ($f -split '/')) { $libPath = Join-Path $libPath $part }
    . "$libPath.ps1"
}
$fakes = Join-Path $repo 'tests' 'pester' 'fakes' 'Clients.ps1'
. $fakes

# The offline world: a temp dir outside the repo, the fake tenant that passes every gate, a values file naming it.
$root = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-cycle-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $root | Out-Null
$env:STAMP_FAKE_STATE_DIR = Join-Path $root 'fake'
$env:STAMP_FAKE_CLIENTS = $fakes
New-FakeState -Dir $env:STAMP_FAKE_STATE_DIR | Out-Null
Add-FakeStampTenant
$fresh = Join-Path $root 'freshness.json'
[ordered]@{ reviewed_on = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd'); catalog_sha256 = (Get-FileHash -LiteralPath (Join-Path $repo 'data' 'catalog.json') -Algorithm SHA256).Hash.ToLowerInvariant(); reviewer = 'cycle' } | ConvertTo-Json | Set-Content -LiteralPath $fresh -Encoding utf8
$stateDir = Join-Path $root 'state'
$values = Join-Path $root 'values.json'
[ordered]@{
    profile = 'personal-research'; mode = 'CMMC'; prior_records_dir = (Join-Path $root 'prior'); state_dir = $stateDir; state_storage_account = 'ststampexample'; freshness_record = $fresh
    tenant_id = '11111111-2222-3333-4444-555555555555'; subscription_id = '44444444-4444-4444-4444-444444444444'
    stamp_admin_group_id = '22222222-2222-2222-2222-222222222222'; operator_user_object_id = '77777777-7777-7777-7777-777777777777'
    device_group_id = '33333333-3333-3333-3333-333333333333'; resource_group_name = 'rg-stamp-example'
} | ConvertTo-Json | Set-Content -LiteralPath $values -Encoding utf8
if (-not $BundleDir) { $BundleDir = Join-Path $root 'cycle-bundle' }
New-Item -ItemType Directory -Path $BundleDir -Force | Out-Null

$confirm = Get-StampData 'confirmations'
$org = (Read-FakeState).organization
$tenantPair = @([string] $org.default_domain, [string] $org.tenant_id)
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

Invoke-CycleStep -Name 'plan' -Verb plan -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 'apply' -Verb apply -Typed $tenantPair -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 'readback' -Verb readback -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 'undo' -Verb undo -Typed ($tenantPair + @([string] $confirm.phrases.undo)) -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 'verify-clean' -Verb verify-clean -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 're-plan' -Verb plan -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 're-apply' -Verb apply -Typed $tenantPair -ExpectExit 0 | Out-Null
# Review N2: ONE refused enforce inside the cycle. The fake sign-in log shows reportOnlyFailure for one stamped policy
# (the operator would have been prompted): enforce must refuse (exit 2) and change nothing.
$s = Read-FakeState
$firstPolicy = [string] (@($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') })[0].id)
$hit = 0
foreach ($row in $s.sign_ins) { foreach ($a in @($row.appliedConditionalAccessPolicies)) { if ($a.id -eq $firstPolicy -and $hit -eq 0) { $a.result = 'reportOnlyFailure'; $hit = 1 } } }
Save-FakeState $s
Invoke-CycleStep -Name 'enforce (refused)' -Verb enforce -Typed ($tenantPair + @([string] $confirm.phrases.enforce)) -ExpectExit 2 | Out-Null
$afterRefusal = Read-FakeState
$sdStillOn = [bool] $afterRefusal.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled
$anyEnabled = @($afterRefusal.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') -and $_.state -eq 'enabled' }).Count
Write-Information -MessageData "[cycle] after the refused enforce: Security Defaults on = $sdStillOn; stamped policies enabled = $anyEnabled (both must be unchanged)"
if (-not $sdStillOn -or $anyEnabled -ne 0) { $failed++ }
# Clear the failure row, then the passing enforce.
$s = Read-FakeState
foreach ($row in $s.sign_ins) { foreach ($a in @($row.appliedConditionalAccessPolicies)) { if ($a.result -eq 'reportOnlyFailure') { $a.result = [string] $s.signin_result_default } } }
Save-FakeState $s
Invoke-CycleStep -Name 'enforce' -Verb enforce -Typed ($tenantPair + @([string] $confirm.phrases.enforce)) -ExpectExit 0 | Out-Null
Invoke-CycleStep -Name 'readback (enforced)' -Verb readback -ExpectExit 0 | Out-Null
# Review B1 (fix round): a plain plan + apply AFTER the passing enforce. Terraform is the only writer of CA state and the
# apply carries the recorded flag, so every stamped policy stays enabled, Security Defaults stays off, and the fake
# Terraform writes no CA state at all (asserted from the fake tenant and its call log, never from text).
Invoke-CycleStep -Name 're-plan (enforced)' -Verb plan -ExpectExit 0 | Out-Null
$callsBeforeReapply = @((Read-FakeState).calls).Count
Invoke-CycleStep -Name 're-apply (enforced)' -Verb apply -Typed $tenantPair -ExpectExit 0 | Out-Null
$afterReapply = Read-FakeState
$sdStillOff = -not [bool] $afterReapply.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled
$stamped = @($afterReapply.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') })
$stillEnabled = @($stamped | Where-Object { $_.state -eq 'enabled' }).Count
$caStateWrites = @($afterReapply.calls | Select-Object -Skip $callsBeforeReapply | Where-Object { $_ -like 'terraform ca-policy *' }).Count
Write-Information -MessageData "[cycle] after the plain re-apply: Security Defaults off = $sdStillOff; stamped policies enabled = $stillEnabled of $($stamped.Count); CA state writes = $caStateWrites (must be 0)"
if (-not $sdStillOff -or $stamped.Count -eq 0 -or $stillEnabled -ne $stamped.Count -or $caStateWrites -ne 0) { $failed++ }
# After enforce, Security Defaults is off and undo restores it (the record says on), so no extra phrase is asked.
Invoke-CycleStep -Name 'undo (after enforce)' -Verb undo -Typed ($tenantPair + @([string] $confirm.phrases.undo)) -ExpectExit 0 | Out-Null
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
