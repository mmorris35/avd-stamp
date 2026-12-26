# J7 check 3: the enforce gate end-to-end on the fakes. Deny by default (review B2), the B1 order, and the N1 refusal.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:SdUrl = '/policies/identitySecurityDefaultsEnforcementPolicy'
    $script:Phrases = (Get-StampData 'confirmations').phrases
    $script:ApplyTyped = @($Typed.apply)
    $script:EnforceTyped = @([string] $script:Phrases.enforce)
    function Initialize-StampedWorld {
        # plan + apply on a fresh gate-passing world: policies report-only, operator sign-ins seeded by the fake apply. Since the
        # workstation step, apply ends with the Intune policies assigned to the device group; CallsAfterApply marks where
        # enforce's own writes begin in the fake's call log.
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $script:ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $script:CallsAfterApply = @((Read-FakeState).calls).Count
        return $w
    }
    function Set-SignInResult {
        # Every operator sign-in row that evaluated the given policy (or all) gets this result.
        param([string] $Result, [string] $PolicyId = '')
        $res = $Result; $pid0 = $PolicyId
        Edit-FakeState { param($s) foreach ($row in $s.sign_ins) { foreach ($a in @($row.appliedConditionalAccessPolicies)) { if (-not $pid0 -or $a.id -eq $pid0) { $a.result = $res } } } }
    }
    function Get-StampPolicyIds { @((Read-FakeState).ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') } | ForEach-Object { [string] $_.id }) }
}

Describe 'enforce is on hold on a real tenant' {
    It 'the live clients are refused by name before anything is read; twin: the fakes are not held' {
        $w = New-TestWorld
        $saved = $env:STAMP_FAKE_CLIENTS
        try { $env:STAMP_FAKE_CLIENTS = $null; $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped } finally { $env:STAMP_FAKE_CLIENTS = $saved }
        $r.exit | Should -Be 2 -Because $r.output
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-on-hold'
        @((Read-FakeState).calls).Count | Should -Be 0
        $f = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        (Get-LatestReadback $w).refusal | Should -Not -Be 'enforce-on-hold' -Because $f.output
    }
    It 'the hold stands exactly as long as an enforce that stopped can''t be finished: the change that lets it go on takes the hold out' {
        # The mark: enforce writes $Current['enforcing'] into the record before its first write, and may run again when it finds it.
        $marked = (Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'gates' 'Enforce.ps1') -Raw) -match "\`$Current\['enforcing'\]"
        (Get-Content -LiteralPath $StampScript -Raw) -match "'enforce-on-hold'" | Should -Be (-not $marked)
        (Get-StampData 'gates').enforce.ContainsKey('on_hold') | Should -Be (-not $marked)
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'README.md') -Raw) -match 'enforce-on-hold' | Should -Be (-not $marked) -Because 'the README says the same'
    }
}

