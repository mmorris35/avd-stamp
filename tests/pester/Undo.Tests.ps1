# J7 checks 4, 4b, 5, 6 and 8: undo ordering, the protection print and phrase, verify-clean polling, the run bundle.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:SdUrl = '/policies/identitySecurityDefaultsEnforcementPolicy'
    $script:Phrases = (Get-StampData 'confirmations').phrases
    $script:ApplyTyped = @($Typed.apply)
    $script:UndoTyped = @([string] $script:Phrases.undo)
    $script:EnforceTyped = @([string] $script:Phrases.enforce)
    function Initialize-EnforcedWorld {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $script:ApplyTyped).exit | Should -Be 0
        $e = Invoke-Stamp -Verb enforce -Values $w.values -Typed $script:EnforceTyped
        $e.exit | Should -Be 0 -Because $e.output
        return $w
    }
    function Get-CallIndex { param([string[]] $Calls, [string] $Like) $i = @(0..([math]::Max($Calls.Count - 1, 0)) | Where-Object { $Calls.Count -gt 0 -and $Calls[$_] -like $Like }); if ($i.Count -gt 0) { $i[0] } else { -1 } }
}

Describe 'a policy of another tool whose name only starts like the stamp''s (first live apply)' {
    It 'the whole cycle passes beside it, enabled, in each kind, and never counts, changes or removes it' {
        $w = New-TestWorld
        Edit-FakeState { param($s)
            $s.ca_policies = @($s.ca_policies) + @(@{ id = 'ffffffff-0000-0000-0000-000000000003'; displayName = 'stamp: another tool'; state = 'enabled'; conditions = @{ users = @{ excludeGroups = @() } } })
            $s.compliance_policies = @($s.compliance_policies) + @(@{ id = 'ffffffff-0000-0000-0000-000000000004'; displayName = 'stamp: another tool'; assignments = @(@{ target = @{ groupId = 'keep' } }) })
            $s.configuration_policies = @($s.configuration_policies) + @(@{ id = 'ffffffff-0000-0000-0000-000000000005'; name = 'stamp: another tool'; settings = @(); assignments = @(@{ target = @{ groupId = 'keep' } }) }) }
        $typed = @{ plan = @(); apply = @($ApplyTyped); readback = @(); undo = @($UndoTyped); 'verify-clean' = @() }
        foreach ($verb in 'plan', 'apply', 'readback', 'undo', 'verify-clean') {
            $r = Invoke-Stamp -Verb $verb -Values $w.values -Typed $typed[$verb]
            $r.exit | Should -Be 0 -Because "$verb`: $($r.output)"
            (Get-LatestReadback $w).objects.id | Should -Not -Contain 'ffffffff-0000-0000-0000-000000000003'
        }
        $s = Read-FakeState
        @($s.ca_policies | ForEach-Object { "$($_.id) $($_.state)" }) | Should -Be @('ffffffff-0000-0000-0000-000000000003 enabled')
        @($s.compliance_policies)[0].assignments[0].target.groupId | Should -Be 'keep'
        @($s.configuration_policies)[0].assignments[0].target.groupId | Should -Be 'keep'
        @($s.calls | Where-Object { $_ -match 'ffffffff-0000-0000-0000-00000000000[345]' }).Count | Should -Be 0
    }
    It 'no lib file decides ownership by a prefix: every StartsWith on a policy name is gone' {
        foreach ($f in Get-ChildItem (Join-Path (Get-RepoRoot) 'lib') -Recurse -Filter '*.ps1') {
            (Get-Content -LiteralPath $f.FullName -Raw) | Should -Not -Match "(displayName|'name')[^\r\n]{0,12}\)\.StartsWith\(" -Because $f.Name
        }
    }
}

