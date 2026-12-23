#!/usr/bin/env pwsh
<#
.SYNOPSIS
  avd-stamp wrapper (PowerShell 7). Design of record: DESIGN-v1m.md sections 3, 9, 15, 16 and 18.
.DESCRIPTION
  stamp.ps1 <verb> [-Values <path>] [-Create] [-EnableFence]
  verbs: plan | apply | readback | undo | verify-clean | enforce | bootstrap | breakglass
  bootstrap -EnableFence switches the identity location fence from report-only to on (J11; a separate typed step, after
  a sign-in from inside the allowed ranges is proven). Every run ends with EXCEPTIONS (n): the gaps it proceeded with.
  breakglass discovers the emergency-access group and its members under the OPERATOR's delegated sign-in and reports
  counts; -Create adds what is missing (outside Terraform state) and shows each new password once, on the terminal only.
  Every rule the wrapper applies (allowed profiles and modes, typed phrases, the freshness window, the state
  rule-name prefix, the J7 gates, the enforce evidence rules, the undo order, the verify-clean cap) is read from data/*.json. The operator's own inputs come from the values file, which is never
  committed. bootstrap creates (or finds) the stamp identity under the OPERATOR's delegated sign-in (lib/identity/Bootstrap.ps1).
  Exit codes: 0 ok, 1 error, 2 named refusal, 64 unknown verb.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string] $Verb,
    [string] $Values = (Join-Path '.stamp' 'values.json'),
    [switch] $Create,
    [switch] $EnableFence
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

foreach ($f in 'Common', 'Values', 'Confirm', 'Freshness', 'PriorRecords', 'StateFirewall', 'Readback', 'Clients', 'TerraformArgs', 'CaReadback', 'Singletons', 'breakglass', 'gates/Gates', 'gates/Enforce', 'readback/Assemble', 'undo/Undo', 'identity/Bootstrap') {
    $libPath = Join-Path $PSScriptRoot 'lib'
    foreach ($part in ($f -split '/')) { $libPath = Join-Path $libPath $part }
    . "$libPath.ps1"
}
Start-StampLogCapture   # every log line also goes to the run bundle (lib/readback/Assemble.ps1)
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

# Every verb here is dispatched below (J10: the placeholder table and its exit code are gone; ci/live-seam.ps1 asserts no placeholder remains).
$Verbs = @('plan', 'apply', 'readback', 'undo', 'verify-clean', 'enforce', 'bootstrap', 'breakglass')

if ([string]::IsNullOrWhiteSpace($Verb)) {
    Write-Error -Message "no verb given; one of: $(($Verbs | Sort-Object) -join ', ')" -ErrorAction Continue
    exit 64
}
if ($Verbs -cnotcontains $Verb) {
    Write-Error -Message "unknown verb: $Verb (one of: $(($Verbs | Sort-Object) -join ', '))" -ErrorAction Continue
    exit 64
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
    param([string] $Verb, [hashtable] $V, $Clients, $Readback, [string] $RunId, [switch] $CreateBreakGlass, [switch] $EnableIdentityFence)
    # [J2-2] the operator's state directory must resolve outside the repo tree (J11: the old local prior-records key is gone; the
    # singleton prior records live in the state storage account, lib/Singletons.ps1).
    $stateDir = Resolve-PriorRecordsDir -Dir $V.state_dir
    $account = [string] $V.state_storage_account
    $current = Get-CurrentStampRecord -StateDir $stateDir

    # J12: the verbs that run on the operator's OWN Graph sign-in declare, from data and before their first call, exactly the
    # delegated scopes this run may need (lib/clients/OperatorSignIn.ps1 Get-OperatorSignInScopes). The browser opens lazily,
    # on the first call that needs the token; a run that never needs it opens none.
    if ($Verb -eq 'breakglass') { $Clients.signin.Request("stamp $Verb", @(Get-OperatorSignInScopes -Verb 'breakglass' -Create:$CreateBreakGlass)) }
    if ($Verb -eq 'bootstrap') { $Clients.signin.Request("stamp $Verb", @(Get-OperatorSignInScopes -Verb 'bootstrap')) }

    switch ($Verb) {
        'plan' {
            # J10 check 2: client_id resolves to exactly one app registration carrying the data display name and this signer's
            # certificate (lib/identity/Bootstrap.ps1), read under the operator's sign-in; then J7 check 1: the plan-time
            # preconditions, each a named refusal, before anything else (design 3.2(c), 3.3, 9, 18.1 D1).
            # Design 15.3 first: a stamped profile never changes without stamp undo; this is a values-and-record check, before any read.
            if ($current -and $current.profile -ne $V.profile) {
                throw (New-Refusal 'profile-change-refused' "refused: profile '$($current.profile)' is stamped and cannot change to '$($V.profile)' without stamp undo first (design section 15.3)")
            }
            $identity = Assert-StampIdentityResolves -Clients $Clients -V $V -Readback $Readback
            Invoke-PlanGates -Clients $Clients -V $V -Readback $Readback -Current $current -Identity $identity
            Write-SingletonPlanNotes -Graph $Clients.graph -FirstApply:($null -eq $current)
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Clock $Clients.clock -Body {
                # Review B1: the plan carries the recorded CA flag, as apply does, so it shows no CA change after enforce.
                $plan = $Clients.terraform.Plan($V, (Get-CaEnforcedTerraformVariables -Enforced (Test-StampEnforced -Current $current)))
                $Readback.counts.resources_planned = [int] $plan.resources_planned
                # J7 owner N1: the plan summary names every Conditional Access policy whose state this plan would change; it is
                # recorded with the plan and printed again by stamp apply BEFORE the typed confirmation.
                $caChanges = @($(if ($plan.Contains('ca_state_changes')) { $plan.ca_state_changes } else { @() }) | Where-Object { $null -ne $_ })
                foreach ($line in @(Get-CaStateChangeLines -Changes $caChanges)) { Write-StampLog "plan summary: $line" }
                $Readback.counts.ca_policies_changing_state = $caChanges.Count
                $from = if ($current) { [string] $current.mode } else { $null }
                if ($from -ne $V.mode) {
                    $Readback.mode_change = [ordered]@{ from = $from; to = [string] $V.mode }
                    Write-StampLog "planned diff: mode $(if ($from) { $from } else { '(none)' }) -> $($V.mode) (applies only through stamp apply of this plan)"
                }
                $record = [ordered]@{ run_id = $RunId; profile = $V.profile; mode = $V.mode; mode_change = $Readback.mode_change; resources_planned = $plan.resources_planned; ca_state_changes = @($caChanges); planned_at = (Get-Date).ToUniversalTime().ToString('o') }
                Write-JsonFile -Path (Join-Path $stateDir 'plans' "plan-$RunId.json") -Value $record
            } | Out-Null
        }
        'apply' {
            Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null   # design 18.1 D1, before the typed confirmation
            $plan = Get-LatestPlanRecord -StateDir $stateDir
            if (-not $plan) { throw (New-Refusal 'plan-missing' 'refused: no plan on record; run stamp plan first') }
            # J7 owner N1: BEFORE the typed confirmation, the recorded plan summary names every Conditional Access policy whose
            # state this apply would change ("will re-enable: <names>" / "will set report-only: <names>"), so a policy someone
            # set by hand is never changed back silently. A plan record from before the summary existed says so.
            if ($plan.Contains('ca_state_changes')) {
                foreach ($line in @(Get-CaStateChangeLines -Changes @($plan.ca_state_changes))) { Write-StampLog "plan summary (run $($plan.run_id)): $line" }
            } else { Write-StampLog "plan summary (run $($plan.run_id)): the plan record carries no Conditional Access summary; run stamp plan again to see one" }
            $tenant = Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $Clients.bootstrap) -TenantId ([string] $V['tenant_id'])
            $Readback.tenant_id = $tenant.tenant_id
            Confirm-TypedPhrase -Name 'apply' | Out-Null
            Test-FreshnessRecord -RecordPath ([string] $V['freshness_record']) | Out-Null
            if ($plan.profile -ne $V.profile -or $plan.mode -ne $V.mode) {
                throw (New-Refusal 'plan-stale' "refused: the last plan was for profile '$($plan.profile)' mode '$($plan.mode)' but the values file now says '$($V.profile)' '$($V.mode)'; run stamp plan again (a mode switch is never applied without a plan)")
            }
            if ($current -and $current.profile -ne $V.profile) {
                throw (New-Refusal 'profile-change-refused' "refused: profile '$($current.profile)' is stamped and cannot change to '$($V.profile)' without stamp undo first (design section 15.3)")
            }
            if ($plan.mode_change) { $Readback.mode_change = $plan.mode_change }
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Clock $Clients.clock -Body {
                # W3 / J6 check 5: every singleton's write-once prior record is written to the state storage account and read
                # back before any change; a re-apply finds it (sha verified) and leaves it alone. apply never changes the value:
                # the module holds what was recorded (both TF_VAR_ values equal); the switch is enforce's (J7).
                $singletons = Get-StampData 'singletons'
                $tfVars = [ordered]@{}
                # Review B1 (fix round): Terraform is the only writer of Conditional Access state. The recorded flag (set by
                # enforce, carried forward here, cleared by undo) is passed on every run; a record that says report-only while
                # a stamped policy reads enabled refuses, so no apply silently reverts the policies.
                $enforced = Test-StampEnforced -Current $current
                Assert-ApplyKeepsCaState -Graph $Clients.graph -Enforced $enforced
                foreach ($kv in (Get-CaEnforcedTerraformVariables -Enforced $enforced).GetEnumerator()) { $tfVars[$kv.Key] = $kv.Value }
                $singletonIds = @()
                foreach ($key in @($singletons.singletons.Keys)) {
                    $def = $singletons.singletons[$key]
                    $held = Assert-SingletonRecorded -Graph $Clients.graph -Storage $Clients.storage -Account $account -Def $def -Readback $Readback -FirstApply:($null -eq $current)
                    foreach ($kv in (Get-SingletonTerraformVariables -Def $def -Held $held -Enforced $enforced).GetEnumerator()) { $tfVars[$kv.Key] = $kv.Value }
                    $singletonIds += [string] $def.object_id
                }
                # J4 check 10: the CA and strength modules apply first, as their own stage, at the parallelism data names.
                $stages = @(Get-TerraformApplyStages)
                # The record is written BEFORE the first stage (state 'applying'), so an apply that fails part way leaves something
                # undo and a new plan can work from; it becomes 'applied' only when every stage has returned.
                $record = [ordered]@{ state = 'applying'; profile = $V.profile; mode = $V.mode; applied_run_id = $RunId; changed_singletons = @($singletonIds); applied_at = (Get-Date).ToUniversalTime().ToString('o'); enforced = $enforced }
                if ($enforced) { foreach ($k in 'enforced_run_id', 'enforced_at') { if ($current.ContainsKey($k)) { $record[$k] = $current[$k] } } }
                Write-JsonFile -Path (Join-Path $stateDir 'current.json') -Value $record
                try { $applied = $Clients.terraform.Apply($plan.run_id, $stages, $tfVars) }
                catch { Write-StampLog 'apply stopped part way: what it made is still there and is recorded (state applying). Next: stamp undo to remove it, or stamp plan and stamp apply to finish it'; throw }
                $Readback.counts.resources_changed = [int] $applied.resources_changed
                $record.state = 'applied'
                $record.applied_at = (Get-Date).ToUniversalTime().ToString('o')
                Write-JsonFile -Path (Join-Path $stateDir 'current.json') -Value $record
            } | Out-Null
        }
        'undo' {
            Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null
            $tenant = Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $Clients.bootstrap) -TenantId ([string] $V['tenant_id'])
            $Readback.tenant_id = $tenant.tenant_id
            if (-not $current) { throw (New-Refusal 'nothing-stamped' 'refused: nothing is stamped (no current record), so there is nothing to undo') }
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Clock $Clients.clock -Body {
                # J7 checks 4, 4b, 6 (lib/undo/Undo.ps1): the protection print, the phrases, CA report-only, the singleton restore,
                # the Intune unassignment, the staged destroy, the print again.
                Invoke-Undo -Clients $Clients -V $V -Readback $Readback -Current $current -Account $account -StateDir $stateDir
            } | Out-Null
        }
        'readback' {
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Clock $Clients.clock -Body {
                # J7 check 2 (lib/readback/Assemble.ps1): singletons, Conditional Access and the strength, Intune, break-glass, AVD.
                Invoke-FullReadback -Clients $Clients -V $V -Readback $Readback -Current $current -Account $account
            } | Out-Null
            if (@($Readback.objects | Where-Object { $_.state -eq 'MISSING' }).Count -gt 0) {
                throw (New-Refusal 'readback-missing' 'read-back found MISSING entries (design section 9)')
            }
        }
        'bootstrap' {
            # J10 (design 14 "Bootstrap"): the stamp identity, created or completed under the OPERATOR's delegated sign-in, outside
            # the stamp's state: account guard, tenant check, signer, plan, read-back (lib/identity/Bootstrap.ps1).
            Invoke-StampBootstrap -Clients $Clients -V $V -Readback $Readback -EnableFence:$EnableIdentityFence | Out-Null
        }
        'breakglass' {
            # Under the operator's delegated sign-in (NB5), outside state: discover, create what is missing with -Create, read methods back.
            Invoke-BreakGlass -Operator $Clients.operator -Readback $Readback -Create:$CreateBreakGlass
            $group = Find-BreakGlassGroup -Operator $Clients.operator -Rules (Get-BreakGlassRules)
            $key = [string] (Get-StampData 'bootstrap').groups.emergency_values_key
            Write-StampLog "$key`: $($group.id)"
            Update-ValuesFile -V $V -Ids ([ordered]@{ $key = [string] $group.id })
        }
        'verify-clean' {
            # J7 check 5 (lib/undo/Undo.ps1): polled listings, break-glass named as kept, an error never read as empty.
            Invoke-VerifyClean -Clients $Clients -V $V -Readback $Readback
        }
        'enforce' {
            # J7 check 3 (lib/gates/Enforce.ps1): the only verb that turns the Conditional Access flag on (Terraform applies
            # it and records it) and the only place Security Defaults goes off. Account guard, tenant check and the phrase first.
            Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null
            $tenant = Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $Clients.bootstrap) -TenantId ([string] $V['tenant_id'])
            $Readback.tenant_id = $tenant.tenant_id
            Confirm-TypedPhrase -Name 'enforce' | Out-Null
            if (-not $current) { throw (New-Refusal 'nothing-stamped' 'refused: nothing is stamped (no current record); run stamp plan and stamp apply first') }
            if ($current.ContainsKey('state') -and $current.state -ne 'applied') { throw (New-Refusal 'apply-incomplete' "refused: the last apply did not finish (current record state '$($current.state)'); run stamp plan and stamp apply to finish it before enforcing") }
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Clock $Clients.clock -Body {
                Invoke-Enforce -Clients $Clients -V $V -Readback $Readback -Current $current -Account $account -StateDir $stateDir
            } | Out-Null
        }
    }
}

$runId = [guid]::NewGuid().ToString('N').Substring(0, 12)
$clients = $null
$readback = $null
$readbackDir = $null
$exit = 0
try {
    # J8a: the live clients read the values file (tenant, subscription, client id, signer), so it is parsed first.
    $v = Get-StampValues -Path $Values
    $clients = New-StampClients -Values $v
    $readback = New-Readback -Verb $Verb -RunId $runId -Clients $clients.kind
    $readback.profile = $v.profile
    $readback.mode = $v.mode
    $readbackDir = Join-Path (Resolve-PriorRecordsDir -Dir $v.state_dir) 'readback'
    Write-StampLog "run $runId`: $Verb (profile $($v.profile), mode $($v.mode), clients $($clients.kind))"
    Invoke-StampVerb -Verb $Verb -V $v -Clients $clients -Readback $readback -RunId $runId -CreateBreakGlass:$Create -EnableIdentityFence:$EnableFence
    # Design 11: every run says what it proceeded with. Codes only (data/gates.json fail_closed, data/identity-fence.json).
    Write-StampLog "EXCEPTIONS ($(@($readback.exceptions).Count))$(if (@($readback.exceptions).Count -gt 0) { ": $(@($readback.exceptions) -join ', ')" })"
    $path = Write-Readback -Readback $readback -Dir $readbackDir -Result 'ok'
    Write-StampLog "ok; read-back $path"
    $bundle = Write-RunBundle -StateDir (Split-Path -Parent $readbackDir) -RunId $runId -ReadbackPath $path
    Write-StampLog "bundle $bundle"
} catch {
    # A refusal thrown inside a client method arrives wrapped (MethodInvocationException): walk to the root cause.
    $ex = $_.Exception
    while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
    if ($ex -is [StampRefusal]) {
        Write-Error -Message $ex.Message -ErrorAction Continue
        if ($readbackDir) { try { $p = Write-Readback -Readback $readback -Dir $readbackDir -Result 'refused' -Refusal $ex.Reason; Write-RunBundle -StateDir (Split-Path -Parent $readbackDir) -RunId $runId -ReadbackPath $p | Out-Null } catch { Write-StampLog "WARNING: read-back or bundle not written: $($_.Exception.Message)" } }
        $exit = 2
    } else {
        Write-Error -Message "error: $($_.Exception.Message)" -ErrorAction Continue
        if ($readbackDir) { try { $p = Write-Readback -Readback $readback -Dir $readbackDir -Result 'failed'; Write-RunBundle -StateDir (Split-Path -Parent $readbackDir) -RunId $runId -ReadbackPath $p | Out-Null } catch { Write-StampLog "WARNING: read-back or bundle not written: $($_.Exception.Message)" } }
        $exit = 1
    }
}
# J12 check 8: once the operator consented, also when the sign-in was then refused, the run says, in words from data, that the
# consent stays in the tenant and where to remove it.
if ($null -ne $clients -and $clients.ContainsKey('signin') -and $clients.signin.Consented()) {
    foreach ($line in @(Get-OperatorSignInAfterText)) { Write-Information -MessageData "[stamp] $line" -InformationAction Continue }
}
exit $exit
