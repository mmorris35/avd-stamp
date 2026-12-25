# The plan shows what apply will do (D), the fakes refuse what the live service refused (A), the leftover Entra device (C),
# and a failed destroy stage says what to do (B). Kinds: end-to-end through stamp.ps1 on the fakes, unless a test says unit.
# Each test's twin (the mutant it fails on) is listed with its failing line in the pull request's checks.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:SdUrl = '/policies/identitySecurityDefaultsEnforcementPolicy'
    $script:Phrases = (Get-StampData 'confirmations').phrases
    $script:ApplyTyped = @($Typed.apply)
    $script:UndoTyped = @([string] $script:Phrases.undo)
    $script:EnforceTyped = @([string] $script:Phrases.enforce)
    $script:Addr = Get-FakeTerraformAddresses
    $script:VmName = [string] (Get-StampData 'avd').session_host.vm_name
    $script:Summary = (Get-StampData 'terraform').summary
    function Get-PlanRecordPath { param($World) (Get-ChildItem -LiteralPath (Join-Path $World.state 'plans') -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc, Name | Select-Object -Last 1).FullName }
    function Get-PlanRecord { param($World) Get-Content -LiteralPath (Get-PlanRecordPath $World) -Raw | ConvertFrom-Json -AsHashtable }
    function Get-CallsSince { param([int] $Index) @((Read-FakeState).calls | Select-Object -Skip $Index) }
    function Get-VariableSet { param([string[]] $Calls, [string] $Prefix) @($Calls | Where-Object { $_.StartsWith($Prefix) } | ForEach-Object { $_.Substring($Prefix.Length) } | Sort-Object) }
    function Invoke-PlanThenApply {
        # One plan and one apply; returns the TF_VAR_ set each passed to the fake Terraform, and both results.
        param($World, [string[]] $ApplyTyped = $script:ApplyTyped)
        $n = @((Read-FakeState).calls).Count
        $p = Invoke-Stamp -Verb plan -Values $World.values
        $planVars = @(Get-VariableSet -Calls (Get-CallsSince $n) -Prefix 'plan tfvar ')
        $n = @((Read-FakeState).calls).Count
        $a = Invoke-Stamp -Verb apply -Values $World.values -Typed $ApplyTyped
        $applyVars = @(Get-VariableSet -Calls (Get-CallsSince $n) -Prefix 'tfvar ')
        return [ordered]@{ plan = $p; apply = $a; planVars = $planVars; applyVars = $applyVars }
    }
    function Add-FakeDevice {
        param([string] $Name, [string] $Id = 'de02de02-0000-4000-8000-000000000002')
        $s = Read-FakeState
        $s.devices = @($s.devices) + @([ordered]@{ id = $Id; deviceId = '56565656-5656-5656-5656-565656565656'; displayName = $Name; trustType = 'AzureAd'; operatingSystem = 'Windows' })
        Save-FakeState $s
    }
}