Describe 'undo after enforce: the reverse order (check 4, end-to-end)' {
    BeforeAll { $script:w = Initialize-EnforcedWorld; $script:before = @((Read-FakeState).calls).Count }
    It 'undo passes, and the calls run CA report-only (through Terraform) -> SD restore -> Intune unassign -> destroy (identity stage, then all)' {
        $r = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $r.exit | Should -Be 0 -Because $r.output
        $calls = @((Read-FakeState).calls | Select-Object -Skip $before)
        # Review B1: the revert is a terraform apply of the CA stage with the flag off; no Graph PATCH of a policy anywhere.
        @($calls | Where-Object { $_ -like 'PATCH identity/conditionalAccess/policies/*' }).Count | Should -Be 0
        @($calls | Where-Object { $_ -like 'tfvar TF_VAR_ca_enforced=false' }).Count | Should -Be 1
        $ca = Get-CallIndex -Calls $calls -Like 'terraform ca-policy * state=enabledForReportingButNotEnforced'
        $sd = Get-CallIndex -Calls $calls -Like "PATCH $SdUrl isEnabled=True"
        $un = Get-CallIndex -Calls $calls -Like 'POST deviceManagement/*/assign 0'
        $d1 = Get-CallIndex -Calls $calls -Like 'terraform destroy identity: *-target=module.tenant_singletons*'
        $d2 = Get-CallIndex -Calls $calls -Like 'terraform destroy all: destroy -input=false -auto-approve'
        $ca | Should -BeGreaterOrEqual 0
        $ca | Should -BeLessThan $sd
        $sd | Should -BeLessThan $un
        $un | Should -BeLessThan $d1
        $d1 | Should -BeLessThan $d2
        $s = Read-FakeState
        $s.singletons[$SdUrl].isEnabled | Should -BeTrue
        @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') }).Count | Should -Be 0
        @($s.azure_resources).Count | Should -Be 0
        # break-glass never touched: the group and both members are still there, and no call named them
        @($s.groups | Where-Object { $_.displayName -eq 'Emergency Access' })[0].members.Count | Should -Be 2
        @($calls | Where-Object { $_ -like '*66666666-6666-6666-6666-66666666666*' -and $_ -notlike 'GET auditLogs/signIns*' }).Count | Should -Be 0
    }
    It 'the read-back holds the protection print after undo (check 6) and the restored singleton' {
        $rb = Get-LatestReadback $w
        $rb.protection.security_defaults_enabled | Should -BeTrue
        $rb.protection.mfa_remains | Should -BeTrue
        $rb.protection.breakglass_members | Should -Be 2
        @($rb.objects | Where-Object { $_.id -eq 'securityDefaults' -and $_.state -eq 'restored' }).Count | Should -Be 1
    }
    It 'verify-clean then exits 0, naming the break-glass objects as kept' {
        $r = Invoke-Stamp -Verb verify-clean -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'kept on purpose \(never touched\): break-glass group and accounts, 3 object\(s\)'
        $rb = Get-LatestReadback $w
        $rb.counts.breakglass_kept | Should -Be 3
        $rb.counts.objects_left | Should -Be 0
        @($rb.objects | Where-Object { $_.state -eq 'kept' -and $_.type -like 'breakglass-*' }).Count | Should -Be 3
        @($rb.objects | Where-Object { $_.state -eq 'kept' }).Count | Should -Be 9 -Because 'the stamp-admin and device groups, the state resource group and account, and the stamp''s own (empty) resource group are kept too; and (C3) the deleted VM''s Entra device, named as a leftover'
        @($rb.objects | Where-Object { $_.state -eq 'kept' -and $_.type -ne 'leftover-device' }).Count | Should -Be 8
    }
}

