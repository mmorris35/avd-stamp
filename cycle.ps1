#!/usr/bin/env pwsh
<#
.SYNOPSIS
  One scripted stamp cycle: against the offline fakes (-Offline, job J7 check 9) or the operator's first live session
  (-Live, MVP-PLAN row L1; job J8b check 4).
.DESCRIPTION
  cycle.ps1 -Offline [-BundleDir <path>]
  Runs, as separate stamp.ps1 processes: plan, apply, readback, undo, verify-clean, ONE REFUSED re-plan (the deleted VM's
  Entra device is still there; exit 2 asserted, then the device is removed from the fake tenant as the operator would),
  re-apply (plan + apply; after every apply the read-back's changes_not_in_plan must be 0), ONE REFUSED
  enforce (the fake reports reportOnlyFailure for one policy; the refusal exit code 2 is asserted), a passing enforce, readback,
  a plain plan + apply AFTER enforce (review B1: the policies must stay enabled and Security Defaults off, with no CA state
  write), undo, verify-clean; then collects every step's bundle (logs and read-back JSON, counts only) under -BundleDir and scans it
  for secrets. Each step's EXIT CODE is asserted, never its text. Nothing here touches a tenant.

  cycle.ps1 -Live -Values <path> [-BundleDir <path>]
  The L1 sequence against the real tenant, as separate stamp.ps1 processes with the live clients: plan (the J7 gates, each a
  named refusal), apply, readback, undo, verify-clean. Before anything runs it refuses by name unless: -Values names a readable
  values file (profile, mode, dirs: lib/Values.ps1); STAMP_FAKE_CLIENTS is unset (a live cycle never runs on the fakes); the
  operator typed the tenant pair (the default domain and the tenant id, the latter equal to the values file's tenant_id) and the
  undo phrase. The typed lines are handed to the confirming steps (apply, undo) through stdin; Graph checks the pair there. The
  first step with an unexpected exit code stops the cycle (a refusal, exit 2, is passed through; anything else is 1). The
  bundle goes under -BundleDir (default: <state_dir>/cycle-bundles/<stamp>) and is scanned for secrets like the offline one.
  Exit codes: 0 every step as expected; 1 a step's exit code differed (named); 2 refused (no mode, both modes, -Live without
  its inputs, or a live step refused).
#>
[CmdletBinding()]
param(
    [switch] $Offline,
    [switch] $Live,
    [string] $Values,
    [string] $BundleDir
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

if ($Offline -and $Live) { Write-Error -Message 'refused: -Offline and -Live together; one cycle is one mode' -ErrorAction Continue; exit 2 }
if (-not $Offline -and -not $Live) { Write-Error -Message 'refused: give -Offline (the fakes) or -Live -Values <path> (the operator''s L1 session, MVP-PLAN L1)' -ErrorAction Continue; exit 2 }

$repo = $PSScriptRoot
foreach ($f in 'Common', 'Values', 'Confirm', 'Freshness', 'PriorRecords', 'StateFirewall', 'Readback', 'Clients', 'TerraformArgs', 'CaReadback', 'Singletons', 'breakglass', 'gates/Gates', 'gates/Enforce', 'readback/Assemble', 'undo/Undo') {
    $libPath = Join-Path $repo 'lib'
    foreach ($part in ($f -split '/')) { $libPath = Join-Path $libPath $part }
    . "$libPath.ps1"
}
$fakes = Join-Path $repo 'tests' 'pester' 'fakes' 'Clients.ps1'
. $fakes

if ($Live) {
    # J8b check 4: the refusals, each by name, BEFORE any stamp.ps1 process runs. Nothing below this block runs for -Live.
    if ([string]::IsNullOrWhiteSpace($Values)) { Write-Error -Message 'refused: live-values-missing: -Live needs -Values <path>, the operator''s values file (never committed)' -ErrorAction Continue; exit 2 }
    if ($env:STAMP_FAKE_CLIENTS) { Write-Error -Message 'refused: live-with-fakes: STAMP_FAKE_CLIENTS is set; a live cycle never runs on the fakes (unset it, or use -Offline)' -ErrorAction Continue; exit 2 }
    try { $v = Get-StampValues -Path $Values } catch {
        $ex = $_.Exception
        while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
        Write-Error -Message "refused: live-values-invalid: $($ex.Message)" -ErrorAction Continue; exit 2
    }
    $expectedTenant = [string] $(if ($v.ContainsKey('tenant_id')) { $v['tenant_id'] } else { '' })
    if ([string]::IsNullOrWhiteSpace($expectedTenant)) { Write-Error -Message "refused: live-values-missing-key: the values file has no 'tenant_id' (data/gates.json values_keys account_guard)" -ErrorAction Continue; exit 2 }
    $confirm = Get-StampData 'confirmations'
    Write-Information -MessageData "[cycle] live: profile $($v.profile), mode $($v.mode), tenant $expectedTenant."
    # The yes apply asks for is given by starting this cycle.
    Show-PhraseRequest -Name 'undo' -Data $confirm -About 'cycle'
    $typedUndo = (Read-TypedLine -Prompt ([string] $confirm.prompts.entry)).Trim()
    if ($typedUndo -cne [string] $confirm.phrases.undo) { Write-Error -Message 'refused: live-undo-phrase-mismatch: the typed phrase is not the undo phrase (data/confirmations.json)' -ErrorAction Continue; exit 2 }
    # With Security Defaults already off, apply and maybe undo ask one more phrase each: ask now, or the cycle would stop on it
    # half way. If the setting can't be read here, the plan step fails on the same cause and says it.
    $extra = [ordered]@{ apply = @(); undo = @() }
    try { $extra = Get-CycleExtraPhrases -Graph (New-StampClients -Values $v).graph }
    catch { Write-Information -MessageData "[cycle] Security Defaults could not be read before the start: $($_.Exception.Message)" }
    try { foreach ($name in @($extra.apply) + @($extra.undo)) { Confirm-TypedPhrase -Name $name | Out-Null } }
    catch { Write-Error -Message "refused: live-extra-phrase-mismatch: $($_.Exception.Message)" -ErrorAction Continue; exit 2 }
    $liveStateDir = Resolve-PriorRecordsDir -Dir ([string] $v.state_dir)
    if (-not $BundleDir) { $BundleDir = Join-Path $liveStateDir 'cycle-bundles' ((Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')) }
    New-Item -ItemType Directory -Path $BundleDir -Force | Out-Null
    $pwsh = (Get-Process -Id $PID).Path
    $steps = [System.Collections.Generic.List[object]]::new()
    $plan = @(
        [ordered]@{ name = 'plan'; verb = 'plan'; typed = @() },
        [ordered]@{ name = 'apply'; verb = 'apply'; typed = @([string] $confirm.phrases.apply) + @($extra.apply | ForEach-Object { [string] $confirm.phrases[$_] }) },
        [ordered]@{ name = 'readback'; verb = 'readback'; typed = @() },
        [ordered]@{ name = 'undo'; verb = 'undo'; typed = @($extra.undo | ForEach-Object { [string] $confirm.phrases[$_] }) + @($typedUndo) },
        [ordered]@{ name = 'verify-clean'; verb = 'verify-clean'; typed = @() }
    )
    $stopped = 0
    foreach ($st in $plan) {
        $stdin = (@($st.typed) -join "`n") + "`n"
        $out = $stdin | & $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'stamp.ps1') $st.verb -Values $Values 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
        $ok = ($code -eq 0)
        Write-Information -MessageData ("[cycle] {0,-14} {1,-13} exit {2} (expected 0) {3}" -f $st.name, $st.verb, $code, $(if ($ok) { 'ok' } else { 'STOPPED' }))
        foreach ($l in $out) { Write-Information -MessageData "    $l" }
        $steps.Add([ordered]@{ step = $st.name; verb = $st.verb; exit = $code; expected = 0; ok = $ok })
        if (-not $ok) { $stopped = $code; break }
    }
    $runBundles = Join-Path $liveStateDir ([string] (Get-StampData 'gates').bundle.dir)
    if (Test-Path -LiteralPath $runBundles) { Copy-Item -LiteralPath $runBundles -Destination (Join-Path $BundleDir 'runs') -Recurse -Force }
    Write-JsonFile -Path (Join-Path $BundleDir 'steps.json') -Value @{ mode = 'live'; steps = @($steps); stopped_at_exit = $stopped; written_utc = (Get-Date).ToUniversalTime().ToString('o') }
    $hits = Test-RunBundle -Dir $BundleDir
    Write-Information -MessageData "[cycle] bundle $BundleDir : $(@(Get-ChildItem -LiteralPath $BundleDir -Recurse -File).Count) file(s); forbidden-pattern hits $hits"
    Write-Information -MessageData "[cycle] live steps run $($steps.Count) of $($plan.Count)$(if ($stopped -ne 0) { "; stopped at exit $stopped" })"
    if ($hits -gt 0) { exit 1 }
    if ($stopped -eq 2) { exit 2 }
    exit $(if ($stopped -eq 0) { 0 } else { 1 })
}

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
    state_resource_group_name = 'rg-stamp-state-example'; location = 'eastus'
    # J9: the emergency group id the fake seeds (cross-checked against the group found by name) and the fake VM's device id.
    emergency_group_id = '12121212-1212-1212-1212-121212121212'; vm_device_ids = @('55555555-5555-5555-5555-555555555555')
    # J10: the stamp identity the fake tenant holds (stamp plan resolves client_id to it) and the signer the profile allows.
    client_id = (Get-FakeStampClientId); signer = 'software'; signer_thumbprint = [string] (Get-FakeSignerPair).Info.Thumbprint
    # What a connection needs (stamp bootstrap writes these three): the desktop's user and the Azure Virtual Desktop service principal.
    desktop_user_object_id = '77777777-7777-7777-7777-777777777777'; desktop_user_upn = 'operator@example.onmicrosoft.com'; avd_service_principal_object_id = '99999999-0000-4000-8000-000000000009'
} | ConvertTo-Json | Set-Content -LiteralPath $values -Encoding utf8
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
$leftoverDevices = @($s.devices | Where-Object { $_.displayName -eq $vmName }).Count
$s.devices = @($s.devices | Where-Object { $_.displayName -ne $vmName })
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