Describe 'D1: plan passes the variables apply passes, from the one builder' {
    It 'nothing stamped: the two sets are equal, hold both Security Defaults variables and never allow_change' {
        $w = New-TestWorld
        $r = Invoke-PlanThenApply -World $w
        $r.plan.exit | Should -Be 0 -Because $r.plan.output
        $r.apply.exit | Should -Be 0 -Because $r.apply.output
        $r.planVars | Should -Be $r.applyVars
        $r.planVars | Should -Be @('TF_VAR_agent_registration_needed=true', 'TF_VAR_ca_enforced=false', 'TF_VAR_desktop_user_takeover=false', 'TF_VAR_encryption_at_host_enabled=true', 'TF_VAR_security_defaults_current=true', 'TF_VAR_security_defaults_is_enabled=true')
    }
    It 'stamped: a second plan and apply pass equal sets' {
        $w = New-TestWorld
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
        $r = Invoke-PlanThenApply -World $w
        $r.apply.exit | Should -Be 0 -Because $r.apply.output
        $r.planVars.Count | Should -Be 6
        $r.planVars | Should -Be $r.applyVars
    }
    It 'enforced: the sets are equal and hold the enforced value (Security Defaults off, the flag on)' {
        $w = New-TestWorld
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
        $e = Invoke-Stamp -Verb enforce -Values $w.values -Typed $EnforceTyped
        $e.exit | Should -Be 0 -Because $e.output
        $r = Invoke-PlanThenApply -World $w
        $r.apply.exit | Should -Be 0 -Because $r.apply.output
        $r.planVars | Should -Be $r.applyVars
        $r.planVars | Should -Be @('TF_VAR_agent_registration_needed=true', 'TF_VAR_ca_enforced=true', 'TF_VAR_desktop_user_takeover=false', 'TF_VAR_encryption_at_host_enabled=true', 'TF_VAR_security_defaults_current=false', 'TF_VAR_security_defaults_is_enabled=false')
    }
    It 'plan never writes a record and never asks for a phrase, even with Security Defaults off and no record (owner''s check)' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $p = Invoke-Stamp -Verb plan -Values $w.values   # nothing is typed: a prompt would read an empty line and refuse
        $p.exit | Should -Be 0 -Because $p.output
        $s = Read-FakeState
        @($s.storage['ststampexample'].blobs.Keys).Count | Should -Be 0
        @($s.calls | Where-Object { $_ -like 'PUT blob*' }).Count | Should -Be 0
        $p.output | Should -Not -Match ([regex]::Escape([string] $Phrases.record_setting_as_found))
        $p.output | Should -Not -Match ([regex]::Escape([string] (Get-StampData 'confirmations').prompts.instruction))
        (Get-LatestReadback $w).counts.prior_records_written | Should -Be 0
        # The note for a value with no record stays as it was.
        $p.output | Should -Match 'apply asks you to confirm that it was so before the stamp'
        # With no record the held value is the current one: both variables say false, as apply will after recording it.
        @(Get-VariableSet -Calls @($s.calls) -Prefix 'plan tfvar ') | Should -Be @('TF_VAR_agent_registration_needed=true', 'TF_VAR_ca_enforced=false', 'TF_VAR_desktop_user_takeover=false', 'TF_VAR_encryption_at_host_enabled=true', 'TF_VAR_security_defaults_current=false', 'TF_VAR_security_defaults_is_enabled=false')
    }
    It 'unit: the read-only helper holds no write and no prompt, and a record that exists is what it returns' {
        (Get-Command Get-SingletonHeldReadOnly).Definition | Should -Not -Match 'Confirm-TypedPhrase|Write-SingletonRecord|PutBlob|UpdateSingleton'
        $w = New-TestWorld
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0   # the record now says true
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $clients = New-FakeClients
        $held = Get-SingletonHeldReadOnly -Graph $clients.graph -Storage $clients.storage -Account 'ststampexample' -Def (Get-StampData 'singletons').singletons.securityDefaults
        $held.current | Should -BeFalse
        $held.prior | Should -BeTrue
    }
}