Describe 'undo twins (end-to-end)' {
    BeforeEach { $script:w = Initialize-EnforcedWorld }
    It 'twin: a missing singleton record refuses BEFORE anything changes: CA still enabled, SD still off, nothing destroyed' {
        Edit-FakeState { param($s) $s.storage['ststampexample'].blobs = [ordered]@{} }
        $n = @((Read-FakeState).calls).Count
        $r = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'prior-record-missing'
        $calls = @((Read-FakeState).calls | Select-Object -Skip $n)
        @($calls | Where-Object { $_ -like 'PATCH *' -or $_ -like 'POST *' -or $_ -eq 'destroy' }).Count | Should -Be 0
        $s = Read-FakeState
        $s.singletons[$SdUrl].isEnabled | Should -BeFalse
        @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith('stamp: ') -and $_.state -eq 'enabled' }).Count | Should -BeGreaterThan 0
    }
    It 'an Intune policy whose settings differ from data does not stop undo; it only has to be unassigned' {
        Edit-FakeState { param($s) $s.compliance_policies[0].bitLockerEnabled = 'half-made'; $s.configuration_policies[0].settings = @() }
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $u.exit | Should -Be 0 -Because $u.output
        (Get-LatestReadback $w).counts.intune_policies_assigned | Should -Be 0
        (Invoke-Stamp -Verb verify-clean -Values $w.values).exit | Should -Be 0
    }
    It 'twin: an Intune policy that stays assigned refuses by name, and nothing is destroyed' {
        Edit-FakeState { param($s) $s.assign_ignored = $true }
        $n = @((Read-FakeState).calls).Count
        (Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'intune-unassign-readback'
        @((Read-FakeState).calls | Select-Object -Skip $n | Where-Object { $_ -eq 'destroy' }).Count | Should -Be 0
    }
    It 'the rules go back to report-only before Security Defaults is restored' {
        $n = @((Read-FakeState).calls).Count
        (Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped).exit | Should -Be 0
        $calls = @((Read-FakeState).calls | Select-Object -Skip $n)
        $lastCa = @(0..($calls.Count - 1) | Where-Object { $calls[$_] -like 'terraform ca-policy *' })[-1]
        $sd = Get-CallIndex -Calls $calls -Like "PATCH $SdUrl isEnabled=True"
        $lastCa | Should -BeLessThan $sd
    }
    It 'twin: rules that do not read back report-only refuse by name; Security Defaults stays, nothing is destroyed, and the record still says enforced' {
        Edit-FakeState { param($s) $s.ca_state_stays = $true }
        $n = @((Read-FakeState).calls).Count
        $r = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $r.exit | Should -Be 2 -Because $r.output
        (Get-LatestReadback $w).refusal | Should -Be 'ca-report-only-readback'
        @((Read-FakeState).calls | Select-Object -Skip $n | Where-Object { $_ -eq 'destroy' -or $_ -like "PATCH $SdUrl*" }).Count | Should -Be 0
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeFalse
        (Get-Content -LiteralPath (Join-Path $w.state 'current.json') -Raw | ConvertFrom-Json).enforced | Should -BeTrue
    }
}

Describe 'an apply that fails part way can be undone or finished (end-to-end)' {
    BeforeEach {
        $script:w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.apply_fails_after = 'ca' }
        $script:failed = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $script:record = Join-Path $w.state 'current.json'
    }
    It 'the first apply fails after its first stage: refused by name, the policies exist, and the record says applying' {
        $failed.exit | Should -Be 2
        $failed.output | Should -Match 'apply stopped part way.*stamp undo'
        (Get-LatestReadback $w).refusal | Should -Be 'terraform-failed'
        @((Read-FakeState).stamp_objects).Count | Should -BeGreaterThan 0
        (Get-Content -LiteralPath $record -Raw | ConvertFrom-Json).state | Should -Be 'applying'
    }
    It 'undo then passes while every terraform apply still fails, and verify-clean finds nothing left' {
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $u.exit | Should -Be 0 -Because $u.output
        Test-Path -LiteralPath $record | Should -BeFalse
        $v = Invoke-Stamp -Verb verify-clean -Values $w.values
        $v.exit | Should -Be 0 -Because $v.output
        (Get-LatestReadback $w).counts.objects_left | Should -Be 0
    }
    It 'an apply that fails before it makes anything leaves the same record, and undo and verify-clean pass' {
        $script:w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.apply_fails_after = 'none' }
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 2
        @((Read-FakeState).stamp_objects).Count | Should -Be 0
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped; $u.exit | Should -Be 0 -Because $u.output
        (Invoke-Stamp -Verb verify-clean -Values $w.values).exit | Should -Be 0
    }
    It 'or, the cause fixed, plan and apply finish it: the stamp''s own objects are not a name conflict, and the record says applied' {
        Edit-FakeState { param($s) $s.apply_fails_after = '' }
        $p = Invoke-Stamp -Verb plan -Values $w.values; $p.exit | Should -Be 0 -Because $p.output
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped; $a.exit | Should -Be 0 -Because $a.output
        (Get-Content -LiteralPath $record -Raw | ConvertFrom-Json).state | Should -Be 'applied'
    }
    It 'twin: enforce refuses by name while the apply is unfinished' {
        (Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'apply-incomplete'
    }
    It 'undo that can''t turn the sign-in rules back says what protects the tenant right now, and removes nothing' {
        $script:w = Initialize-EnforcedWorld
        Edit-FakeState { param($s) $s.apply_fails_after = 'none' }
        $before = @((Read-FakeState).stamp_objects).Count
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $u.exit | Should -Be 2
        $n = @((Get-StampData 'ca-templates').templates.Keys | Where-Object { $_ -cne 'terms-of-use' }).Count
        $u.output | Should -Match "undo stopped before it removed anything\. Still in place now: $n of $n sign-in rules are on, and Security Defaults \(.+\) is off"
        @((Read-FakeState).stamp_objects).Count | Should -Be $before
    }
    It 'twin: a failed re-apply after enforce keeps the enforced flag in the record' {
        $script:w = Initialize-EnforcedWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.apply_fails_after = 'ca' }
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 2
        $r = Get-Content -LiteralPath (Join-Path $w.state 'current.json') -Raw | ConvertFrom-Json
        $r.state | Should -Be 'applying'; $r.enforced | Should -BeTrue
    }
}

