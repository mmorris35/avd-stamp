# J6 check 5 (the record, restore-before-destroy and its twins) and check 7 (the singleton and Intune read-back), offline
# against the fake Graph and the fake state storage account.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:SdUrl = '/policies/identitySecurityDefaultsEnforcementPolicy'
    $script:Data = Get-StampData 'singletons'
    $script:Def = $script:Data.singletons.securityDefaults
    $script:Account = 'ststampexample'
    $script:Container = [string] $script:Data.record.container
    $script:ApplyTyped = @($script:Typed.apply)
    $script:UndoTyped = @((Get-StampData 'confirmations').phrases.undo)
    function Get-BlobJson { (Read-FakeState).storage[$script:Account].blobs["$script:Container/securityDefaults.json"] }
    function Save-BlobJson { param([string] $Json) $s = Read-FakeState; $s.storage[$script:Account].blobs["$script:Container/securityDefaults.json"] = $Json; Save-FakeState $s }
    function New-CompliancePolicyRow {
        # A Graph-shaped windows10CompliancePolicy row equal to data, unassigned.
        $d = Get-StampData 'intune'
        $row = [ordered]@{ id = 'aaaaaaaa-1111-1111-1111-111111111111'; '@odata.type' = $d.graph.compliance.odata_type; displayName = "stamp: $($d.compliance.display_name)"; assignments = @() }
        foreach ($k in $d.compliance.settings.Keys) { $row[$k] = $d.compliance.settings[$k].default }
        return $row
    }
    function New-CatalogPolicyRows {
        $d = Get-StampData 'intune'
        $rows = @(); $n = 0
        foreach ($k in ($d.settings_catalog.policies.Keys | Sort-Object)) {
            $p = $d.settings_catalog.policies[$k]; $n++
            $settings = @(foreach ($s in $p.settings) {
                    $inst = [ordered]@{ settingDefinitionId = $s.setting_definition_id }
                    if ($s.kind -eq 'choice') { $inst.choiceSettingValue = @{ value = $s.value } } else { $inst.simpleSettingValue = @{ value = $s.value } }
                    [ordered]@{ settingInstance = $inst }
                })
            $rows += , ([ordered]@{ id = "bbbbbbbb-2222-2222-2222-22222222222$n"; name = "stamp: $($p.name)"; settings = $settings; assignments = @() })
        }
        return $rows
    }
}