Describe 'enforce with a sign-in rule that is missing' {
    It 'refuses by name before anything changes: no Terraform, every other rule still in test mode, and the next plan and build go on' {
        $w = Initialize-StampedWorld
        $gone = "stamp: $((Get-StampData 'ca-templates').templates['block-device-code'].display_name)"
        Edit-FakeState { param($s) $s.ca_policies = @($s.ca_policies | Where-Object { [string] $_.displayName -cne $gone }); $s.tf_state = @($s.tf_state | Where-Object { [string] $_ -notlike '*"block-device-code"*' }) }
        $before = @((Read-FakeState).calls).Count
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2 -Because $r.output
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-rules-missing'
        ($r.output -replace '\s+', ' ') | Should -Match ([regex]::Escape($gone))
        $s = Read-FakeState
        @($s.calls | Select-Object -Skip $before | Where-Object { $_ -like 'terraform *' -or $_ -match '^(POST|PATCH|DELETE) ' }).Count | Should -Be 0
        @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') -and $_.state -ne 'enabledForReportingButNotEnforced' }).Count | Should -Be 0
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        @((Read-FakeState).ca_policies | Where-Object { [string] $_.displayName -ceq $gone }).Count | Should -Be 1
    }
    It 'an enforce that stopped half way (<on> rules on, the record says not enforced): apply and enforce refuse and name the way back; that way works, and so does undo' -ForEach @(@{ on = 5; way = 'by hand' }, @{ on = 9; way = 'undo' }) {
        $w = Initialize-StampedWorld
        $count = $on
        Edit-FakeState { param($s) $i = 0; foreach ($p in $s.ca_policies) { if ([string] $p.displayName -like 'stamp: *' -and $i -lt $count) { $p.state = 'enabled'; $i++ } } }
        $back = ([string] (Get-StampData 'gates').enforce.way_back.defaults_on) -replace '\s+', ''
        foreach ($c in @(@{ verb = 'apply'; typed = $ApplyTyped; refusal = 'apply-would-revert-ca' }, @{ verb = 'enforce'; typed = $EnforceTyped; refusal = 'enforce-not-report-only' })) {
            $r = Invoke-Stamp -Verb $c.verb -Values $w.values -Typed $c.typed
            $r.exit | Should -Be 2
            (Get-LatestReadback $w).refusal | Should -Be $c.refusal
            ($r.output -replace '\s+|\|', '') | Should -Match ([regex]::Escape($back))
        }
        if ($way -ceq 'undo') {
            $u = Invoke-Stamp -Verb undo -Values $w.values -Typed @([string] (Get-StampData 'confirmations').phrases.undo)
            $u.exit | Should -Be 0 -Because $u.output
            @((Read-FakeState).stamp_objects).Count | Should -Be 0
            (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
        } else {
            Edit-FakeState { param($s) foreach ($p in $s.ca_policies) { if ([string] $p.displayName -like 'stamp: *') { $p.state = 'enabledForReportingButNotEnforced' } } }
            foreach ($c in @(@{ verb = 'apply'; typed = $ApplyTyped }, @{ verb = 'enforce'; typed = $EnforceTyped })) {   # "then run this command again"
                $r = Invoke-Stamp -Verb $c.verb -Values $w.values -Typed $c.typed
                $r.exit | Should -Be 0 -Because $r.output
            }
            (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeFalse
        }
    }
    It 'an enforce that ran to its end and whose record is lost: nobody is told to take the only MFA back; undo puts Security Defaults on again (Security Defaults <sd>)' -ForEach @(@{ sd = 'off' }, @{ sd = 'not readable' }) {
        $w = Initialize-StampedWorld
        (Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped).exit | Should -Be 0
        $path = Join-Path $w.state 'current.json'
        $rec = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable; $rec.enforced = $false; $rec | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8
        if ($sd -ceq 'not readable') { Edit-FakeState { param($s) $s['singleton_read_throws'] = $true } }
        $words = (Get-StampData 'gates').enforce.way_back
        foreach ($c in @(@{ verb = 'apply'; typed = $ApplyTyped; refusal = 'apply-would-revert-ca' }, @{ verb = 'enforce'; typed = $EnforceTyped; refusal = 'enforce-not-report-only' })) {
            if ($c.verb -ceq 'apply' -and $sd -ceq 'not readable') {   # the refusal itself: whether apply reads the setting before it is another matter
                $e = { Assert-ApplyKeepsCaState -Graph (New-FakeClients).graph -Enforced $false } | Should -Throw -PassThru
                $e.Exception.Reason | Should -Be $c.refusal
                $e.Exception.Message | Should -Match ([regex]::Escape([string] $words.defaults_off))
                continue
            }
            $r = Invoke-Stamp -Verb $c.verb -Values $w.values -Typed $c.typed
            $r.exit | Should -Be 2
            (Get-LatestReadback $w).refusal | Should -Be $c.refusal
            $said = $r.output -replace '\s+|\|', ''
            $said | Should -Match ([regex]::Escape((([string] $words.defaults_off) -replace '\s+', '')))
            $said | Should -Not -Match ([regex]::Escape((([string] $words.defaults_on).Substring(0, 60) -replace '\s+', '')))
        }
        Edit-FakeState { param($s) $s['singleton_read_throws'] = $false }
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeFalse -Because 'the refusals changed nothing'
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed @([string] (Get-StampData 'confirmations').phrases.undo)
        $u.exit | Should -Be 0 -Because $u.output
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
        @((Read-FakeState).stamp_objects).Count | Should -Be 0
    }
    It 'terms of use count only with their id in the values file' {
        $all = @((Get-StampData 'ca-templates').templates.Values | Where-Object { -not ($_.ContainsKey('requires_terms_of_use_id') -and $_.requires_terms_of_use_id) } | ForEach-Object { [ordered]@{ displayName = "stamp: $($_.display_name)" } })
        { Assert-StampCaPoliciesThere -Policies $all -V @{} } | Should -Not -Throw
        ({ Assert-StampCaPoliciesThere -Policies $all -V @{ terms_of_use_id = '99999999-9999-9999-9999-999999999999' } } | Should -Throw -PassThru).Exception.Reason | Should -Be 'enforce-rules-missing'
    }
}

Describe 'enforce: the passing path and its order (end-to-end)' {
    BeforeAll { $script:w = Initialize-StampedWorld }
    It 'enforce passes: CA enabled through Terraform and read back, Intune assigned, THEN Security Defaults off and read back; the Prefer header was sent' {
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 0 -Because $r.output
        $s = Read-FakeState
        $s.singletons[$SdUrl].isEnabled | Should -BeFalse
        @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') -and $_.state -ne 'enabled' }).Count | Should -Be 0
        @($s.compliance_policies | Where-Object { @($_.assignments).Count -eq 0 }).Count | Should -Be 0
        $calls = @($s.calls)
        $firstPatchCa = @(0..($calls.Count - 1) | Where-Object { $calls[$_] -like 'terraform ca-policy * state=enabled' })[0]
        # Review B1: no Graph PATCH of a policy anywhere; the CA stage (module.authstrength + module.ca) ran with the flag, and the
        # singletons stage carried the flag too (its -target pulls module.ca in).
        @($calls | Where-Object { $_ -like 'PATCH identity/conditionalAccess/policies/*' }).Count | Should -Be 0
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_ca_enforced=true' }).Count | Should -Be 2
        @($calls | Where-Object { $_ -like 'terraform ca: apply * -target=module.ca' }).Count | Should -Be 2   # stamp apply and enforce
        $firstAssign = @($script:CallsAfterApply..($calls.Count - 1) | Where-Object { $calls[$_] -like 'POST deviceManagement/*/assign*' })[0]   # enforce's own first assignment
        $sdOff = @(0..($calls.Count - 1) | Where-Object { $calls[$_] -like 'PATCH /policies/identitySecurityDefaultsEnforcementPolicy isEnabled=False*' })[0]
        $firstPatchCa | Should -BeLessThan $firstAssign
        $firstAssign | Should -BeLessThan $sdOff
        @($calls | Where-Object { $_ -like 'GET auditLogs/signIns*Prefer=include-unknown-enum-members' }).Count | Should -BeGreaterThan 0
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_allow_change=true' }).Count | Should -Be 1
        @($calls | Where-Object { $_ -like 'terraform singletons: apply * -target=module.tenant_singletons' }).Count | Should -Be 1
        $rb = Get-LatestReadback $w
        $rb.counts.ca_policies_enabled | Should -BeGreaterThan 0
        $rb.counts.intune_policies_assigned | Should -BeGreaterThan 0
        $rb.counts.signins_evaluated | Should -BeGreaterThan 0
        $rb.enforce_without_signin_evidence | Should -BeFalse
        @($rb.objects | Where-Object { $_.id -eq 'securityDefaults' -and $_.state -eq 'changed' }).Count | Should -Be 1
        $current = Get-Content (Join-Path $w.state 'current.json') -Raw | ConvertFrom-Json -AsHashtable
        $current.enforced | Should -BeTrue
        $current.enforced_run_id | Should -Be $rb.run_id
    }
    It 'after enforce, readback expects enabled policies and assigned objects: OK, exit 0' {
        $r = Invoke-Stamp -Verb readback -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        @($rb.objects | Where-Object { $_.state -eq 'MISSING' }).Count | Should -Be 0
        $rb.counts.ca_policies_not_report_only | Should -BeGreaterThan 0
    }
    It 'a second enforce refuses by name: the policies are no longer report-only' {
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-not-report-only'
    }
}

Describe 'enforce twins: deny by default (review B2) and the gates (end-to-end)' {
    BeforeEach { $script:w = Initialize-StampedWorld }
    AfterEach {
        # Every refusal leaves the tenant untouched: Security Defaults on, every stamped policy report-only, and the refused
        # enforce assigned nothing (the assignments apply's workstation step made are from before it).
        $s = Read-FakeState
        $s.singletons[$SdUrl].isEnabled | Should -BeTrue
        @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') -and $_.state -eq 'enabled' }).Count | Should -Be 0
        @(@($s.calls) | Select-Object -Skip $script:CallsAfterApply | Where-Object { $_ -like 'POST deviceManagement/*/assign*' }).Count | Should -Be 0
    }
    It 'twin: reportOnlyFailure for one policy refuses naming the policy, the value and the count' {
        $id = (Get-StampPolicyIds)[0]
        Set-SignInResult -Result 'reportOnlyFailure' -PolicyId $id
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-signin-result'
        $r.output | Should -Match "policy $id has sign-in result\(s\) not on the accepted list: reportOnlyFailure x2"
    }
    It 'twin: <value> is refused by name (deny by default: anything off the accepted list)' -ForEach @(
        @{ value = 'reportOnlyInterrupted' }, @{ value = 'notEnabled' }, @{ value = 'unknownFutureValue' }, @{ value = 'success' }, @{ value = 'someFutureValueNotOnAnyList' }
    ) {
        Set-SignInResult -Result $value
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-signin-result'
        $r.output | Should -Match ([regex]::Escape($value))
    }
    It 'reportOnlyNotApplied is accepted (the policy did not apply to that sign-in)' {
        Set-SignInResult -Result 'reportOnlyNotApplied'
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 0 -Because $r.output
        # undo the enforce for the AfterEach invariant: this case is a pass, so restore the world by hand
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $true; foreach ($p in $s.ca_policies) { if ($p.state -eq 'enabled') { $p.state = 'enabledForReportingButNotEnforced' } }; foreach ($p in $s.compliance_policies) { $p.assignments = @() } }
        $script:CallsAfterApply = @((Read-FakeState).calls).Count   # its assignments are a passing enforce's own: the invariant is about refusals
    }
    It 'twin: a policy with ZERO sign-ins in the window refuses: no evidence is not a pass' {
        $id = (Get-StampPolicyIds)[0]
        Edit-FakeState { param($s) $s.sign_ins = @($s.sign_ins | Where-Object { @($_.appliedConditionalAccessPolicies | Where-Object { $_.id -eq $id }).Count -eq 0 }) }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-no-signin-evidence'
        $r.output | Should -Match "policy $id was evaluated by 0 of"
    }
    It 'twin: sign-ins older than the data window do not count (the clock moved on)' {
        $hours = [int] (Get-StampData 'gates').enforce.signin_window_hours
        Edit-FakeState { param($s) $s.clock_seconds = ($hours + 1) * 3600 }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -BeIn @('enforce-no-signin-evidence', 'breakglass-signin-test-missing')
    }
    It 'twin: without the Prefer header the fake returns unknownFutureValue, which refuses (the header is the rule, from data)' {
        $c = New-FakeClients
        $rows = @($c.graph.ListSignIns('77777777-7777-7777-7777-777777777777', (Get-FakeClockBase).AddDays(-1), (Get-FakeClockBase).AddDays(1), @{}))
        $rows.Count | Should -BeGreaterThan 0
        @($rows | ForEach-Object { $_.appliedConditionalAccessPolicies } | ForEach-Object { $_.result } | Sort-Object -Unique) | Should -Be @('unknownFutureValue')
        $with = @($c.graph.ListSignIns('77777777-7777-7777-7777-777777777777', (Get-FakeClockBase).AddDays(-1), (Get-FakeClockBase).AddDays(1), (Get-PreferHeaders)))
        @($with | ForEach-Object { $_.appliedConditionalAccessPolicies } | ForEach-Object { $_.result } | Sort-Object -Unique) | Should -Be @('reportOnlySuccess')
    }
    It 'twin: no break-glass sign-in test inside the cadence refuses by name' {
        Edit-FakeState { param($s) $s.sign_ins = @($s.sign_ins | Where-Object { $_.userId -ne '66666666-6666-6666-6666-666666666662' }) }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'breakglass-signin-test-missing'
        $r.output | Should -Match '66666666-6666-6666-6666-666666666662 has no successful sign-in'
    }
    It 'twin: a failed break-glass sign-in (errorCode not 0) is not a test' {
        Edit-FakeState { param($s) foreach ($row in $s.sign_ins) { if ($row.userId -like '66666666-*') { $row.status = @{ errorCode = 50126 } } } }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'breakglass-signin-test-missing'
    }
    It 'twin: the wrong enforce phrase refuses before anything is read' {
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed @('please')
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-phrase-mismatch'
    }
    It 'twin: the operator outside the stamp-admin group refuses enforce' {
        Edit-FakeState { param($s) foreach ($g in $s.groups) { if ($g.id -eq '22222222-2222-2222-2222-222222222222') { $g.members = @() } } }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'operator-not-stamp-admin'
    }
    It 'twin: the wrong signed-in tenant refuses enforce before the typed confirmation' {
        Edit-FakeState { param($s) $s.account.tenantId = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'wrong-tenant'
    }
}

Describe 'enforce, then undo, beside another tool''s policies that start like the stamp''s and were made after apply' {
    It 'both pass; theirs keep their state and assignments, and no call names them' {
        $w = Initialize-StampedWorld
        Edit-FakeState { param($s)
            $s.ca_policies = @($s.ca_policies) + @(@{ id = 'ffffffff-0000-0000-0000-000000000003'; displayName = 'stamp: another tool'; state = 'enabledForReportingButNotEnforced'; conditions = @{ users = @{ excludeGroups = @() } } })
            $s.compliance_policies = @($s.compliance_policies) + @(@{ id = 'ffffffff-0000-0000-0000-000000000004'; displayName = 'stamp: another tool'; assignments = @(@{ target = @{ groupId = 'keep' } }) })
            $s.configuration_policies = @($s.configuration_policies) + @(@{ id = 'ffffffff-0000-0000-0000-000000000005'; name = 'stamp: another tool'; settings = @(); assignments = @(@{ target = @{ groupId = 'keep' } }) }) }
        foreach ($step in @{ verb = 'enforce'; typed = $EnforceTyped }, @{ verb = 'undo'; typed = @([string] $Phrases.undo) }) {
            $r = Invoke-Stamp -Verb $step.verb -Values $w.values -Typed $step.typed
            $r.exit | Should -Be 0 -Because "$($step.verb)`: $($r.output)"
            $s = Read-FakeState
            @($s.ca_policies | Where-Object { $_.displayName -eq 'stamp: another tool' })[0].state | Should -Be 'enabledForReportingButNotEnforced' -Because $step.verb
            @($s.compliance_policies | Where-Object { $_.displayName -eq 'stamp: another tool' })[0].assignments[0].target.groupId | Should -Be 'keep' -Because $step.verb
            @($s.configuration_policies | Where-Object { $_.name -eq 'stamp: another tool' })[0].assignments[0].target.groupId | Should -Be 'keep' -Because $step.verb
        }
        @((Read-FakeState).calls | Where-Object { $_ -match 'ffffffff-0000-0000-0000-00000000000[345]' }).Count | Should -Be 0
    }
}

Describe 'enforce: unreadable sign-in logs need the typed phrase (design 3.2(c))' {
    BeforeEach { $script:w = Initialize-StampedWorld; Edit-FakeState { param($s) $s.sign_ins_throw = $true } }
    It 'twin: without the phrase, enforce refuses and changes nothing' {
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed ($EnforceTyped + @('no'))
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-phrase-mismatch'
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
    }
    It 'with the phrase, enforce proceeds and the read-back records enforce_without_signin_evidence' {
        # The break-glass sign-in test also reads the (unreadable) log, so this path can only reach the phrase; the fake
        # throws for every sign-in read, so the run ends at the break-glass test with an error (exit 1), never a silent pass.
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed ($EnforceTyped + @([string] $Phrases.enforce_without_signin_evidence))
        $r.exit | Should -Be 1
        $r.output | Should -Match 'enforce without sign-in evidence: the typed phrase was given'
        (Get-LatestReadback $w).enforce_without_signin_evidence | Should -BeTrue
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
    }
}

Describe 'enforce: Security Defaults goes off ONLY after the CA MFA policy reads back enabled (review B1, N1)' {
    BeforeEach { $script:w = Initialize-StampedWorld }
    It 'twin: a Graph write that does not take (the MFA policy stays report-only) refuses before the singletons stage' {
        # Model a PATCH that returns 204 but changes nothing for the MFA policy: the fake marks the row sticky.
        $mfaName = "stamp: $((Get-StampData 'ca-templates').templates['mfa-all-users'].display_name)"
        $c = New-FakeClients
        $rb = New-Readback -Verb enforce -RunId 'abcdef012345' -Clients fake
        $s = Read-FakeState
        $mfaId = [string] (@($s.ca_policies | Where-Object { $_.displayName -eq $mfaName })[0].id)
        # In-process: the tenant shows every policy enabled except the MFA one (no wrapper path writes CA state, so the fake
        # tenant is edited directly), then ask the fake Terraform for the SD switch as enforce would.
        Edit-FakeState { param($st) foreach ($p in $st.ca_policies) { if (([string] $p.displayName).StartsWith('stamp: ') -and $p.id -ne $mfaId) { $p.state = 'enabled' } } }
        $stage = (Get-StampData 'gates').enforce.security_defaults_stage
        $stages = @([ordered]@{ name = $stage.name; arguments = @('apply') + @($stage.targets | ForEach-Object { "-target=$_" }) })
        $e = { $c.terraform.Apply('run0', $stages, @{ TF_VAR_security_defaults_is_enabled = 'false'; TF_VAR_security_defaults_current = 'true'; TF_VAR_allow_change = 'true' }, @()) } | Should -Throw -PassThru
        $e.Exception.Message | Should -Match 'N1'
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
        $rb.counts.resources_changed | Should -Be 0
    }
    It 'twin: allow_change without the MFA policy enabled is refused by the fake Terraform (the module precondition), and never reached by the wrapper' {
        $c = New-FakeClients
        $e = { $c.terraform.Apply('run0', @([ordered]@{ name = 'singletons'; arguments = @('apply', '-target=module.tenant_singletons') }), @{ TF_VAR_security_defaults_is_enabled = 'false'; TF_VAR_security_defaults_current = 'true'; TF_VAR_allow_change = 'true' }, @()) } | Should -Throw -PassThru
        $e.Exception.Message | Should -Match "reads state 'enabledForReportingButNotEnforced', not 'enabled' \(N1\)"
        $e2 = { $c.terraform.Apply('run0', @([ordered]@{ name = 'all'; arguments = @('apply') }), @{ TF_VAR_security_defaults_is_enabled = 'false'; TF_VAR_security_defaults_current = 'true' }, @()) } | Should -Throw -PassThru
        $e2.Exception.Message | Should -Match 'never changes isEnabled'
    }
    It 'twin: with no prior record, enforce refuses the switch by name after enabling CA (the record is what undo restores from)' {
        Edit-FakeState { param($s) $s.storage['ststampexample'].blobs = [ordered]@{} }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'prior-record-missing'
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
    }
}

Describe 'review B1: a plain apply after enforce keeps Conditional Access enabled (Terraform is the only writer of CA state)' {
    BeforeEach { $script:w = Initialize-StampedWorld; (Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped).exit | Should -Be 0 }
    It 'plan then apply after enforce: exit 0, every stamped policy still enabled, Security Defaults still off, no CA state write, the flag carried forward' {
        $n = @((Read-FakeState).calls).Count
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $s = Read-FakeState
        $s.singletons[$SdUrl].isEnabled | Should -BeFalse
        $stamped = @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') })
        $stamped.Count | Should -BeGreaterThan 0
        @($stamped | Where-Object { $_.state -ne 'enabled' }).Count | Should -Be 0
        $calls = @($s.calls | Select-Object -Skip $n)
        @($calls | Where-Object { $_ -like 'plan tfvar TF_VAR_ca_enforced=true' }).Count | Should -Be 1
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_ca_enforced=true' }).Count | Should -Be 1
        # and the singleton is held at the enforced value (off), equal to current: no change, no allow_change (data enforced_value)
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_security_defaults_is_enabled=false' }).Count | Should -Be 1
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_security_defaults_current=false' }).Count | Should -Be 1
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_allow_change=*' }).Count | Should -Be 0
        @($calls | Where-Object { $_ -like 'terraform ca-policy *' }).Count | Should -Be 0
        @($calls | Where-Object { $_ -like 'PATCH /policies/identitySecurityDefaultsEnforcementPolicy*' }).Count | Should -Be 0
        $current = Get-Content (Join-Path $w.state 'current.json') -Raw | ConvertFrom-Json -AsHashtable
        $current.enforced | Should -BeTrue
        $current.ContainsKey('enforced_run_id') | Should -BeTrue
        # and the read-back after that apply still expects enabled: OK
        $r = Invoke-Stamp -Verb readback -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
    }
    It 'twin (the mutant that drops the persisted flag): a record without enforced refuses the apply by name and changes nothing' {
        $path = Join-Path $w.state 'current.json'
        $current = Get-Content $path -Raw | ConvertFrom-Json -AsHashtable
        $current.Remove('enforced'); $current.Remove('enforced_run_id'); $current.Remove('enforced_at')
        $current | ConvertTo-Json -Depth 8 | Set-Content $path -Encoding utf8
        $n = @((Read-FakeState).calls).Count
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'apply-would-revert-ca'
        $a.output | Should -Match 'stamped Conditional Access policies are not report-only'
        $s = Read-FakeState
        $s.singletons[$SdUrl].isEnabled | Should -BeFalse
        @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') -and $_.state -ne 'enabled' }).Count | Should -Be 0
        @($s.calls | Select-Object -Skip $n | Where-Object { $_ -like 'apply:*' -or $_ -like 'terraform *' }).Count | Should -Be 0
    }
    It 'twin (review C1, a): the record says enforced but the MFA policy was set back to report-only by hand: apply refuses by name before any terraform run and changes nothing' {
        $mfaName = "stamp: $((Get-StampData 'ca-templates').templates['mfa-all-users'].display_name)"
        Edit-FakeState { param($s) foreach ($p in $s.ca_policies) { if ($p.displayName -eq $mfaName) { $p.state = 'enabledForReportingButNotEnforced' } } }
        # D1: the plan now carries the variables apply passes, so the module's own C1 rule stops the PLAN here (before this change
        # the plan passed and only the apply refused). The plan fails naming C1 and writes no new plan record.
        $plansBefore = @(Get-ChildItem -LiteralPath (Join-Path $w.state 'plans') -Filter 'plan-*.json').Count
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 1 -Because $p.output
        $p.output | Should -Match 'the stamp says enforced \(ca_enforced\) and holds isEnabled off'
        @(Get-ChildItem -LiteralPath (Join-Path $w.state 'plans') -Filter 'plan-*.json').Count | Should -Be $plansBefore
        # The apply, on the plan made before the hand change, still refuses by name before any terraform run.
        $n = @((Read-FakeState).calls).Count
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'apply-would-reenable-ca-mfa'
        $a.output | Should -Match ([regex]::Escape("Conditional Access MFA policy '$mfaName' reads enabledForReportingButNotEnforced, not enabled"))
        $s = Read-FakeState
        # untouched: the hand-set policy is still report-only (NOT silently re-enabled), Security Defaults as it was, no terraform run
        @($s.ca_policies | Where-Object { $_.displayName -eq $mfaName } | ForEach-Object { $_.state }) | Should -Be @('enabledForReportingButNotEnforced')
        $s.singletons[$SdUrl].isEnabled | Should -BeFalse
        @($s.calls | Select-Object -Skip $n | Where-Object { $_ -like 'apply:*' -or $_ -like 'terraform *' -or $_ -like 'tfvar *' }).Count | Should -Be 0
    }
    It 'twin (review C1, fake Terraform): the module precondition refuses ca_enforced with Security Defaults held off while the MFA policy is report-only, and not without the flag' {
        # In-process on the fake: the rule in Terraform (modules/tenant-singletons), as modelled, reads the policy at plan time.
        $mfaName = "stamp: $((Get-StampData 'ca-templates').templates['mfa-all-users'].display_name)"
        Edit-FakeState { param($s) foreach ($p in $s.ca_policies) { if ($p.displayName -eq $mfaName) { $p.state = 'enabledForReportingButNotEnforced' } } }
        $c = New-FakeClients
        $stage = @([ordered]@{ name = 'singletons'; arguments = @('apply', '-target=module.tenant_singletons') })
        $e = { $c.terraform.Apply('run0', $stage, @{ TF_VAR_security_defaults_is_enabled = 'false'; TF_VAR_security_defaults_current = 'false'; TF_VAR_ca_enforced = 'true' }, @()) } | Should -Throw -PassThru
        $e.Exception.Message | Should -Match "reads state 'enabledForReportingButNotEnforced', not 'enabled' \(C1\)"
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeFalse
        # (b) the same tenant values without the flag (not enforced, Security Defaults off from before the stamp) are not refused
        $null = $c.terraform.Apply('run0', $stage, @{ TF_VAR_security_defaults_is_enabled = 'false'; TF_VAR_security_defaults_current = 'false'; TF_VAR_ca_enforced = 'false' }, @())
        # (c) with the policy enabled the flag passes
        Edit-FakeState { param($s) foreach ($p in $s.ca_policies) { if ($p.displayName -eq $mfaName) { $p.state = 'enabled' } } }
        $null = $c.terraform.Apply('run0', $stage, @{ TF_VAR_security_defaults_is_enabled = 'false'; TF_VAR_security_defaults_current = 'false'; TF_VAR_ca_enforced = 'true' }, @())
    }
    It 'twin: the fake Terraform models the dependency pull-in: a singletons-stage apply WITHOUT the flag would revert the policies' {
        # This is why every stage carries TF_VAR_ca_enforced (data/gates.json enforce.ca_state_owner). Proven on the fake, in-process.
        $c = New-FakeClients
        $null = $c.terraform.Apply('run0', @([ordered]@{ name = 'singletons'; arguments = @('apply', '-target=module.tenant_singletons') }), @{ TF_VAR_security_defaults_is_enabled = 'false'; TF_VAR_security_defaults_current = 'false' }, @())
        $s = Read-FakeState
        @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') -and $_.state -eq 'enabled' }).Count | Should -Be 0
        @($s.calls | Where-Object { $_ -like 'terraform ca-policy * state=enabledForReportingButNotEnforced' }).Count | Should -BeGreaterThan 0
    }
}

Describe 'review C1 (b): not enforced, Security Defaults off from before the stamp (an org running its own Conditional Access): apply passes' {
    BeforeAll {
        $script:w = New-TestWorld
        # The tenant had Security Defaults off before the stamp, and a prior record says so (W3: a value that differs from the
        # documented default is applied only with a record; the record is what undo restores).
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $def = (Get-StampData 'singletons').singletons.securityDefaults
        $c = New-FakeClients
        $null = Write-SingletonRecord -Storage $c.storage -Account 'ststampexample' -Container 'prior' -Def $def -Record (New-SingletonRecord -Def $def -Value $false -Source 'graph')
    }
    It 'plan then apply: exit 0, every stamped policy report-only, Security Defaults still off, no allow_change, the flag false (the C1 rule is not keyed on Security Defaults off alone)' {
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $n = @((Read-FakeState).calls).Count
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $s = Read-FakeState
        $s.singletons[$SdUrl].isEnabled | Should -BeFalse
        $stamped = @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') })
        $stamped.Count | Should -BeGreaterThan 0
        @($stamped | Where-Object { $_.state -ne 'enabledForReportingButNotEnforced' }).Count | Should -Be 0
        $calls = @($s.calls | Select-Object -Skip $n)
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_ca_enforced=false' }).Count | Should -Be 1
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_security_defaults_is_enabled=false' }).Count | Should -Be 1
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_security_defaults_current=false' }).Count | Should -Be 1
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_allow_change=*' }).Count | Should -Be 0
        $current = Get-Content (Join-Path $w.state 'current.json') -Raw | ConvertFrom-Json -AsHashtable
        $current.enforced | Should -BeFalse
        (Get-LatestReadback $w).refusal | Should -BeNullOrEmpty
    }
}

Describe 'J9: vm_device_ids is optional until enforce, then must equal the device id Graph holds for the VM (J8b owner review point 1, design 13)' {
    BeforeEach { $script:w = Initialize-StampedWorld }
    It 'twin: an empty vm_device_ids refuses enforce by name before any write (CA still report-only, Security Defaults still on)' {
        Set-TestValues -World $w -Changes @{ vm_device_ids = @() }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-vm-device-ids-empty'
        $s = Read-FakeState
        @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') -and $_.state -ne 'enabledForReportingButNotEnforced' }).Count | Should -Be 0
        $s.singletons[$SdUrl].isEnabled | Should -BeTrue
        @($s.calls | Where-Object { $_ -like 'tfvar TF_VAR_ca_enforced=true' }).Count | Should -Be 0
    }
    It 'twin: a values file without vm_device_ids refuses enforce the same way' {
        Set-TestValues -World $w -Changes @{ vm_device_ids = $null }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-vm-device-ids-empty'
    }
    It 'twin: a vm_device_ids that is not the device id Graph holds for the VM refuses naming both ids and the VM, before any write' {
        Set-TestValues -World $w -Changes @{ vm_device_ids = @('99999999-9999-9999-9999-999999999999') }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-vm-device-mismatch'
        $r.output | Should -Match '99999999-9999-9999-9999-999999999999'
        $r.output | Should -Match '55555555-5555-5555-5555-555555555555'
        $r.output | Should -Match ([regex]::Escape((Get-FakeVmName)))   # the fake VM carries the data name now (data/avd.json session_host.vm_name), not vm-stamp-01
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
    }
    It 'twin: a second id next to the right one is a mismatch too (the sets must be equal)' {
        Set-TestValues -World $w -Changes @{ vm_device_ids = @('55555555-5555-5555-5555-555555555555', '99999999-9999-9999-9999-999999999999') }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-vm-device-mismatch'
    }
    It 'twin: the VM registered no Entra device refuses by name' {
        Edit-FakeState { param($s) $s.devices = @() }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'enforce-vm-device-missing'
    }
    It 'a vm_device_ids equal to the device id Graph holds passes, in any letter case, and the read-back names it' {
        Set-TestValues -World $w -Changes @{ vm_device_ids = @('55555555-5555-5555-5555-555555555555'.ToUpperInvariant()) }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'values vm_device_ids equal the Entra device id'
        @((Read-FakeState).calls | Where-Object { $_ -like 'tfvar TF_VAR_ca_enforced=true' }).Count | Should -BeGreaterThan 0
    }
}

Describe 'J9: plan and apply with an empty vm_device_ids pass (the list is optional until enforce)' {
    It 'plan then apply with vm_device_ids [] : exit 0 both, every stamped policy report-only' {
        $w = New-TestWorld
        Set-TestValues -World $w -Changes @{ vm_device_ids = @() }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        @((Read-FakeState).ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') -and $_.state -ne 'enabledForReportingButNotEnforced' }).Count | Should -Be 0
    }
    It 'plan then apply with no vm_device_ids key at all: exit 0 both' {
        $w = New-TestWorld
        Set-TestValues -World $w -Changes @{ vm_device_ids = $null }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
    }
}

Describe 'enforce: a rule that is on but still leaves platforms out is no enforced rule' {
    BeforeAll { $script:w = Initialize-StampedWorld }
    It 'twin: the state is changed and the platforms are not: ca-enable-readback, and Security Defaults stays on' {
        Edit-FakeState { param($s) $s.ca_platforms_stay = $true }
        $r = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'ca-enable-readback'
        $r.output | Should -Match '1 of \d+ stamped policies are on but do not read back with the platforms in data'
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
    }
}

Describe 'a sign-in rule that somebody switched off by hand' {
    BeforeAll { $script:w = Initialize-StampedWorld }
    It 'the plan and the build say so, the build goes through, and the rule is in test mode again without phones and Macs' {
        $name = "stamp: $((Get-StampData 'ca-templates').templates.'compliant-device'.display_name)"
        Edit-FakeState { param($s) foreach ($p in $s.ca_policies) { if ($p.displayName -ceq $name) { $p.state = 'disabled'; $p.conditions.platforms = $null } } }
        $line = [regex]::Escape("switched off by hand: '$name'. A build puts it back into test mode")
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $p.output | Should -Match $line
        $record = Get-ChildItem -LiteralPath (Join-Path $w.state 'plans') -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc | Select-Object -Last 1
        @((Get-Content -LiteralPath $record.FullName -Raw | ConvertFrom-Json).notes)[0] | Should -Match $line -Because 'the page shows the notes with the plan'
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $a.output | Should -Match $line
        $rule = @((Read-FakeState).ca_policies | Where-Object { $_.displayName -ceq $name })[0]
        $rule.state | Should -Be 'enabledForReportingButNotEnforced'
        @($rule.conditions.platforms.excludePlatforms | Sort-Object) | Should -Be @('android', 'iOS', 'macOS')
    }
    It 'twin: beside it one rule is on: refused as before, and only that one is named as the reason' {
        Edit-FakeState { param($s) $mine = @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') }); $mine[0].state = 'disabled'; $mine[1].state = 'enabled' }
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'apply-would-revert-ca'
        $r.output | Should -Match '1 stamped Conditional Access policy is not report-only'
    }
}