Describe 'the protection print and the no-MFA phrase (check 4b and 6)' {
    It 'twin: the phrase is asked when neither CA MFA outside the stamp nor Security Defaults would remain, and nothing is destroyed without it' {
        $w = New-TestWorld
        # A tenant recorded with Security Defaults OFF (documented default differs, so seed the record by a first apply with SD off).
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        # apply refuses (differs from the documented default with no record): write the record the way an SD-off tenant would have it
        $c = New-FakeClients
        $def = (Get-StampData 'singletons').singletons.securityDefaults
        $rec = New-SingletonRecord -Def $def -Value $false -Source 'graph'
        Write-SingletonRecord -Storage $c.storage -Account 'ststampexample' -Container 'prior' -Def $def -Record $rec | Out-Null
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        $n = @((Read-FakeState).calls).Count
        $bad = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped   # types the undo phrase where the no-MFA phrase is asked
        $bad.exit | Should -Be 2
        $bad.output | Should -Match 'NO MFA WOULD REMAIN'
        $bad.output | Should -Match 'the extra phrase is required'
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-phrase-mismatch'
        @((Read-FakeState).calls | Select-Object -Skip $n | Where-Object { $_ -eq 'destroy' }).Count | Should -Be 0
        (Get-LatestReadback $w).protection.mfa_remains | Should -BeFalse
        $ok = Invoke-Stamp -Verb undo -Values $w.values -Typed @([string] $Phrases.undo_leaves_no_mfa, [string] $Phrases.undo)
        $ok.exit | Should -Be 0 -Because $ok.output
        @((Read-FakeState).calls | Where-Object { $_ -eq 'destroy' }).Count | Should -Be 1
    }
    It 'twin: the phrase is NOT asked when Security Defaults would be restored on (the record says true)' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        $r = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'what protection remains after this undo: Security Defaults ON \(restored from the record\)'
        $r.output | Should -Not -Match 'the extra phrase is required'
        $r.output | Should -Match 'what protection remains after undo: Security Defaults ON \(read back\)'
        $r.output | Should -Not -Match 'for EVERYBODY' -Because 'nothing changes for the other people in the tenant'
    }
    It 'Security Defaults was changed since the first build: undo says before its question that it sets it back for everybody' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $r = Invoke-Stamp -Verb undo -Values $w.values -Typed @('no')
        $r.exit | Should -Be 2
        $r.output | Should -Match 'is off now and was on before the stamp\. This undo sets it back to on, for EVERYBODY in this tenant\. Everybody then has to set up MFA'
        (Read-FakeState).singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled | Should -BeFalse -Because 'the question was not answered with the phrase'
    }
    It 'Security Defaults can''t be read: undo refuses by name before its question, and nothing is changed' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        Edit-FakeState { param($s) $s.singleton_read_throws = $true }
        $n = @((Read-FakeState).calls).Count
        $r = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $r.exit | Should -Be 2 -Because $r.output
        (Get-LatestReadback $w).refusal | Should -Be 'security-defaults-unread'
        @(@((Read-FakeState).calls) | Select-Object -Skip $n | Where-Object { $_ -match '^(terraform|destroy|PATCH|POST)' }).Count | Should -Be 0
    }
    It 'the phrase is NOT asked when an enabled MFA policy outside the stamp remains, even with Security Defaults off' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false; $s.ca_policies = @(@{ id = 'ffffffff-0000-0000-0000-000000000009'; displayName = 'Someone else: MFA'; state = 'enabled'; conditions = @{ users = @{ excludeGroups = @() } }; grantControls = @{ builtInControls = @('mfa') } }) }
        $c = New-FakeClients
        $def = (Get-StampData 'singletons').singletons.securityDefaults
        Write-SingletonRecord -Storage $c.storage -Account 'ststampexample' -Container 'prior' -Def $def -Record (New-SingletonRecord -Def $def -Value $false -Source 'graph') | Out-Null
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        $r = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'Conditional Access MFA policies outside the stamp, enabled: 1'
        (Get-LatestReadback $w).protection.ca_mfa_outside_stamp | Should -Be 1
    }
    It 'the protection print is read, never guessed: the fake values flow into the read-back object' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        $c = New-FakeClients
        $rb = New-Readback -Verb undo -RunId 'abcdef012345' -Clients fake
        $p = Get-ProtectionRemaining -Graph $c.graph -Storage $c.storage -Account 'ststampexample' -Readback $rb
        $p.security_defaults_enabled | Should -BeTrue
        $p.breakglass_members | Should -Be 2
        $rb.protection.mfa_remains | Should -BeTrue
    }
}