Describe 'D2 and D4: the plan names every resource it changes, by address and action' {
    It 'one log line per resource (stage, address, action); the count is the number of lines; the plan record keeps the list' {
        $w = New-TestWorld
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $record = Get-PlanRecord $w
        $lines = @($p.lines | Where-Object { $_ -match 'plan \(plan\): module\.\S+: (create|update|delete|replace)$' })
        $lines.Count | Should -BeGreaterThan 5
        $lines.Count | Should -Be ([int] (Get-LatestReadback $w).counts.resources_planned)
        @($record.changes).Count | Should -Be $lines.Count
        @($record.changes | ForEach-Object { @($_.Keys | Sort-Object) -join ',' } | Sort-Object -Unique) | Should -Be @('action,address,stage')
        @($record.changes | ForEach-Object { $_.address }) | Should -Contain $Addr.strength
        @($record.changes | ForEach-Object { $_.address }) | Should -Contain $Addr.vm
        # Security Defaults reads on and is held on: the module writes nothing, so the setting is not in this plan.
        @($record.changes | ForEach-Object { $_.address }) | Should -Not -Contain $Addr.singleton
    }
    It 'apply prints the recorded list BEFORE the typed phrase' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $record = Get-PlanRecord $w
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $listed = @(0..($a.lines.Count - 1) | Where-Object { $a.lines[$_] -match "plan summary \(run $($record.run_id)\): plan \(plan\): module\." })
        $listed.Count | Should -Be @($record.changes).Count
        $asked = @(0..($a.lines.Count - 1) | Where-Object { $a.lines[$_] -match [regex]::Escape([string] (Get-StampData 'confirmations').prompts.instruction) })[0]
        ($listed | Measure-Object -Maximum).Maximum | Should -BeLessThan $asked
    }
    It 'a plan record from before the list says that it holds no list, and the apply is not compared' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $path = Get-PlanRecordPath $w
        $record = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
        $record.Remove('changes')
        $record | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $a.output | Should -Match ([regex]::Escape([string] $Summary.no_change_list_line))
        $a.output | Should -Match ([regex]::Escape([string] $Summary.not_compared_line))
    }
    It 'a singleton held at false is in the plan as ONE create; once the state holds it the plan shows 0' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $rows = @((Get-PlanRecord $w).changes | Where-Object { $_.address -eq $Addr.singleton })
        $rows.Count | Should -Be 1
        $rows[0].action | Should -Be 'create'
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed (@($ApplyTyped) + @([string] $Phrases.record_setting_as_found))
        $a.exit | Should -Be 0 -Because $a.output
        (Get-LatestReadback $w).counts.changes_not_in_plan | Should -Be 0
        (Read-FakeState).tf_state | Should -Contain $Addr.singleton
        $p2 = Invoke-Stamp -Verb plan -Values $w.values
        $p2.exit | Should -Be 0 -Because $p2.output
        (Get-LatestReadback $w).counts.resources_planned | Should -Be 0
        @((Get-PlanRecord $w).changes).Count | Should -Be 0
    }
    It 'the fake Plan and Apply answer with addresses, never a constant: a second apply changes 0' {
        $w = New-TestWorld
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
        $first = [int] (Get-LatestReadback $w).counts.resources_changed
        $first | Should -Be @((Read-FakeState).tf_state).Count
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
        (Get-LatestReadback $w).counts.resources_changed | Should -Be 0
    }
}

Describe 'D3: an address apply changed that the plan did not list is named, and counted once' {
    It 'changed but not in the plan names the setting; it is a line and a count, not a refusal' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        # The plan as it was before D1: made without the two singleton variables, so the setting is not in its list.
        $path = Get-PlanRecordPath $w
        $record = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
        $record.changes = @($record.changes | Where-Object { $_.address -ne $Addr.singleton })
        $record | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed (@($ApplyTyped) + @([string] $Phrases.record_setting_as_found))
        $a.exit | Should -Be 0 -Because $a.output
        $named = @($a.lines | Where-Object { $_ -match 'changed but not in the plan: ' })
        $named.Count | Should -Be 1
        $named[0] | Should -Match ([regex]::Escape("changed but not in the plan: $($Addr.singleton) (create, stage all)"))
        (Get-LatestReadback $w).counts.changes_not_in_plan | Should -Be 1
        (Get-LatestReadback $w).result | Should -Be 'ok'
    }
    It 'with the plan as it is made now, the same apply counts 0 (the twin of the line above)' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $false }
        $r = Invoke-PlanThenApply -World $w -ApplyTyped (@($ApplyTyped) + @([string] $Phrases.record_setting_as_found))
        $r.apply.exit | Should -Be 0 -Because $r.apply.output
        $r.apply.output | Should -Not -Match 'changed but not in the plan: '
        (Get-LatestReadback $w).counts.changes_not_in_plan | Should -Be 0
    }
    It 'unit: an address in two stages counts once; one in the plan is not named' {
        $planned = @(@{ stage = 'plan'; address = 'module.a.x'; action = 'create' })
        $applied = @(@{ stage = 'ca'; address = 'module.a.x'; action = 'create' }, @{ stage = 'ca'; address = 'module.b.y'; action = 'update' }, @{ stage = 'all'; address = 'module.b.y'; action = 'update' }, @{ stage = 'all'; address = 'module.c.z'; action = 'create' })
        $out = @(Get-ChangesNotInPlan -Applied $applied -Planned $planned)
        @($out | ForEach-Object { "$($_.stage) $($_.address)" }) | Should -Be @('ca module.b.y', 'all module.c.z')
    }
}

