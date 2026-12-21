#!/usr/bin/env pwsh
<#
.SYNOPSIS
  avd-stamp wrapper (PowerShell 7). Design of record: DESIGN-v1k.md sections 3, 9, 15 and 16.
.DESCRIPTION
  stamp.ps1 <verb> [-Values <path>] [-Create]
  verbs: plan | apply | readback | undo | verify-clean | enforce | bootstrap | breakglass
  breakglass discovers the emergency-access group and its members under the OPERATOR's delegated sign-in and reports
  counts; -Create adds what is missing (outside Terraform state) and shows each new password once, on the terminal only.
  Every rule the wrapper applies (allowed profiles and modes, typed phrases, the freshness window, the state
  rule-name prefix) is read from data/*.json. The operator's own inputs come from the values file, which is never
  committed. Exit codes: 0 ok, 1 error, 2 named refusal, 64 unknown verb, 69 verb not built yet.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string] $Verb,
    [string] $Values = (Join-Path '.stamp' 'values.json'),
    [switch] $Create
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

foreach ($f in 'Common', 'Values', 'Confirm', 'Freshness', 'PriorRecords', 'StateFirewall', 'Readback', 'Clients', 'TerraformArgs', 'CaReadback', 'breakglass') {
    . (Join-Path $PSScriptRoot 'lib' "$f.ps1")
}
if ($env:STAMP_FAKE_CONSOLE -and $env:STAMP_FAKE_CLIENTS) {
    # Offline harness only (fakes active): the one-time break-glass display goes to standard output instead of the terminal device.
    $script:BreakGlassSecretWriter = [Console]::Out
}
if ($env:STAMP_FAKE_CLIENTS) {
    # Offline harness only: fake Graph, storage, network and Terraform. The read-back records clients = "fake".
    if (-not (Test-Path -LiteralPath $env:STAMP_FAKE_CLIENTS -PathType Leaf)) { Write-Error -Message "STAMP_FAKE_CLIENTS points at no file: $env:STAMP_FAKE_CLIENTS" -ErrorAction Continue; exit 2 }
    # S1: fakes load only from the repo's own tests/pester/fakes/, never from wherever a stray variable points.
    $fakesDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'tests' 'pester' 'fakes')) + [System.IO.Path]::DirectorySeparatorChar
    $fakeFile = [System.IO.Path]::GetFullPath($env:STAMP_FAKE_CLIENTS)
    if (-not $fakeFile.StartsWith($fakesDir, [System.StringComparison]::Ordinal)) { Write-Error -Message "refused: STAMP_FAKE_CLIENTS must be a file under $fakesDir (got $fakeFile)" -ErrorAction Continue; exit 2 }
    Write-Information -MessageData "[stamp] clients = fake ($fakeFile)" -InformationAction Continue
    . $fakeFile
}

$Verbs = @{
    'plan'         = 'built'
    'apply'        = 'built'
    'readback'     = 'built'
    'undo'         = 'built'
    'verify-clean' = 'built'
    'enforce'      = 'not built yet: enforce (the evidence gate is J7)'
    'bootstrap'    = 'not built yet: bootstrap (J3)'
    'breakglass'   = 'built'
}

if ([string]::IsNullOrWhiteSpace($Verb)) {
    Write-Error -Message "no verb given; one of: $(($Verbs.Keys | Sort-Object) -join ', ')" -ErrorAction Continue
    exit 64
}
if (-not $Verbs.ContainsKey($Verb)) {
    Write-Error -Message "unknown verb: $Verb (one of: $(($Verbs.Keys | Sort-Object) -join ', '))" -ErrorAction Continue
    exit 64
}
if ($Verbs[$Verb] -ne 'built') {
    Write-Error -Message $Verbs[$Verb] -ErrorAction Continue
    exit 69
}

function Get-CurrentStampRecord {
    param([Parameter(Mandatory)][string] $StateDir)
    $path = Join-Path $StateDir 'current.json'
    if (Test-Path -LiteralPath $path -PathType Leaf) { return Read-JsonFile $path }
    return $null
}

function Get-LatestPlanRecord {
    param([Parameter(Mandatory)][string] $StateDir)
    $dir = Join-Path $StateDir 'plans'
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    $latest = Get-ChildItem -LiteralPath $dir -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc, Name | Select-Object -Last 1
    if ($latest) { return Read-JsonFile $latest.FullName }
    return $null
}

function Invoke-StampVerb {
    param([string] $Verb, [hashtable] $V, $Clients, $Readback, [string] $RunId, [switch] $CreateBreakGlass)
    $priorDir = Resolve-PriorRecordsDir -Dir $V.prior_records_dir
    $stateDir = Resolve-PriorRecordsDir -Dir $V.state_dir   # the same rule: state never lives in the repo tree
    $account = [string] $V.state_storage_account
    $current = Get-CurrentStampRecord -StateDir $stateDir

    switch ($Verb) {
        'plan' {
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Body {
                $plan = $Clients.terraform.Plan($V)
                $Readback.counts.resources_planned = [int] $plan.resources_planned
                $from = if ($current) { [string] $current.mode } else { $null }
                if ($current -and $current.profile -ne $V.profile) {
                    throw (New-Refusal 'profile-change-refused' "refused: profile '$($current.profile)' is stamped and cannot change to '$($V.profile)' without stamp undo first (design section 15.3)")
                }
                if ($from -ne $V.mode) {
                    $Readback.mode_change = [ordered]@{ from = $from; to = [string] $V.mode }
                    Write-StampLog "planned diff: mode $(if ($from) { $from } else { '(none)' }) -> $($V.mode) (applies only through stamp apply of this plan)"
                }
                $record = [ordered]@{ run_id = $RunId; profile = $V.profile; mode = $V.mode; mode_change = $Readback.mode_change; resources_planned = $plan.resources_planned; planned_at = (Get-Date).ToUniversalTime().ToString('o') }
                Write-JsonFile -Path (Join-Path $stateDir 'plans' "plan-$RunId.json") -Value $record
            } | Out-Null
        }
        'apply' {
            $tenant = Confirm-TypedTenant -Graph $Clients.graph
            $Readback.tenant_id = $tenant.tenant_id
            Test-FreshnessRecord -RecordPath ([string] $V['freshness_record']) | Out-Null
            $plan = Get-LatestPlanRecord -StateDir $stateDir
            if (-not $plan) { throw (New-Refusal 'plan-missing' 'refused: no plan on record; run stamp plan first') }
            if ($plan.profile -ne $V.profile -or $plan.mode -ne $V.mode) {
                throw (New-Refusal 'plan-stale' "refused: the last plan was for profile '$($plan.profile)' mode '$($plan.mode)' but the values file now says '$($V.profile)' '$($V.mode)'; run stamp plan again (a mode switch is never applied without a plan)")
            }
            if ($current -and $current.profile -ne $V.profile) {
                throw (New-Refusal 'profile-change-refused' "refused: profile '$($current.profile)' is stamped and cannot change to '$($V.profile)' without stamp undo first (design section 15.3)")
            }
            if ($plan.mode_change) { $Readback.mode_change = $plan.mode_change }
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Body {
                # W3: the prior record is written and read back before any change; a re-apply finds it and leaves it alone.
                $sd = $Clients.graph.GetSecurityDefaults()
                $sdId = [string] $sd.id
                if (Test-Path -LiteralPath (Get-PriorRecordPath -Dir $priorDir -ObjectId $sdId)) {
                    Write-StampLog "prior record for $sdId exists; left alone"
                } else {
                    Write-PriorRecord -Dir $priorDir -ObjectId $sdId -Value $sd | Out-Null
                    $Readback.counts.prior_records_written++
                }
                $Readback.objects += , ([ordered]@{ id = $sdId; type = 'singleton'; state = 'recorded' })
                # J4 check 10: the CA and strength modules apply first, as their own stage, at the parallelism data names.
                $stages = @(Get-TerraformApplyStages)
                $applied = $Clients.terraform.Apply($plan.run_id, $stages)
                $Readback.counts.resources_changed = [int] $applied.resources_changed
                Write-JsonFile -Path (Join-Path $stateDir 'current.json') -Value ([ordered]@{ profile = $V.profile; mode = $V.mode; applied_run_id = $RunId; changed_singletons = @($sdId); applied_at = (Get-Date).ToUniversalTime().ToString('o') })
            } | Out-Null
        }
        'undo' {
            $tenant = Confirm-TypedTenant -Graph $Clients.graph
            $Readback.tenant_id = $tenant.tenant_id
            Confirm-TypedPhrase -Name 'undo' | Out-Null
            $profileRow = Get-ProfileSettings -ProfileName $V.profile
            if ($profileRow.ContainsKey('undo_extra_phrase') -and $profileRow.undo_extra_phrase) {
                Confirm-TypedPhrase -Name ([string] $profileRow.undo_extra_phrase) | Out-Null
            }
            if (-not $current) { throw (New-Refusal 'nothing-stamped' 'refused: nothing is stamped (no current record), so there is nothing to undo') }
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Body {
                # Every changed singleton needs its prior record before anything is destroyed.
                $records = @{}
                foreach ($id in @($current.changed_singletons)) { $records[$id] = Get-PriorRecord -Dir $priorDir -ObjectId $id }
                foreach ($id in $records.Keys) {
                    # B4: J2 verifies the record exists and loads; the write-back and its read-back arrive with J6.
                    $Readback.objects += , ([ordered]@{ id = [string] $id; type = 'singleton'; state = 'record-verified' })
                    $Readback.counts.prior_records_verified++
                }
                $destroyed = $Clients.terraform.Destroy()
                $Readback.counts.resources_changed = [int] $destroyed.resources_changed
                Remove-Item -LiteralPath (Join-Path $stateDir 'current.json') -Force
            } | Out-Null
        }
        'readback' {
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Body {
                if ($current) {
                    foreach ($id in @($current.changed_singletons)) {
                        $state = if (Test-Path -LiteralPath (Get-PriorRecordPath -Dir $priorDir -ObjectId $id)) { 'OK' } else { 'MISSING' }
                        $Readback.objects += , ([ordered]@{ id = [string] $id; type = 'singleton'; state = $state })
                    }
                }
                # J4 check 12: every stamped policy report-only with the emergency group excluded; the strength equal to data.
                $allowPush = $V.ContainsKey('allow_device_based_push') -and [bool] $V['allow_device_based_push']
                Invoke-CaReadback -Graph $Clients.graph -Readback $Readback -AllowDeviceBasedPush $allowPush
            } | Out-Null
            if (@($Readback.objects | Where-Object { $_.state -eq 'MISSING' }).Count -gt 0) {
                throw (New-Refusal 'readback-missing' 'read-back found MISSING entries (design section 9)')
            }
        }
        'breakglass' {
            # Under the operator's delegated sign-in (NB5), outside state: discover, create what is missing with -Create, read methods back.
            Invoke-BreakGlass -Operator $Clients.operator -Readback $Readback -Create:$CreateBreakGlass
        }
        'verify-clean' {
            $left = @($Clients.graph.ListStampObjects())
            foreach ($o in $left) { $Readback.objects += , ([ordered]@{ id = [string] $o.id; type = [string] $o.type; state = 'left' }) }
            $Readback.counts.objects_left = $left.Count
            if ($left.Count -gt 0) { throw (New-Refusal 'objects-left' "refused: $($left.Count) stamp object(s) still exist") }
        }
    }
}

$runId = [guid]::NewGuid().ToString('N').Substring(0, 12)
$clients = $null
$readback = $null
$readbackDir = $null
$exit = 0
try {
    $clients = New-StampClients
    $readback = New-Readback -Verb $Verb -RunId $runId -Clients $clients.kind
    $v = Get-StampValues -Path $Values
    $readback.profile = $v.profile
    $readback.mode = $v.mode
    $readbackDir = Join-Path (Resolve-PriorRecordsDir -Dir $v.state_dir) 'readback'
    Write-StampLog "run $runId`: $Verb (profile $($v.profile), mode $($v.mode), clients $($clients.kind))"
    Invoke-StampVerb -Verb $Verb -V $v -Clients $clients -Readback $readback -RunId $runId -CreateBreakGlass:$Create
    $path = Write-Readback -Readback $readback -Dir $readbackDir -Result 'ok'
    Write-StampLog "ok; read-back $path"
} catch {
    # A refusal thrown inside a client method arrives wrapped (MethodInvocationException): walk to the root cause.
    $ex = $_.Exception
    while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
    if ($ex -is [StampRefusal]) {
        Write-Error -Message $ex.Message -ErrorAction Continue
        if ($readbackDir) { try { Write-Readback -Readback $readback -Dir $readbackDir -Result 'refused' -Refusal $ex.Reason | Out-Null } catch { Write-StampLog "WARNING: read-back not written: $($_.Exception.Message)" } }
        $exit = 2
    } else {
        Write-Error -Message "error: $($_.Exception.Message)" -ErrorAction Continue
        if ($readbackDir) { try { Write-Readback -Readback $readback -Dir $readbackDir -Result 'failed' | Out-Null } catch { Write-StampLog "WARNING: read-back not written: $($_.Exception.Message)" } }
        $exit = 1
    }
}
exit $exit
