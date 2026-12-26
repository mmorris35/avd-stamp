#!/usr/bin/env pwsh
<#
.SYNOPSIS
  avd-stamp wrapper (PowerShell 7). Design of record: DESIGN-v1m.md sections 3, 9, 15, 16 and 18.
.DESCRIPTION
  stamp.ps1 <verb> [-Values <path>] [-Create] [-Web] [-Msi <path> -Sha256 <hash>] [-Remove [<name or thumbprint>]] [-List] [-Name <text>] [-Renew] [-To <user name>] [-Progress <file>] [-ExpectPlan <run id>] [-Timed] [-Get]
  verbs: plan | apply | readback | undo | verify-clean | enforce | bootstrap | breakglass | signin | signout | status | connect | start | stop | workstation | app | key | new-version | move-user | tools
  key gives THIS computer a new key in its TPM for the stamp's own sign-in: it moves a software key into the TPM, renews a
  key, or brings in another computer, by the same steps, under the operator's sign-in (lib/identity/Key.ps1). -Name <text>
  names this computer (default: its own name). When this computer's key is in the TPM already and far from its end, key
  says so and stops; key -Renew makes a new one all the same, after a typed phrase. A word without its switch ('key list')
  is refused, on every verb. key -List shows every computer on the identity: name, until when, which one
  is this one. key -Remove <name or thumbprint> takes one off, after a typed word; never the one in use here, never the last
  valid one. The run lock is a file on this one PC. With several computers, two of them can stop, start and plan at the
  same time; only Terraform's own lock holds between PCs.
  move-user -To <user name> gives the desktop to another person of this tenant: it checks them, asks once and writes the values
  file; stamp plan and stamp apply then change it (lib/DesktopUser.ps1). The way back is the same verb with the old name.
  workstation puts the desktop's Entra device into the stamp's device group (the operator's sign-in) and assigns the stamp's
  Intune policies to that group; stamp apply runs it as its last step (lib/Workstation.ps1). Safe to run again.
  signin starts the ONE sign-in the stamp ever starts: az login for the values file's tenant, in the browser, then the values
  file's subscription, then the account guard. status reads only and writes a read-back with a card (power, desktop ready,
  assigned, device rules, remote sign-in) and connect_ready. connect checks connect_ready, starts the desktop when it is off,
  and opens it on this machine: the Windows App link where its handler is registered, else (or with -Web) the web client in the browser.
  start does that start and opens nothing. stop asks once, then turns the desktop off so that Azure stops charging for the
  machine, and ends well only when Azure says it is deallocated (lib/Power.ps1).
  app -Msi <path> -Sha256 <hash> puts one program on the desktop through Intune, or updates it; app -Remove takes it off; app
  alone looks. It ends well only when the desktop itself says so (lib/App.ps1).
  breakglass discovers the emergency-access group and its members under the OPERATOR's delegated sign-in and reports
  counts; -Create adds what is missing (outside Terraform state) and shows each new password once, on the terminal only.
  Every rule the wrapper applies (allowed profiles and modes, typed phrases, the freshness window, the state
  rule-name prefix, the J7 gates, the enforce evidence rules, the undo order, the verify-clean cap) is read from data/*.json. The operator's own inputs come from the values file, which is never
  committed. bootstrap creates (or finds) the stamp identity under the OPERATOR's delegated sign-in (lib/identity/Bootstrap.ps1).
  -Progress <file> appends one JSON line per event while the verb runs (the verb starting, each Terraform step, each resource
  as Terraform starts and finishes it, the name of a phrase about to be asked for, the end): data/terraform.json progress.
  A progress file that cannot be written is a warning, never a stop. Without the switch nothing changes.
  apply -ExpectPlan <run id> refuses plan-not-shown when the newest plan on file is another one (the page passes the plan it
  has shown). status -Timed is a timed read: no run bundle, and only the newest status read-back is kept.
  new-version asks GitHub for the tag of the latest release, at most once a day and with no sign-in, and writes it into the
  state folder for the page (lib/clients/Releases.ps1).
  tools says for Terraform and the Azure CLI whether each is there and right, there in another version, or missing; it reads
  nothing of the stamp's record and needs no sign-in. tools -Get fetches what is missing from its maker into this account's
  own folder (%LocalAppData%\avd-stamp\tools), checked by size and sha256, with no administrator and no change to PATH
  (lib/clients/Tools.ps1, data/tools.json). On a system that is not 64-bit Windows it only says what is there.
  Exit codes: 0 ok, 1 error, 2 named refusal, 64 unknown verb.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string] $Verb,
    [string] $Values = (Join-Path '.stamp' 'values.json'),
    [switch] $Create,
    [switch] $Web,
    [string] $Msi,
    [string] $Sha256,
    [switch] $Remove,
    # stamp key -Remove <name or thumbprint>: which row. Exact value as stamp key -List shows it; never a guess.
    [Parameter(Position = 1)][string] $Target,
    [switch] $List,
    [string] $Name,
    # stamp key -Renew: a new key although this computer's TPM key is far from its end; asks for its own typed phrase.
    [switch] $Renew,
    # stamp move-user: the new person's user principal name. Exact value as given; never a guess.
    [string] $To,
    [string] $Progress,
    [string] $ExpectPlan,
    [switch] $Timed,
    # stamp tools -Get: fetch what is missing.
    [switch] $Get
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

foreach ($f in 'Common', 'Values', 'Confirm', 'Freshness', 'PriorRecords', 'StateFirewall', 'Readback', 'Clients', 'TerraformArgs', 'CaReadback', 'Singletons', 'EncryptionAtHost', 'AgentRegistration', 'Connect', 'DesktopUser', 'App', 'breakglass', 'gates/Gates', 'gates/Enforce', 'readback/Assemble', 'undo/Undo', 'identity/Bootstrap') {
    $libPath = Join-Path $PSScriptRoot 'lib'
    foreach ($part in ($f -split '/')) { $libPath = Join-Path $libPath $part }
    . "$libPath.ps1"
}
# The whole PC can see that a Stamp runs, for as long as this verb lives (lib/Common.ps1 Enter-StampRunning): an installer
# changes no file of the program meanwhile. Only when the mark can neither be opened nor made, the verb does not start.
try { $script:StampRunning = Enter-StampRunning } catch { Write-Error -Message $_.Exception.Message -ErrorAction Continue; exit 2 }
Write-Debug "running mark held: $($null -ne $script:StampRunning)"
Start-StampLogCapture   # every log line also goes to the run bundle (lib/readback/Assemble.ps1)
if ($Progress) { Start-StampProgress -Path $Progress }   # C1: progress events, one JSON line each; without the switch nothing changes
$progressKinds = (Get-StampData 'terraform').progress
$runClock = [System.Diagnostics.Stopwatch]::StartNew()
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
$Verbs = @('plan', 'apply', 'readback', 'undo', 'verify-clean', 'enforce', 'bootstrap', 'breakglass', 'signin', 'signout', 'status', 'connect', 'start', 'stop', 'workstation', 'app', 'key', 'new-version', 'move-user', 'tools')

if ([string]::IsNullOrWhiteSpace($Verb)) {
    Write-Error -Message "no verb given; one of: $(($Verbs | Sort-Object) -join ', ')" -ErrorAction Continue
    exit 64
}
if ($Verbs -cnotcontains $Verb) {
    Write-Error -Message "unknown verb: $Verb (one of: $(($Verbs | Sort-Object) -join ', '))" -ErrorAction Continue
    exit 64
}

# A word or a switch that belongs to another line is refused by name BEFORE the values file is read and the clients are
# made: nothing is read, made or sent. Without this, 'stamp key list' (a forgotten hyphen) ran as 'stamp key' and made a
# new key, and every verb swallowed a stray word. The word itself is not repeated: it may be the name of a computer.
$argumentRefusal = $null
if (-not [string]::IsNullOrEmpty($Target) -and -not ($Verb -ceq 'key' -and $Remove)) {
    $argumentRefusal = "refused: stray-word: a word after 'stamp $Verb' is not understood$(if ($Verb -ceq 'key') { '. The forms are: stamp key, stamp key -List, stamp key -Name <name>, stamp key -Renew, stamp key -Remove <name or thumbprint>' } else { '; only stamp key -Remove takes one' }). Nothing was read, made or sent"
}
elseif ($Verb -cne 'key' -and ($List -or $Renew -or $PSBoundParameters.ContainsKey('Name'))) {
    $argumentRefusal = "refused: switch-of-another-verb: -List, -Name and -Renew belong to stamp key, not to stamp $Verb. Nothing was read, made or sent"
}
elseif ($Verb -cne 'move-user' -and $PSBoundParameters.ContainsKey('To')) {
    $argumentRefusal = "refused: switch-of-another-verb: -To belongs to stamp move-user, not to stamp $Verb. Nothing was read, made or sent"
}
elseif ($Verb -cne 'tools' -and $Get) {
    $argumentRefusal = "refused: switch-of-another-verb: -Get belongs to stamp tools, not to stamp $Verb. Nothing was read, made or sent"
}
elseif (@($List, $Remove, $Renew | Where-Object { $_ }).Count -gt 1 -or (($List -or $Remove) -and $PSBoundParameters.ContainsKey('Name'))) {
    $argumentRefusal = 'refused: key-switches: stamp key takes ONE of -List, -Remove <name or thumbprint>, -Renew; -Name goes with stamp key alone or with -Renew. Nothing was read, made or sent'
}
if ($argumentRefusal) {
    Write-Error -Message $argumentRefusal -ErrorAction Continue
    exit 2
}

function Get-CurrentStampRecord {
    # The record this verb works from (lib/Common.ps1 Read-StampRecord), never one that it knows is not the latest without
    # saying so. data/files.json record says which verbs refuse when it can't be read or is not clear, and which go on.
    param([Parameter(Mandatory)][string] $Verb, [Parameter(Mandatory)][string] $StateDir, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $RunId)
    $rules = (Get-StampData 'files').record
    if ($Verb -cin @($rules.without)) { return $null }
    $read = Read-StampRecord -StateDir $StateDir
    if ($read.state -ceq 'newer') {
        # Under the run lock. When another run holds it, that one is at work: this verb goes on with the newer record it has read.
        $lock = $(try { Lock-StateAccount -Account $Account -StateDir $StateDir } catch { $null })
        if ($null -ne $lock) {
            try { if (Move-NewerRecord -StateDir $StateDir) { Write-StampLog (Get-RecordLine -Name 'newer' -Read $read) }; $read = Read-StampRecord -StateDir $StateDir }
            catch { Write-StampLog $_.Exception.Message }   # still held: this verb works from the newer one all the same
            finally { $lock.Dispose() }
        }
    }
    if ($read.state -ceq 'held') {
        # undo refuses here too: the record is most likely fine, and trying again is better than going on without it.
        if ($Verb -cnotin @($rules.go_on_held)) { throw (New-Refusal 'record-held' (Get-RecordLine -Name 'held' -Read $read)) }
        Write-StampLog (Get-RecordLine -Name 'held_go_on' -Read $read)
        return (New-StandInRecord -RunId $RunId)
    }
    if ($read.state -ceq 'damaged') {
        if ($Verb -cnotin @($rules.go_on_without)) {
            throw (New-Refusal 'record-damaged' (Get-RecordLine -Name $(if (@($read.whole).Count -gt 0) { 'damaged_beside' } else { 'damaged' }) -Read @{ path = $read.path; kept = $read.whole }))
        }
        Write-StampLog (Get-RecordLine -Name 'damaged_go_on' -Read $read)
        return (New-StandInRecord -RunId $RunId)
    }
    if ($read.state -ceq 'unclear') {
        if ($Verb -cin @($rules.refuse_unclear)) { throw (New-Refusal 'record-unclear' (Get-RecordLine -Name 'unclear' -Read $read)) }
        Write-StampLog (Get-RecordLine -Name 'unclear_go_on' -Read $read)
        if ($null -eq $read.record -and $Verb -cin @($rules.go_on_without)) { return (New-StandInRecord -RunId $RunId) }
    }
    return $read.record
}

function Invoke-StampVerb {
    param([string] $Verb, [hashtable] $V, $Clients, $Readback, [string] $RunId, [switch] $CreateBreakGlass, [switch] $WebClient, [string] $ExpectedPlan, [hashtable] $App = @{}, [hashtable] $KeyArgs = @{}, [string] $NewUser, [switch] $GetTools)
    # [J2-2] both operator directories must resolve outside the repo tree. The singleton prior records themselves live in
    # the state storage account (lib/Singletons.ps1), not in prior_records_dir.
    Resolve-PriorRecordsDir -Dir $V.prior_records_dir | Out-Null
    $stateDir = Resolve-PriorRecordsDir -Dir $V.state_dir
    $account = [string] $V.state_storage_account
    $current = Get-CurrentStampRecord -Verb $Verb -StateDir $stateDir -Account $account -RunId $RunId

    switch ($Verb) {
        'plan' {
            # J10 check 2: client_id resolves to exactly one app registration carrying the data display name and this signer's
            # certificate (lib/identity/Bootstrap.ps1), read under the operator's sign-in; then J7 check 1: the plan-time
            # preconditions, each a named refusal, before anything else (design 3.2(c), 3.3, 9, 18.1 D1).
            $identity = Assert-StampIdentityResolves -Clients $Clients -V $V -Readback $Readback
            Invoke-PlanGates -Clients $Clients -V $V -Readback $Readback -Current $current
            Assert-SizeAndRegionListed -V $V   # in our words, with the way out, before Terraform's
            # Read before anything is planned: an own-settings-review.json that can't be read stops here, not after Terraform's work.
            $review = Get-SettingsReviewStatus -ValuesPath ([string] $V.values_path) -Now $Clients.clock.Today()
            Assert-DesktopUserPresent -V $V   # A1: the three connect keys bootstrap writes, or desktop-user-missing
            Write-RemoteSignInNote -Read (Get-RemoteSignIn -Operator $Clients.bootstrap)   # informs, never blocks
            # A6: encryption at host for this plan: the VM that exists first, then the subscription feature (lib/EncryptionAtHost.ps1).
            $encryption = Resolve-EncryptionAtHost -Clients $Clients -V $V
            $takeover = Resolve-DesktopUserTakeover -Clients $Clients -V $V -Current $current   # whose desktop it is now (lib/DesktopUser.ps1)
            Write-SingletonPlanNotes -Graph $Clients.graph -FirstApply:($null -eq $current)
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Clock $Clients.clock -Body {
                # D1 (and review B1): the plan carries EXACTLY the variables apply will pass, from the one builder
                # (Get-StampTerraformVariables): the recorded CA flag and each singleton's held and current values. The held
                # value is read, never recorded: plan writes no record and asks for no phrase.
                $held = [ordered]@{}
                $singletons = (Get-StampData 'singletons').singletons
                foreach ($key in @($singletons.Keys)) { $held[$key] = Get-SingletonHeldReadOnly -Graph $Clients.graph -Storage $Clients.storage -Account $account -Def $singletons[$key] }
                # The agent's registration (lib/AgentRegistration.ps1): a plan that would make a new token for a desktop that
                # has registered already is made again without one.
                foreach ($agent in $true, $false) {
                    $plan = $Clients.terraform.Plan($V, (Get-StampTerraformVariables -Enforced (Test-StampEnforced -Current $current) -Held $held -EncryptionAtHost ([bool] $encryption.enabled) -AgentRegistration $agent -DesktopUserTakeover $takeover))
                    if (-not $agent -or -not (Test-UnneededAgentToken -Plan $plan)) { break }
                    Write-StampLog ([string] (Get-AgentRegistrationRules).plan_again_line)
                }
                $Readback.counts.resources_planned = [int] $plan.resources_planned
                # D2: every resource the plan changes, by address and action (the client has logged one line each); kept in the
                # plan record, printed again by stamp apply before the typed confirmation.
                $changes = @($(if ($plan.Contains('changes')) { $plan.changes } else { @() }) | Where-Object { $null -ne $_ } | ForEach-Object { New-ChangeRow -Stage ([string] $_.stage) -Change $_ })
                # J7 owner N1: the plan summary names every Conditional Access policy whose state this plan would change; it is
                # recorded with the plan and printed again by stamp apply BEFORE the typed confirmation.
                $caChanges = @($(if ($plan.Contains('ca_state_changes')) { $plan.ca_state_changes } else { @() }) | Where-Object { $null -ne $_ })
                foreach ($line in @(Get-CaStateChangeLines -Changes $caChanges)) { Write-StampLog "plan summary: $line" }
                $Readback.counts.ca_policies_changing_state = $caChanges.Count
                $switchedOff = @(Get-CaSwitchedOffNote -Names @(Get-CaSwitchedOffNames -Changes $caChanges))
                foreach ($line in $switchedOff) { Write-StampLog $line }
                foreach ($line in @(Get-DesktopSizeLine -Changes $changes)) { Write-StampLog $line }
                $from = if ($current) { [string] $current.mode } else { $null }
                if ($current -and $current.profile -ne $V.profile) {
                    throw (New-Refusal 'profile-change-refused' "refused: profile '$($current.profile)' is stamped and cannot change to '$($V.profile)' without stamp undo first (design section 15.3)")
                }
                if ($from -ne $V.mode) {
                    $Readback.mode_change = [ordered]@{ from = $from; to = [string] $V.mode }
                    Write-StampLog "planned diff: mode $(if ($from) { $from } else { '(none)' }) -> $($V.mode) (applies only through stamp apply of this plan)"
                }
                $record = [ordered]@{ run_id = $RunId; profile = $V.profile; mode = $V.mode; mode_change = $Readback.mode_change; resources_planned = $plan.resources_planned; ca_state_changes = @($caChanges); changes = @($changes); desktop_lost = (Test-DesktopLost -Changes $changes); planned_at = (Get-Date).ToUniversalTime().ToString('o') }
                # E2: the plan's encryption-at-host value is recorded; stamp apply passes this one and reads nothing again.
                $record[[string] (Get-EncryptionAtHostRules).plan_record_key] = [bool] $encryption.enabled
                $record[[string] (Get-AgentRegistrationRules).plan_record_key] = [bool] $agent
                # The key this plan was made with: Terraform's own sign-in used it too. stamp key -Remove takes this computer's OLD key
                # off only when the newest plan on file was made with the new one (lib/identity/Key.ps1).
                $record['signer_thumbprint'] = [string] $identity.thumbprint
                $record[[string] (Get-TakeoverRules).record_key] = [bool] $takeover
                if ($encryption.Contains('note')) { $record[[string] (Get-EncryptionAtHostRules).plan_record_note_key] = [string] $encryption.note }
                # What a person should know before the "yes", in whole sentences: the page shows them with the plan and in the question.
                $record['notes'] = @($switchedOff + @(Get-DesktopUserNote -Changes $changes) + @(Get-DesktopSizeLine -Changes $changes) + @($(if ($encryption.Contains('note')) { [string] $encryption.note })) | Where-Object { $_ })
                $record['stamp_commit'] = Get-StampCommit
                # The settings this plan was made from; apply compares them with the ones it would build. What the review says is
                # said here already, and never stops a plan: it changes nothing.
                $record['settings'] = $review.fingerprints
                foreach ($line in @(Get-SettingsReviewLines -Status $review)) { Write-StampLog $line; $record['notes'] += $line }
                Write-StampLog (Get-StampVersionLine -Line 'version_line' -Current $current)
                Write-JsonFile -Path (Join-Path $stateDir 'plans' "plan-$RunId.json") -Value $record
            } | Out-Null
        }
        'apply' {
            Assert-SizeAndRegionListed -V $V
            Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null   # design 18.1 D1, before the typed confirmation
            $plan = Get-LatestPlanRecord -StateDir $stateDir
            if (-not $plan) { throw (New-Refusal 'plan-missing' 'refused: no plan on record; run stamp plan first') }
            Assert-DeviceGroupIsTheDesktops -Graph $Clients.graph -V $V   # again: somebody may have added a device since the plan
            # D4: the caller names the plan it has shown; the newest plan on file must be that one. The rule is here, not in a page.
            if ($ExpectedPlan -and [string] $plan.run_id -cne $ExpectedPlan) { throw (New-Refusal 'plan-not-shown' "refused: the newest plan on file (run $($plan.run_id)) is not the plan that was shown (run $ExpectedPlan); make a plan again and look at it before building") }
            # J7 owner N1: BEFORE the typed confirmation, the recorded plan summary names every Conditional Access policy whose
            # state this apply would change ("will re-enable: <names>" / "will set report-only: <names>"), so a policy someone
            # set by hand is never changed back silently. A plan record from before the summary existed says so.
            if ($plan.Contains('ca_state_changes')) {
                foreach ($line in @(Get-CaStateChangeLines -Changes @($plan.ca_state_changes))) { Write-StampLog "plan summary (run $($plan.run_id)): $line" }
            } else { Write-StampLog "plan summary (run $($plan.run_id)): the plan record carries no Conditional Access summary; run stamp plan again to see one" }
            # D2: and every resource the plan changes, by address and action. A plan record from before the list says so.
            $summaryRules = (Get-StampData 'terraform').summary
            if ($plan.Contains('changes')) {
                Write-StampLog "plan summary (run $($plan.run_id)): $(@($plan.changes).Count) resource change(s)"
                foreach ($line in @(Get-TerraformChangeLines -Changes @($plan.changes)) + @(Get-DesktopSizeLine -Changes @($plan.changes))) { Write-StampLog "plan summary (run $($plan.run_id)): $line" }
            } else { Write-StampLog "plan summary (run $($plan.run_id)): $([string] $summaryRules.no_change_list_line)" }
            Write-PlannedDiskNote -Plan $plan   # a desktop built without encryption at host: what turning it on does
            $tenant = Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $Clients.bootstrap) -TenantId ([string] $V['tenant_id'])
            $Readback.tenant_id = $tenant.tenant_id
            $plannedChanges = @($(if ($plan.Contains('changes')) { $plan.changes } else { @() }) | Where-Object { $null -ne $_ })
            # A plan that deletes or replaces the desktop has its own phrase, before the usual word.
            # The settings review, before the usual questions: changed settings refuse, an old review asks for its own words.
            Write-UnusedReviewKey -V $V
            $reviewed = Assert-SettingsReviewed -V $V -Now $Clients.clock.Today() -Planned $(if ($plan.Contains('settings')) { $plan.settings } else { @{} })
            if (Test-DesktopLost -Changes $plannedChanges) { Confirm-TypedPhrase -Name ([string] $summaryRules.desktop_phrase) | Out-Null }
            Confirm-TypedPhrase -Name 'apply' | Out-Null
            if ($plan.profile -ne $V.profile -or $plan.mode -ne $V.mode) {
                throw (New-Refusal 'plan-stale' "refused: the last plan was for profile '$($plan.profile)' mode '$($plan.mode)' but the values file now says '$($V.profile)' '$($V.mode)'; run stamp plan again (a mode switch is never applied without a plan)")
            }
            if ($current -and $current.profile -ne $V.profile) {
                throw (New-Refusal 'profile-change-refused' "refused: profile '$($current.profile)' is stamped and cannot change to '$($V.profile)' without stamp undo first (design section 15.3)")
            }
            if ($plan.mode_change) { $Readback.mode_change = $plan.mode_change }
            $plannedAgent = Get-PlannedAgentRegistration -Plan $plan
            $plannedTakeover = Get-PlannedDesktopUserTakeover -Plan $plan
            $plannedEncryption = Get-PlannedEncryptionAtHost -Plan $plan   # E2: the plan's value; a record without one refuses
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Clock $Clients.clock -Body {
                # W3 / J6 check 5: every singleton's write-once prior record is written to the state storage account and read
                # back before any change; a re-apply finds it (sha verified) and leaves it alone. apply never changes the value:
                # the module holds what was recorded (both TF_VAR_ values equal); the switch is enforce's (J7).
                $singletons = Get-StampData 'singletons'
                # Review B1 (fix round): Terraform is the only writer of Conditional Access state. The recorded flag (set by
                # enforce, carried forward here, cleared by undo) is passed on every run; a record that says report-only while
                # a stamped policy reads enabled refuses, so no apply silently reverts the policies.
                $enforced = Test-StampEnforced -Current $current
                Assert-ApplyKeepsCaState -Graph $Clients.graph -Enforced $enforced
                $singletonIds = @()
                $held = [ordered]@{}
                foreach ($key in @($singletons.singletons.Keys)) {
                    $def = $singletons.singletons[$key]
                    $held[$key] = Assert-SingletonRecorded -Graph $Clients.graph -Storage $Clients.storage -Account $account -Def $def -Readback $Readback -FirstApply:($null -eq $current)
                    $singletonIds += [string] $def.object_id
                }
                # D1: the one builder plan used too, so the plan the operator confirmed was made from these same variables.
                $tfVars = Get-StampTerraformVariables -Enforced $enforced -Held $held -EncryptionAtHost $plannedEncryption -AgentRegistration $plannedAgent -DesktopUserTakeover $plannedTakeover
                # J4 check 10: the CA and strength modules apply first, as their own stage, at the parallelism data names.
                $stages = @(Get-DesktopUserStages -Stages @(Get-TerraformApplyStages) -Changes $plannedChanges)
                Assert-DesktopUserMayChange -Clients $Clients -V $V -Changes $plannedChanges   # read again now, before the first change
                # The record is written BEFORE the first stage (state 'applying'), so an apply that fails part way leaves something
                # undo and a new plan can work from; it becomes 'applied' only when every stage has returned.
                $record = [ordered]@{ state = 'applying'; profile = $V.profile; mode = $V.mode; applied_run_id = $RunId; changed_singletons = @($singletonIds); applied_at = (Get-Date).ToUniversalTime().ToString('o'); enforced = $enforced }
                $record[[string] (Get-TakeoverRules).record_key] = $plannedTakeover
                $record['settings_review'] = $reviewed
                $record['stamp_commit'] = Get-StampCommit   # the next plan says which version built this desktop
                Write-StampLog (Get-StampVersionLine -Line 'version_apply_line' -Current $current)
                if ($enforced) { foreach ($k in 'enforced_run_id', 'enforced_at') { if ($current.ContainsKey($k)) { $record[$k] = $current[$k] } } }
                Copy-WorkstationRecord -From $current -To $record
                Write-JsonFile -Path (Join-Path $stateDir 'current.json') -Value $record
                try { $applied = $Clients.terraform.Apply($plan.run_id, $stages, $tfVars, $plannedChanges) }
                catch { Write-StampLog 'apply stopped part way: what it made is still there and is recorded (state applying). Next: stamp undo to remove it, or stamp plan and stamp apply to finish it'; throw }
                $Readback.counts.resources_changed = [int] $applied.resources_changed
                # D3: every address this apply changed that the recorded plan did not list is named: creates and updates only, because
                # a delete or replace that was not listed has refused its stage before the apply (Assert-DestructionPlanned). An address in two stages counts once.
                if ($plan.Contains('changes')) {
                    $notInPlan = @(Get-ChangesNotInPlan -Applied @($(if ($applied.Contains('changes')) { $applied.changes } else { @() })) -Planned @($plan.changes))
                    foreach ($c in $notInPlan) { Write-StampLog ([string] $summaryRules.not_in_plan_line).Replace('{address}', [string] $c.address).Replace('{action}', [string] $c.action).Replace('{stage}', [string] $c.stage) }
                    $Readback.counts.changes_not_in_plan = $notInPlan.Count
                    Write-StampLog "apply: $($notInPlan.Count) change(s) not in the plan (run $($plan.run_id))"
                } else { Write-StampLog ([string] $summaryRules.not_compared_line) }
                $record.state = 'applied'
                $record.applied_at = (Get-Date).ToUniversalTime().ToString('o')
                Write-JsonFile -Path (Join-Path $stateDir 'current.json') -Value $record
            } | Out-Null
            # The last step, after the state account is closed: the desktop's device into its group, the policies on it.
            Invoke-WorkstationAfterApply -Clients $Clients -V $V -Readback $Readback -Account $account -StateDir $stateDir
        }
        'workstation' {
            Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null
            $tenant = Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $Clients.bootstrap) -TenantId ([string] $V['tenant_id'])
            $Readback.tenant_id = $tenant.tenant_id
            Invoke-WithRunLock -Account $account -StateDir $stateDir -Body { Invoke-StampWorkstation -Clients $Clients -V $V -Readback $Readback -Current $current -StateDir $stateDir }
        }
        'undo' {
            Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null
            $tenant = Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $Clients.bootstrap) -TenantId ([string] $V['tenant_id'])
            $Readback.tenant_id = $tenant.tenant_id
            if (-not $current) { throw (New-Refusal 'nothing-stamped' "refused: nothing is stamped (no current record at $(Join-Path $stateDir 'current.json')), so there is nothing to undo. A desktop that was built on another computer has its record in that computer's state folder") }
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
            Invoke-StampBootstrap -Clients $Clients -V $V -Readback $Readback | Out-Null
        }
        'breakglass' {
            # Under the operator's delegated sign-in (NB5), outside state: discover, create what is missing with -Create, read methods back.
            # -Create makes accounts that rule the tenant from data/breakglass.json: a changed setting refuses, as in bootstrap.
            if ($CreateBreakGlass) { Assert-SettingsReviewed -V $V -Now $Clients.clock.Today() -NoQuestion | Out-Null }
            Invoke-BreakGlass -Operator $Clients.operator -Readback $Readback -Create:$CreateBreakGlass
            $group = Find-BreakGlassGroup -Operator $Clients.operator -Rules (Get-BreakGlassRules)
            $key = [string] (Get-StampData 'bootstrap').groups.emergency_values_key
            Write-StampLog "$key`: $($group.id)"
            Update-ValuesFile -V $V -Ids ([ordered]@{ $key = [string] $group.id })
        }
        'signin' {
            # B1: the only place the stamp starts a sign-in. az login for the values file's tenant (browser), the values file's
            # subscription, then the same account guard every other verb uses. az's output is dropped: it names accounts.
            Invoke-OperatorSignIn -Clients $Clients -V $V
            Write-StampLog 'signin: signed in to the values file''s tenant and subscription'
            Write-StampLog "signin: $((Get-LiveClientRules).operator.az_folder.lines[$(if ((Get-StampAzureFolder).own) { 'own' } else { 'given' })])"
        }
        'signout' {
            Invoke-StampSignOut -Clients $Clients -V $V -Readback $Readback -Current $current -Account $account -StateDir $stateDir
        }
        'status' {
            # B2: reads only. No state account, no firewall change, no write: the card and connect_ready go into the read-back.
            if (Test-StampProgress) { $who = Read-SignedInAccount -Client $Clients.bootstrap; if ($who.state -cne 'unread') { Write-SignedInAccount -Account $who.account -V $V } }
            Write-StatusCard -Card (Get-StatusCard -Clients $Clients -V $V -Current $current) -Readback $Readback
        }
        'connect' {
            # B3: connect_ready first (the same rule status uses), a start when the desktop is off, then it is opened on this machine.
            if (-not $current) { Write-StatusCard -Card (Get-StatusCard -Clients $Clients -V $V -Current $current) -Readback $Readback; throw (New-Refusal 'nothing-stamped' 'refused: nothing is stamped (no current record), so there is no desktop to connect to') }
            Invoke-StampConnect -Clients $Clients -V $V -Readback $Readback -Current $current -Account $account -StateDir $stateDir -Web:$WebClient
        }
        'start' {
            Start-StampDesktop -Clients $Clients -V $V -Readback $Readback -Current $current -Account $account -StateDir $stateDir | Out-Null
        }
        'stop' {
            Invoke-StampStop -Clients $Clients -V $V -Readback $Readback -Current $current -Account $account -StateDir $stateDir
        }
        'app' {
            $Readback.tenant_id = Invoke-StampApp -Clients $Clients -V $V -Current $current -MsiPath ([string] $App['msi']) -Sha256 ([string] $App['sha256']) -Remove:([bool] $App['remove']) -Account $account -StateDir $stateDir
        }
        'key' {
            # lib/identity/Key.ps1: under the operator's sign-in only. -List reads; the other two hold the run lock, so neither
            # overlaps a plan, an apply or a stop on this PC (a plan that is running holds the old key).
            if ([bool] $KeyArgs['list']) { Invoke-StampKeyList -Clients $Clients -V $V -Readback $Readback | Out-Null }
            elseif ([bool] $KeyArgs['remove']) { Invoke-WithRunLock -Account $account -StateDir $stateDir -Body { Remove-StampKey -Clients $Clients -V $V -Readback $Readback -StateDir $stateDir -Target ([string] $KeyArgs['target']) } | Out-Null }
            else { Invoke-WithRunLock -Account $account -StateDir $stateDir -Body { Invoke-StampKey -Clients $Clients -V $V -Readback $Readback -StateDir $stateDir -Name ([string] $KeyArgs['name']) -Renew:([bool] $KeyArgs['renew']) } | Out-Null }
        }
        'new-version' {
            # The page's daily look (data/ui.json update): one GET with no token and no sign-in, once a day at most.
            Invoke-NewVersionLook -Releases $Clients.releases -StateDir $stateDir | Out-Null
        }
        'tools' {
            # D2: what is there of Terraform and the Azure CLI; with -Get, what is missing is fetched from its maker, checked
            # and put into this account's own folder. No sign-in, no record, no tenant.
            Invoke-StampTools -Tools $Clients.tools -Readback $Readback -Get:$GetTools | Out-Null
        }
        'move-user' {
            $person = $NewUser
            Invoke-WithRunLock -Account $account -StateDir $stateDir -Body { Invoke-StampMoveUser -Clients $Clients -V $V -Readback $Readback -Current $current -To $person } | Out-Null
        }
        'verify-clean' {
            # J7 check 5 (lib/undo/Undo.ps1): polled listings, break-glass named as kept, an error never read as empty.
            Invoke-VerifyClean -Clients $Clients -V $V -Readback $Readback
        }
        'enforce' {
            # On hold on a real tenant, before any read. It asks which clients are in use and nothing else: no setting switches it
            # off (data/gates.json enforce.on_hold holds the words only). On the fakes enforce runs: there is no tenant behind them.
            if ([string] $Clients.kind -cne 'fake') { throw (New-Refusal 'enforce-on-hold' ([string] (Get-StampData 'gates').enforce.on_hold)) }
            # J7 check 3 (lib/gates/Enforce.ps1): the only verb that turns the Conditional Access flag on (Terraform applies
            # it and records it) and the only place Security Defaults goes off. Account guard, tenant check and the phrase first.
            Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null
            $tenant = Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $Clients.bootstrap) -TenantId ([string] $V['tenant_id'])
            $Readback.tenant_id = $tenant.tenant_id
            $enforceReviewed = Assert-SettingsReviewed -V $V -Now $Clients.clock.Today()   # it builds the sign-in rules from today's files
            Confirm-TypedPhrase -Name 'enforce' | Out-Null
            if (-not $current) { throw (New-Refusal 'nothing-stamped' 'refused: nothing is stamped (no current record); run stamp plan and stamp apply first') }
            if ($current.ContainsKey('state') -and $current.state -ne 'applied') { throw (New-Refusal 'apply-incomplete' "refused: the last apply did not finish (current record state '$($current.state)'); run stamp plan and stamp apply to finish it before enforcing") }
            Invoke-WithStateFirewall -Storage $Clients.storage -Network $Clients.network -Account $account -RunId $RunId -StateDir $stateDir -Readback $Readback -Clock $Clients.clock -Body {
                $current['settings_review'] = $enforceReviewed
                Invoke-Enforce -Clients $Clients -V $V -Readback $Readback -Current $current -Account $account -StateDir $stateDir
            } | Out-Null
        }
    }
}

$runId = [guid]::NewGuid().ToString('N').Substring(0, 12)
$timedRead = (($Timed -and $Verb -eq 'status') -or $Verb -eq 'new-version' -or ($Verb -eq 'tools' -and -not $Get))   # new-version and tools: the page's own looks, which nobody asked for
$clients = $null
$readback = $null
$readbackDir = $null
$exit = 0
try {
    # J8a: the live clients read the values file (tenant, subscription, client id, signer), so it is parsed first.
    Write-StampProgress -Kind ([string] $progressKinds.stage_kind) -Id $Verb -State started -More ([ordered]@{ run = $runId })
    $v = Get-StampValues -Path $Values
    $clients = New-StampClients -Values $v
    $readback = New-Readback -Verb $Verb -RunId $runId -Clients $clients.kind
    $readback.profile = $v.profile
    $readback.mode = $v.mode
    $readbackDir = Join-Path (Resolve-PriorRecordsDir -Dir $v.state_dir) 'readback'
    Write-StampLog "run $runId`: $Verb (profile $($v.profile), mode $($v.mode), clients $($clients.kind))"
    Invoke-StampVerb -Verb $Verb -V $v -Clients $clients -Readback $readback -RunId $runId -CreateBreakGlass:$Create -WebClient:$Web -ExpectedPlan $ExpectPlan -App @{ msi = $Msi; sha256 = $Sha256; remove = [bool] $Remove } -KeyArgs @{ list = [bool] $List; remove = [bool] $Remove; target = $Target; name = $Name; renew = [bool] $Renew } -NewUser $To -GetTools:$Get
    $path = Write-Readback -Readback $readback -Dir $readbackDir -Result 'ok'
    Write-StampLog "ok; read-back $path"
    if ($timedRead) {
        # D4: a timed read makes no run bundle, and only the newest status read-back is kept.
        Get-ChildItem -LiteralPath $readbackDir -Filter "readback-$Verb-*.json" | Where-Object { $_.FullName -ne $path } | Remove-Item -Force -ErrorAction SilentlyContinue
    } else {
        $bundle = Write-RunBundle -StateDir (Split-Path -Parent $readbackDir) -RunId $runId -ReadbackPath $path
        Write-StampLog "bundle $bundle"
    }
    Write-StampProgress -Kind ([string] $progressKinds.end_kind) -Id $Verb -State done -Seconds $runClock.Elapsed.TotalSeconds
} catch {
    # A refusal thrown inside a client method arrives wrapped (MethodInvocationException): walk to the root cause.
    $ex = $_.Exception
    while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
    if ($ex -is [StampRefusal]) {
        Write-Error -Message $ex.Message -ErrorAction Continue
        if ($readbackDir) { try { $p = Write-Readback -Readback $readback -Dir $readbackDir -Result 'refused' -Refusal $ex.Reason; if (-not $timedRead) { Write-RunBundle -StateDir (Split-Path -Parent $readbackDir) -RunId $runId -ReadbackPath $p | Out-Null } } catch { Write-StampLog "WARNING: writing the read-back or the bundle: $($_.Exception.Message)" } }
        $exit = 2
        Write-StampProgress -Kind ([string] $progressKinds.end_kind) -Id $Verb -State failed -Seconds $runClock.Elapsed.TotalSeconds -More ([ordered]@{ reason = [string] $ex.Reason })
    } else {
        Write-Error -Message "error: $($_.Exception.Message)" -ErrorAction Continue
        if ($readbackDir) { try { $p = Write-Readback -Readback $readback -Dir $readbackDir -Result 'failed'; if (-not $timedRead) { Write-RunBundle -StateDir (Split-Path -Parent $readbackDir) -RunId $runId -ReadbackPath $p | Out-Null } } catch { Write-StampLog "WARNING: writing the read-back or the bundle: $($_.Exception.Message)" } }
        $exit = 1
        Write-StampProgress -Kind ([string] $progressKinds.end_kind) -Id $Verb -State failed -Seconds $runClock.Elapsed.TotalSeconds
    }
}
exit $exit