Describe 'A1: every fact the fakes refuse on has a source, and no limit comes from data' {
    It 'each fact in live-service.json names a Learn page, or the live error text and its date' {
        $facts = (Get-FakeLiveService).facts
        @($facts.Keys | Sort-Object) | Should -Be @('encryption_at_host_feature_required', 'group_member_is_directory_object', 'session_host_assign_before_registration', 'session_host_assigned_to_another', 'strength_and_policies_one_stage', 'strength_combinations_no_patch', 'strength_delete_referenced', 'strength_description_max', 'vm_join_duplicate_hostname')
        foreach ($k in $facts.Keys) { [string] $facts[$k].source | Should -Match '^https://learn\.microsoft\.com/|^live (error text|run), 2026-12-\d\d' -Because $k }
    }
    It 'the fakes read no limit from data: they never name data''s own description limit' {
        Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fakes' 'Clients.ps1') -Raw | Should -Not -Match 'max_description_length'
    }
}

Describe 'A2: the fake Apply refuses a strength description longer than the service allows' {
    It 'twin: 121 characters is refused (terraform-failed) and nothing is made' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.strength_description_override = ('d' * 121) }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'terraform-failed'
        $a.output | Should -Match 'cannot be longer than 120 characters'
        $s = Read-FakeState
        @($s.auth_strengths).Count | Should -Be 0
        @($s.ca_policies).Count | Should -Be 0
        @($s.azure_resources).Count | Should -Be 0
        @($s.tf_state).Count | Should -Be 0
    }
    It '120 characters passes, and so does the description in data' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.strength_description_override = ('d' * 120) }
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
        ([string] (Get-StampData 'auth-strength').description).Length | Should -BeLessOrEqual ([int] (Get-FakeLiveService).facts.strength_description_max.limit)
    }
}

Describe 'A3: the fake Graph returns the strength''s combinations in an order that is not data''s' {
    BeforeEach {
        $script:w = New-TestWorld
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
    }
    It 'the order differs from data, the set is equal, and the read-back still says OK' {
        $live = @((Read-FakeState).auth_strengths[0].allowedCombinations)
        $data = @((Get-StampData 'auth-strength').combinations)
        ($live -join '|') | Should -Not -Be ($data -join '|')
        @($live | Sort-Object) | Should -Be @($data | Sort-Object)
        $r = Invoke-Stamp -Verb readback -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        @((Get-LatestReadback $w).objects | Where-Object { $_.type -eq 'auth-strength' -and $_.state -eq 'OK' }).Count | Should -Be 1
    }
    It 'twin: one combination missing is MISSING' {
        Edit-FakeState { param($s) $s.auth_strengths[0].allowedCombinations = @($s.auth_strengths[0].allowedCombinations | Select-Object -Skip 1) }
        (Invoke-Stamp -Verb readback -Values $w.values).exit | Should -Be 2
        @((Get-LatestReadback $w).objects | Where-Object { $_.type -eq 'auth-strength' -and $_.state -eq 'MISSING' }).Count | Should -Be 1
    }
    It 'twin: one extra combination is MISSING' {
        Edit-FakeState { param($s) $s.auth_strengths[0].allowedCombinations = @($s.auth_strengths[0].allowedCombinations) + @('deviceBasedPush') }
        (Invoke-Stamp -Verb readback -Values $w.values).exit | Should -Be 2
        @((Get-LatestReadback $w).objects | Where-Object { $_.type -eq 'auth-strength' -and $_.state -eq 'MISSING' }).Count | Should -Be 1
    }
}