Describe 'verify-clean (check 5)' {
    BeforeEach { $script:w = New-TestWorld }
    It 'polls an eventually consistent listing to a pass without waiting on the wall clock (the fake clock advances)' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        Edit-FakeState { param($s) $s.listing_lag_polls = 3 }
        (Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped).exit | Should -Be 0
        $r = Invoke-Stamp -Verb verify-clean -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'still listed \(poll 1'
        $r.output | Should -Match '0 stamp objects left after 4 poll\(s\)'
        @((Read-FakeState).calls | Where-Object { $_ -like 'sleep *' }).Count | Should -Be 3
    }
    It 'twin: objects that never go away refuse at the data cap, naming the counts and polls' {
        $rules = (Get-StampData 'gates').verify_clean
        Edit-FakeState { param($s) $s.stamp_objects = @(@{ id = '22222222-2222-3333-4444-555555555555'; type = 'conditionalAccessPolicy' }) }
        $r = Invoke-Stamp -Verb verify-clean -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'objects-left'
        $expectedPolls = [int][math]::Ceiling(($rules.wait_minutes * 60) / $rules.poll_seconds) + 1
        $r.output | Should -Match "1 stamp Graph object\(s\) and 0 tagged Azure resource\(s\) still exist after $expectedPolls poll\(s\)"
    }
    It 'twin: a tagged Azure resource left behind is counted and refused' {
        Edit-FakeState { param($s) $s.azure_resources = @(@{ id = '/subscriptions/x/resourceGroups/rg-stamp-example/providers/Microsoft.Compute/virtualMachines/vm-left'; type = 'Microsoft.Compute/virtualMachines'; resourceGroup = 'rg-stamp-example'; tags = @{ stamp = 'true' } }) }
        $r = Invoke-Stamp -Verb verify-clean -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).counts.azure_resources | Should -Be 1
        @((Get-LatestReadback $w).objects | Where-Object { $_.id -eq 'vm-left' -and $_.state -eq 'left' }).Count | Should -Be 1
    }
    It 'twin: a listing error is an error (exit 1), never read as "nothing left"' {
        Edit-FakeState { param($s) $s.list_stamp_objects_throws = $true }
        $r = Invoke-Stamp -Verb verify-clean -Values $w.values
        $r.exit | Should -Be 1
        $r.output | Should -Match 'listing failed'
        (Get-LatestReadback $w).result | Should -Be 'failed'
    }
    It 'twin: an ARM listing error is an error too' {
        Edit-FakeState { param($s) $s.list_resources_throws = $true }
        (Invoke-Stamp -Verb verify-clean -Values $w.values).exit | Should -Be 1
    }
}