Describe 'the prior record: write-once in the state storage account, sha-checked (unit)' {
    BeforeEach { $script:w = New-TestWorld; $script:c = New-FakeClients; $script:rb = New-Readback -Verb apply -RunId 'abcdef012345' -Clients fake }
    It 'a fresh tenant at the documented default gets a record with the current value, the read time and a matching sha' {
        $held = Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb
        $held.current | Should -BeTrue
        $held.prior | Should -BeTrue
        $json = Get-BlobJson
        $json | Should -Not -BeNullOrEmpty
        $rec = $json | ConvertFrom-Json -AsHashtable
        $rec.object_id | Should -Be 'securityDefaults'
        $rec.property | Should -Be 'isEnabled'
        $rec.prior_value | Should -BeTrue
        $rec.read_at | Should -Not -BeNullOrEmpty
        ([string] (ConvertTo-SingletonCanonicalValue -Value $rec.read_at)) | Should -Match '^\d{4}-\d{2}-\d{2}T.*Z$'
        $rec.content_sha256 | Should -Match '^[0-9a-f]{64}$'
        (Get-SingletonRecordSha -Record $rec) | Should -Be $rec.content_sha256
        $rb.counts.prior_records_written | Should -Be 1
        @($rb.objects)[0].state | Should -Be 'recorded'
    }
    It 'a second run finds the record, verifies it and writes nothing (one PUT in the fake calls)' {
        Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb | Out-Null
        $rb2 = New-Readback -Verb apply -RunId 'abcdef012346' -Clients fake
        $held = Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb2
        $held.prior | Should -BeTrue
        $rb2.counts.prior_records_written | Should -Be 0
        $rb2.counts.prior_records_verified | Should -Be 1
        @((Read-FakeState).calls | Where-Object { $_ -like 'PUT blob *' }).Count | Should -Be 1
    }
    It 'twin: a current value that differs from the documented default with no record is refused by name' {
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $e = { Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'singleton-differs-no-record'
        Get-BlobJson | Should -BeNullOrEmpty
    }
    It 'a first apply records a value already off once the operator types that it was so before the stamp; the record says it was confirmed' {
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $held = Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb -FirstApply -Reader { (Get-StampData 'confirmations').phrases.record_setting_as_found }
        $held.prior | Should -BeFalse
        $held.record.source | Should -BeExactly (Get-StampData 'singletons').record.source_confirmed
        @((Read-FakeState).calls | Where-Object { $_ -like 'PATCH *' }).Count | Should -Be 0
    }
    It 'twin: the wrong phrase, or none, records nothing' -ForEach @('yes', '') {
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $typed = $_
        { Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb -FirstApply -Reader { $typed }.GetNewClosure() } | Should -Throw
        Get-BlobJson | Should -BeNullOrEmpty
    }
    It 'the cycle asks ahead for what apply and undo will ask: nothing with Security Defaults on; the record phrase when off; the no-MFA phrase too when no other MFA policy is enabled' {
        $on = Get-CycleExtraPhrases -Graph $c.graph
        @($on.apply).Count + @($on.undo).Count | Should -Be 0
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $off = Get-CycleExtraPhrases -Graph $c.graph
        @($off.apply) | Should -Be @('record_setting_as_found')
        @($off.undo) | Should -Be @('undo_leaves_no_mfa')
        Edit-FakeState { param($s) $s.ca_policies = @(@{ id = 'ffffffff-0000-0000-0000-000000000009'; displayName = 'Someone else: MFA'; state = 'enabled'; conditions = @{ users = @{ excludeGroups = @() } }; grantControls = @{ builtInControls = @('mfa') } }) }
        $own = Get-CycleExtraPhrases -Graph $c.graph
        @($own.apply) | Should -Be @('record_setting_as_found')
        @($own.undo).Count | Should -Be 0
    }
    It 'twin: a record that cannot be written refuses by name, before any change' {
        Edit-FakeState { param($s) $s.put_blob_throws = $true }
        $e = { Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'singleton-record-unwritable'
    }
    It 'twin: a record whose sha does not match its content is refused by name' {
        Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb | Out-Null
        $rec = (Get-BlobJson) | ConvertFrom-Json -AsHashtable
        $rec.prior_value = $false   # tampered: the sha no longer covers the content
        Save-BlobJson ($rec | ConvertTo-Json)
        $e = { Read-SingletonRecord -Storage $c.storage -Account $Account -Container $Container -Def $Def } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'singleton-record-sha-mismatch'
        ({ Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb } | Should -Throw -PassThru).Exception.Reason | Should -Be 'singleton-record-sha-mismatch'
    }
    It 'twin: a record with no sha at all is refused' {
        Save-BlobJson ('{"object_id":"securityDefaults","graph_url":"/policies/identitySecurityDefaultsEnforcementPolicy","property":"isEnabled","prior_value":true,"read_at":"2026-01-01T00:00:00Z","source":"graph"}')
        ({ Read-SingletonRecord -Storage $c.storage -Account $Account -Container $Container -Def $Def } | Should -Throw -PassThru).Exception.Reason | Should -Be 'singleton-record-sha-mismatch'
    }
    It 'property: 200 records with random values and times round-trip their sha; 200 single-field edits break it' {
        $rng = [System.Random]::new(20261221)
        $ok = 0; $broken = 0
        for ($i = 0; $i -lt 200; $i++) {
            $value = ($rng.Next(2) -eq 0)
            $rec = New-SingletonRecord -Def $Def -Value $value -Source 'graph'
            $back = ($rec | ConvertTo-Json) | ConvertFrom-Json -AsHashtable
            if ((Get-SingletonRecordSha -Record $back) -eq $back.content_sha256) { $ok++ }
            $field = @('prior_value', 'read_at', 'object_id', 'property', 'source', 'graph_url')[$rng.Next(6)]
            $back[$field] = if ($field -eq 'prior_value') { -not $value } else { "$($back[$field])x" }
            if ((Get-SingletonRecordSha -Record $back) -ne $back.content_sha256) { $broken++ }
        }
        $ok | Should -Be 200
        $broken | Should -Be 200
    }
    It 'the Terraform variables hold the recorded value as both current and held (J6 never changes it)' {
        $held = Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb
        $vars = Get-SingletonTerraformVariables -Def $Def -Held $held
        $vars['TF_VAR_security_defaults_is_enabled'] | Should -Be 'true'
        $vars['TF_VAR_security_defaults_current'] | Should -Be 'true'
    }
}

Describe 'restore-before-destroy (unit)' {
    BeforeEach { $script:w = New-TestWorld; $script:c = New-FakeClients; $script:rb = New-Readback -Verb undo -RunId 'abcdef012345' -Clients fake }
    It 'restores the recorded value through PATCH and reads it back' {
        Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback (New-Readback -Verb apply -RunId 'abcdef012340' -Clients fake) | Out-Null
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }   # as enforce (J7) would leave it
        Restore-Singleton -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
        @((Read-FakeState).calls | Where-Object { $_ -like "PATCH $SdUrl isEnabled=True" }).Count | Should -Be 1
        @($rb.objects)[0].state | Should -Be 'restored'
        $rb.counts.prior_records_verified | Should -Be 1
    }
    It 'a value that already equals the record is not written (Graph refuses isEnabled=true while any Conditional Access policy exists)' {
        Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback (New-Readback -Verb apply -RunId 'abcdef012340' -Clients fake) | Out-Null
        Restore-Singleton -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb
        @((Read-FakeState).calls | Where-Object { $_ -like 'PATCH *' }).Count | Should -Be 0
        @($rb.objects)[0].state | Should -Be 'restored'
        $rb.counts.prior_records_verified | Should -Be 1
    }
    It 'twin: undo refuses a singleton with no record, by name' {
        $e = { Restore-Singleton -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'prior-record-missing'
        @((Read-FakeState).calls | Where-Object { $_ -like 'PATCH *' }).Count | Should -Be 0
    }
    It 'twin: a restore whose read-back differs is refused by name' {
        Assert-SingletonRecorded -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback (New-Readback -Verb apply -RunId 'abcdef012340' -Clients fake) | Out-Null
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false; $s.update_singleton_ignored = $true }
        ({ Restore-Singleton -Graph $c.graph -Storage $c.storage -Account $Account -Def $Def -Readback $rb } | Should -Throw -PassThru).Exception.Reason | Should -Be 'singleton-restore-mismatch'
    }
}

Describe 'apply, re-apply, undo through the wrapper (end-to-end, fake clients)' {
    BeforeAll { $script:w = New-TestWorld }
    It 'plan then apply writes the record to the state storage account and passes equal TF_VAR values' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        $rb.counts.prior_records_written | Should -Be 1
        @($rb.objects | Where-Object { $_.type -eq 'singleton' })[0].state | Should -Be 'recorded'
        Get-BlobJson | Should -Not -BeNullOrEmpty
        $calls = @((Read-FakeState).calls)
        $calls | Should -Contain 'tfvar TF_VAR_security_defaults_is_enabled=true'
        $calls | Should -Contain 'tfvar TF_VAR_security_defaults_current=true'
        # J6 never changes the value: no PATCH at apply.
        @($calls | Where-Object { $_ -like 'PATCH *' }).Count | Should -Be 0
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
        # The record lives in the storage account, not under prior_records_dir.
        @(Get-ChildItem -Path $w.prior -Filter '*.json' -ErrorAction SilentlyContinue).Count | Should -Be 0
    }
    It 'readback reports the singleton OK (record present) and the current value in the log' {
        $r = Invoke-Stamp -Verb readback -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        @($rb.objects | Where-Object { $_.type -eq 'singleton' -and $_.state -eq 'OK' }).Count | Should -Be 1
        $r.output | Should -Match 'singleton securityDefaults: isEnabled=True; prior record present'
    }
    It 're-apply leaves the record alone (verified, not rewritten)' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        $rb.counts.prior_records_written | Should -Be 0
        $rb.counts.prior_records_verified | Should -Be 1
        @((Read-FakeState).calls | Where-Object { $_ -like 'PUT blob *' }).Count | Should -Be 1
    }
    It 'undo restores the recorded value BEFORE destroy (the PATCH precedes the destroy call)' {
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }   # as enforce (J7) would leave it
        $r = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $r.exit | Should -Be 0 -Because $r.output
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeTrue
        $calls = @((Read-FakeState).calls)
        $patch = [array]::IndexOf($calls, "PATCH $SdUrl isEnabled=True")
        $destroy = [array]::IndexOf($calls, 'destroy')
        $patch | Should -BeGreaterOrEqual 0
        $destroy | Should -BeGreaterThan $patch
        $rb = Get-LatestReadback $w
        @($rb.objects | Where-Object { $_.state -eq 'restored' }).Count | Should -Be 1
    }
}