Describe 'A5 and B: the strength is deleted after the policies, refused while a policy still uses it, and undo says what to do' {
    BeforeEach {
        $script:w = New-TestWorld
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
    }
    It 'the strength and the stamp''s own policies go in ONE destroy stage (as the live run did)' {
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $u.exit | Should -Be 0 -Because $u.output
        $s = Read-FakeState
        @($s.auth_strengths).Count | Should -Be 0
        @($s.tf_state).Count | Should -Be 0
        @($s.calls | Where-Object { $_ -like 'terraform destroy *' }).Count | Should -Be @((Get-StampData 'gates').undo.destroy_stages).Count
    }
    It 'twin: a policy OUTSIDE the stamp that uses the strength refuses the delete; the record stays, the line says what to do, and a second undo passes' {
        $strengthId = [string] (Read-FakeState).auth_strengths[0].id
        Edit-FakeState { param($s) $s.ca_policies = @($s.ca_policies) + @(@{ id = 'ffffffff-0000-0000-0000-00000000000a'; displayName = 'Another team MFA'; state = 'enabled'; conditions = @{ users = @{ excludeGroups = @() } }; grantControls = @{ builtInControls = @(); authenticationStrength = @{ id = $strengthId } } }) }.GetNewClosure()
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $u.exit | Should -Be 2 -Because $u.output
        (Get-LatestReadback $w).refusal | Should -Be 'terraform-failed'
        $u.output | Should -Match "referenced by a Conditional Access policy"
        # B: one line, worded in data: which stage stopped, that no later stage ran, and the way on.
        $line = ([string] (Get-StampData 'gates').undo.destroy_stage_failed_line).Replace('{stage}', 'identity')
        @($u.lines | Where-Object { $_ -match [regex]::Escape($line) }).Count | Should -Be 1
        $line | Should -Match 'no later stage ran'
        $line | Should -Match 'stamp undo again'
        $line | Should -Match 'cycle\.ps1'
        Test-Path -LiteralPath (Join-Path $w.state 'current.json') | Should -BeTrue -Because 'the record is still there'
        $s = Read-FakeState
        @($s.ca_policies | ForEach-Object { $_.displayName }) | Should -Be @('Another team MFA') -Because 'the stamp''s policies were deleted first; the other one is never touched'
        @($s.auth_strengths).Count | Should -Be 1
        $s.tf_state | Should -Contain $Addr.strength
        @($s.azure_resources).Count | Should -Be 4 -Because 'no later stage ran (the fake now lists the application group and the workspace beside the host pool and the VM)'
        @($s.calls | Where-Object { $_ -eq 'destroy' }).Count | Should -Be 0
        # The cause fixed (the other policy no longer uses the strength): the policy is removed, and undo again passes.
        Edit-FakeState { param($s) $s.ca_policies = @($s.ca_policies | Where-Object { $_.displayName -ne 'Another team MFA' }) }
        $u2 = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
        $u2.exit | Should -Be 0 -Because $u2.output
        Test-Path -LiteralPath (Join-Path $w.state 'current.json') | Should -BeFalse
        @((Read-FakeState).auth_strengths).Count | Should -Be 0
        (Invoke-Stamp -Verb verify-clean -Values $w.values).exit | Should -Be 0
    }
}

Describe 'A6: the fake Destroy leaves the VM''s Entra device, and the fake Apply refuses the join while a device has the name' {
    It 'after undo the device is still there; an apply then makes the VM without its join, and the record says applying' {
        $w = New-TestWorld
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
        (Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped).exit | Should -Be 0
        @((Read-FakeState).devices | Where-Object { $_.displayName -eq $VmName }).Count | Should -Be 1
        @((Read-FakeState).azure_resources).Count | Should -Be 0
        # The plan gate (C2) would stop here; to reach the service's own refusal the device appears after the plan.
        Remove-FakeLeftoverDevice | Should -Be 1
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Add-FakeDevice -Name $VmName -Id 'de01de01-0000-4000-8000-000000000001'
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 2 -Because $a.output
        (Get-LatestReadback $w).refusal | Should -Be 'terraform-failed'
        $a.output | Should -Match 'hostname duplication'
        $s = Read-FakeState
        @($s.azure_resources | Where-Object { $_.id -like "*/virtualMachines/$VmName" }).Count | Should -Be 1 -Because 'the VM is there'
        $s.tf_state | Should -Contain $Addr.vm
        $s.tf_state | Should -Not -Contain $Addr.join -Because 'without a join'
        (Get-Content -LiteralPath (Join-Path $w.state 'current.json') -Raw | ConvertFrom-Json).state | Should -Be 'applying'
    }
}