Describe 'the run bundle (check 8)' {
    BeforeEach { $script:w = New-TestWorld }
    It 'every run writes <state_dir>/bundles/<run_id>/ with the log and the read-back JSON, and the bundle holds no secret' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $rb = Get-LatestReadback $w
        $dir = Join-Path $w.state 'bundles' $rb.run_id
        Test-Path (Join-Path $dir 'log.txt') | Should -BeTrue
        Test-Path (Join-Path $dir "readback-plan-$($rb.run_id).json") | Should -BeTrue
        (Get-Content (Join-Path $dir 'log.txt') -Raw) | Should -Match 'licences:'
        Test-RunBundle -Dir $dir | Should -Be 0
    }
    It 'a refused run writes a bundle too (the refusal is in the read-back, counts only)' {
        Edit-FakeState { param($s) $s.subscribed_skus = @() }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 2
        $rb = Get-LatestReadback $w
        $rb.refusal | Should -Be 'licence-none'
        Test-Path (Join-Path $w.state 'bundles' $rb.run_id 'log.txt') | Should -BeTrue
    }
    It 'twin: a bundle holding a password, a bearer-token line, a JWT or a PEM is caught by the data patterns' {
        $dir = Join-Path $w.root 'bundle-twin'
        New-Item -ItemType Directory -Path $dir | Out-Null
        # Built, not written: the tree's own secret scan (Hygiene.Tests) must not match this file.
        Set-Content (Join-Path $dir 'log.txt') -Value @('sign-in name x password Abc', ('Authorization: Bea' + 'rer abc'), 'eyJhbGciOiJQUzI1NiJ9.eyJzdWIiOiJ4In0.sig', ('-----BEGIN PRIV' + 'ATE KEY-----'))
        Test-RunBundle -Dir $dir | Should -Be 5   # the JWT line matches the eyJ pattern twice (header and payload segments)
        $e = { Start-StampLogCapture; Write-StampLog 'the password is here'; Write-RunBundle -StateDir $w.state -RunId 'ffffffffffff' } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'bundle-secret'
        # The bundle is kept now, without the matching line (it was deleted before: a stopped run lost its log).
        $kept = Join-Path $w.state 'bundles' 'ffffffffffff'
        Get-Content (Join-Path $kept 'log.txt') -Raw | Should -Be "(left out of this bundle: secret-word)`n"
        Test-RunBundle -Dir $kept | Should -Be 0
    }
    It 'a break-glass -Create run''s bundle holds the one-time password nowhere (the display is the console, not the log)' {
        $saved = $env:STAMP_FAKE_CONSOLE
        try {
            $env:STAMP_FAKE_CONSOLE = '1'
            Edit-FakeState { param($s) foreach ($g in $s.groups) { if ($g.displayName -eq 'Emergency Access') { $g.members = @($g.members[0]) } } }
            $r = Invoke-Stamp -Verb breakglass -Values $w.values -ExtraArgs @('-Create')
            $r.exit | Should -Be 0 -Because $r.output
            $r.output | Should -Match 'shown once'   # the console display, outside the bundle
            $rb = Get-LatestReadback $w
            Test-RunBundle -Dir (Join-Path $w.state 'bundles' $rb.run_id) | Should -Be 0
        } finally { $env:STAMP_FAKE_CONSOLE = $saved }
    }
}