Describe 'wrapper twins (end-to-end, named refusals)' {
    BeforeEach { $script:w = New-TestWorld; (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0 }
    It 'Security Defaults already off: plan says so; apply with the phrase, readback, undo and verify-clean all pass, and it is still off' {
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $p.output | Should -Match 'apply asks you to confirm that it was so before the stamp'
        $phrases = (Get-StampData 'confirmations').phrases
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed (@($ApplyTyped) + @($phrases.record_setting_as_found))
        $a.exit | Should -Be 0 -Because $a.output
        (Invoke-Stamp -Verb readback -Values $w.values).exit | Should -Be 0
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed @($phrases.undo_leaves_no_mfa, $phrases.undo)
        $u.exit | Should -Be 0 -Because $u.output
        (Invoke-Stamp -Verb verify-clean -Values $w.values).exit | Should -Be 0
        (Read-FakeState).singletons[$SdUrl].isEnabled | Should -BeFalse
        @((Read-FakeState).calls | Where-Object { $_ -like "PATCH $SdUrl*" }).Count | Should -Be 0
    }
    It 'twin: something is already stamped here and the record is gone: refused, never asked' {
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false; $s.storage['ststampexample'].blobs = [ordered]@{} }
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed (@($ApplyTyped) + @((Get-StampData 'confirmations').phrases.record_setting_as_found))
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'singleton-differs-no-record'
    }
    It 'apply without the phrase, Security Defaults already off and no record: refuses and changes nothing' {
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-phrase-empty'
        Get-BlobJson | Should -BeNullOrEmpty
        @((Read-FakeState).calls | Where-Object { $_ -like 'apply:*' }).Count | Should -Be 0
    }
    It 'apply refuses when the record cannot be written, before any change' {
        Edit-FakeState { param($s) $s.put_blob_throws = $true }
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'singleton-record-unwritable'
        @((Read-FakeState).calls | Where-Object { $_ -like 'apply:*' }).Count | Should -Be 0
    }
    It 'undo refuses a singleton with no record and destroys nothing' {
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        Edit-FakeState { param($s) $s.storage['ststampexample'].blobs = [ordered]@{} }
        $r = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'prior-record-missing'
        @((Read-FakeState).calls | Where-Object { $_ -eq 'destroy' }).Count | Should -Be 0
    }
    It 'undo refuses a tampered record and destroys nothing' {
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        $rec = (Get-BlobJson) | ConvertFrom-Json -AsHashtable
        $rec.prior_value = $false
        Save-BlobJson ($rec | ConvertTo-Json)
        $r = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'singleton-record-sha-mismatch'
        @((Read-FakeState).calls | Where-Object { $_ -eq 'destroy' }).Count | Should -Be 0
    }
}