Describe 'C1: one source for the VM name' {
    It 'outside tests/ the literal appears in data/avd.json and in no other file' {
        $root = Get-RepoRoot
        $skip = @('.git', 'tools', 'tests', '.terraform')
        $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object {
                $rel = [System.IO.Path]::GetRelativePath($root, $_.FullName) -replace '\\', '/'
                @($rel -split '/' | Where-Object { $_ -in $skip }).Count -eq 0
            })
        $files.Count | Should -BeGreaterThan 100
        $hits = @($files | Where-Object { (Select-String -LiteralPath $_.FullName -SimpleMatch -Pattern $VmName -Quiet) } | ForEach-Object { [System.IO.Path]::GetRelativePath($root, $_.FullName) -replace '\\', '/' } | Sort-Object)
        $hits | Should -Be @('data/avd.json')
    }
    It 'the module has no default for the name; the root passes the data value and the rehearsal passes its own' {
        $root = Get-RepoRoot
        $variable = [regex]::Match((Get-Content -LiteralPath (Join-Path $root 'modules' 'avd' 'variables.tf') -Raw), '(?s)variable "vm_name" \{.*?\n\}').Value
        $variable | Should -Not -BeNullOrEmpty
        $variable | Should -Not -Match '(?m)^\s*default\s*='
        Get-Content -LiteralPath (Join-Path $root 'main.tf') -Raw | Should -Match 'vm_name\s*=\s*jsondecode\(file\("\$\{path\.module\}/data/avd\.json"\)\)\.session_host\.vm_name'
        Get-Content -LiteralPath (Join-Path $root 'rehearsal' 'avd-only' 'main.tf') -Raw | Should -Match 'vm_name\s*=\s*local\.avd\.rehearsal\.vm_name'
        [string] (Get-StampData 'avd').rehearsal.vm_name | Should -Not -Be $VmName
    }
    It 'the fakes name their VM and its device by the data name' {
        $w = New-TestWorld
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
        $s = Read-FakeState
        @($s.azure_resources | Where-Object { $_.type -eq 'Microsoft.Compute/virtualMachines' } | ForEach-Object { ($_.id -split '/')[-1] }) | Should -Be @($VmName)
        @($s.devices | ForEach-Object { $_.displayName }) | Should -Be @($VmName)
    }
}

Describe 'C2: the plan gate for a leftover Entra device' {
    BeforeEach { $script:w = New-TestWorld }
    It 'twin: a device with the name and no stamp VM refuses by name, saying what to check and where to delete it, before any plan' {
        Add-FakeDevice -Name $VmName
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2 -Because $r.output
        (Get-LatestReadback $w).refusal | Should -Be 'vm-name-device-exists'
        $r.output | Should -Match ([regex]::Escape("holds 1 device(s) named '$VmName'"))
        $r.output | Should -Match 'could not join Microsoft Entra'
        $r.output | Should -Match "the old stamp VM and not someone's computer"
        $r.output | Should -Match 'Entra ID > Devices > All devices'
        $r.output | Should -Match 'Intune admin center'
        @((Read-FakeState).calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 0
        @((Read-FakeState).devices).Count | Should -Be 1 -Because 'the stamp never deletes a device'
    }
    It 'two devices with the name: the count is named' {
        Add-FakeDevice -Name $VmName
        Add-FakeDevice -Name $VmName -Id 'de03de03-0000-4000-8000-000000000003'
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match ([regex]::Escape("holds 2 device(s) named '$VmName'"))
    }
    It 'twin: the device present WITH the stamp VM passes, and is logged' {
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match ([regex]::Escape("the stamp VM '$VmName' exists"))
        $r.output | Should -Match 'not refused'
        (Get-LatestReadback $w).counts.gates_passed | Should -Be 8
    }
    It 'twin: a device read that fails is an ERROR (exit 1), never read as none (owner''s check)' {
        Edit-FakeState { param($s) $s.find_devices_throws = $true }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 1 -Because $r.output
        (Get-LatestReadback $w).result | Should -Be 'failed'
        $r.output | Should -Not -Match 'no Entra device is named'
        @((Read-FakeState).calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 0
    }
    It 'twin: another machine''s device with a longer name is not matched' {
        Add-FakeDevice -Name "$($VmName)1"
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match ([regex]::Escape("no Entra device is named '$VmName'"))
    }
    It 'unit: only the exact name counts, even when the service answers with more than was asked for' {
        $graph = [pscustomobject]@{}
        $graph | Add-Member ScriptMethod FindDevicesByDisplayName { param($name) @(@{ id = 'a'; displayName = "$($name)1" }, @{ id = 'b'; displayName = $name.ToUpperInvariant() }, @{ id = 'c'; displayName = "x$name" }) }
        $read = Get-VmNameDevices -Graph $graph
        $read.checked | Should -BeTrue
        @($read.devices | ForEach-Object { $_.id }) | Should -Be @('b')
    }
    It 'unit: a profile without Device.Read.All (fleet-test) skips the check, says "not checked", and reads no device' {
        $graph = [pscustomobject]@{}
        $graph | Add-Member ScriptMethod FindDevicesByDisplayName { throw 'the device read must not be attempted' }
        $arm = [pscustomobject]@{}
        $arm | Add-Member ScriptMethod ListStampResources { throw 'the resource read must not be attempted' }
        Start-StampLogCapture
        Assert-VmNameDeviceFree -Graph $graph -Arm $arm -V @{ resource_group_name = 'rg-stamp-example' } -PermissionProfile 'fleet-test' | Should -BeFalse
        @(Get-StampLogLines | Where-Object { $_ -match 'leftover device: not checked' -and $_ -match 'fleet-test' -and $_ -match 'Device\.Read\.All' }).Count | Should -Be 1
        # The product profile, the one stamp.ps1 runs under (data/bootstrap.json), holds the permission already: no new one.
        [string] (Get-StampData 'bootstrap').permission_profile | Should -Be 'product'
        @((Get-IdentityProfile -Name 'product').Graph | ForEach-Object { [string] $_.name }) | Should -Contain ([string] (Get-StampData 'gates').vm_name_device.permission)
        @((Get-IdentityProfile -Name 'fleet-test').Graph | ForEach-Object { [string] $_.name }) | Should -Not -Contain 'Device.Read.All'
    }
}

Describe 'C3: verify-clean names a leftover device as kept' {
    It 'after undo: named in the log and the read-back (kept, leftover-device, leftover_devices), not in objects_left, exit 0' {
        $w = New-TestWorld
        (Invoke-PlanThenApply -World $w).apply.exit | Should -Be 0
        (Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped).exit | Should -Be 0
        $r = Invoke-Stamp -Verb verify-clean -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        $rb.counts.leftover_devices | Should -Be 1
        $rb.counts.objects_left | Should -Be 0
        @($rb.objects | Where-Object { $_.type -eq 'leftover-device' -and $_.state -eq 'kept' } | ForEach-Object { $_.id }) | Should -Be @('de01de01-0000-4000-8000-000000000001')
        $r.output | Should -Match ([regex]::Escape("1 Entra device(s) still named '$VmName'"))
        $r.output | Should -Match 'Before the next stamp'
        $r.output | Should -Match 'Entra ID > Devices > All devices'
    }
    It 'with no such device the count is 0 and the log says so' {
        $w = New-TestWorld
        $r = Invoke-Stamp -Verb verify-clean -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        (Get-LatestReadback $w).counts.leftover_devices | Should -Be 0
        $r.output | Should -Match 'no Entra device is still named'
    }
    It 'twin: a device read that fails is an error here too (exit 1)' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.find_devices_throws = $true }
        (Invoke-Stamp -Verb verify-clean -Values $w.values).exit | Should -Be 1
    }
}