Describe 'Intune read-back (check 7): setting values equal data, nothing assigned until enforce' {
    BeforeEach { $script:w = New-TestWorld; $script:c = New-FakeClients; $script:rb = New-Readback -Verb readback -RunId 'abcdef012345' -Clients fake }
    It 'a compliance policy and three catalog policies equal to data, unassigned, are OK' {
        $comp = New-CompliancePolicyRow; $cats = New-CatalogPolicyRows
        Edit-FakeState { param($s) $s.compliance_policies = @($comp); $s.configuration_policies = @($cats) }
        Invoke-IntuneReadback -Graph $c.graph -Readback $rb
        $rb.counts.intune_policies_ok | Should -Be 4
        $rb.counts.intune_policies_not_ok | Should -Be 0
        @($rb.objects | Where-Object { $_.type -eq 'intune-compliance' -and $_.state -eq 'OK' }).Count | Should -Be 1
        @($rb.objects | Where-Object { $_.type -eq 'intune-catalog' -and $_.state -eq 'OK' }).Count | Should -Be 3
    }
    It 'the update rule is compared with its own one value, not with the settings of the other policy; twin: an older version is MISSING and named' {
        $u = (Get-StampData 'intune').updates
        $row = [ordered]@{ id = 'aaaaaaaa-1111-1111-1111-222222222222'; displayName = "stamp: $($u.display_name)"; assignments = @(); osMinimumVersion = [string] $u.os_minimum_version }
        Edit-FakeState { param($s) $s.compliance_policies = @($row) }
        Invoke-IntuneReadback -Graph $c.graph -Readback $rb -ProfileName 'personal-research'
        $rb.counts.intune_policies_ok | Should -Be 1
        $row.osMinimumVersion = '10.0.26100.1'
        Edit-FakeState { param($s) $s.compliance_policies = @($row) }
        Start-StampLogCapture
        Invoke-IntuneReadback -Graph $c.graph -Readback $rb -ProfileName 'personal-research'
        $rb.counts.intune_policies_not_ok | Should -Be 1
        @(Get-StampLogLines) -join "`n" | Should -Match 'osMinimumVersion'
    }
    It 'twin: one compliance value differing from data is MISSING and named in the log' {
        $comp = New-CompliancePolicyRow; $comp.passwordMinimumLength = 8
        Edit-FakeState { param($s) $s.compliance_policies = @($comp) }
        Start-StampLogCapture
        Invoke-IntuneReadback -Graph $c.graph -Readback $rb
        $rb.counts.intune_policies_not_ok | Should -Be 1
        @(Get-StampLogLines) -join "`n" | Should -Match 'passwordMinimumLength'
    }
    It 'a documented override is the expected value' {
        $comp = New-CompliancePolicyRow; $comp.passwordMinimumLength = 16
        Edit-FakeState { param($s) $s.compliance_policies = @($comp) }
        Invoke-IntuneReadback -Graph $c.graph -Readback $rb -ComplianceOverrides @{ passwordMinimumLength = 16 }
        $rb.counts.intune_policies_ok | Should -Be 1
    }
    It 'twin: a policy assigned before enforce is MISSING (nothing is assigned by apply)' {
        $comp = New-CompliancePolicyRow; $comp.assignments = @(@{ target = @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = '33333333-3333-3333-3333-333333333333' } })
        Edit-FakeState { param($s) $s.compliance_policies = @($comp) }
        Invoke-IntuneReadback -Graph $c.graph -Readback $rb
        $rb.counts.intune_policies_not_ok | Should -Be 1
    }
    It 'after enforce (J7): the assignment must target the given group with the data target type; All Devices is MISSING' {
        $good = New-CompliancePolicyRow; $good.assignments = @(@{ target = @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = '33333333-3333-3333-3333-333333333333' } })
        $bad = New-CompliancePolicyRow; $bad.id = 'aaaaaaaa-1111-1111-1111-111111111112'; $bad.assignments = @(@{ target = @{ '@odata.type' = '#microsoft.graph.allDevicesAssignmentTarget' } })
        $none = New-CompliancePolicyRow; $none.id = 'aaaaaaaa-1111-1111-1111-111111111113'
        Edit-FakeState { param($s) $s.compliance_policies = @($good, $bad, $none) }
        Invoke-IntuneReadback -Graph $c.graph -Readback $rb -AssignedGroupId '33333333-3333-3333-3333-333333333333'
        $rb.counts.intune_policies_ok | Should -Be 1
        $rb.counts.intune_policies_not_ok | Should -Be 2
    }
    It 'twin: a catalog setting value differing from data is MISSING' {
        $cats = New-CatalogPolicyRows
        $cats[0].settings[0].settingInstance.choiceSettingValue.value = 'device_vendor_msft_policy_config_localpoliciessecurityoptions_accounts_blockmicrosoftaccounts_0'
        Edit-FakeState { param($s) $s.configuration_policies = @($cats) }
        Invoke-IntuneReadback -Graph $c.graph -Readback $rb
        $rb.counts.intune_policies_not_ok | Should -Be 1
        $rb.counts.intune_policies_ok | Should -Be 2
    }
    It 'end-to-end: stamp readback exits 2 and names readback-missing when an Intune value differs' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        $comp = New-CompliancePolicyRow; $comp.bitLockerEnabled = $false
        Edit-FakeState { param($s) $s.compliance_policies = @($comp) }
        $r = Invoke-Stamp -Verb readback -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'readback-missing'
        (Get-LatestReadback $w).counts.intune_policies_not_ok | Should -Be 1
    }
}
