# J7 check 1: the plan-time preconditions, each a named refusal with a twin, end-to-end through stamp plan on the fakes.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Gates = Get-StampData 'gates'
}

Describe 'stamp plan gates (end-to-end, named refusals)' {
    BeforeEach { $script:w = New-TestWorld }
    It 'a tenant that passes every gate plans (exit 0) and the read-back counts 8 gates passed (J10b added the state-group gate; C2 the leftover-device gate; then the device group)' {
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        (Get-LatestReadback $w).counts.gates_passed | Should -Be 8
        $r.output | Should -Match 'tenant id and subscription id both equal'
    }
    It 'twin (J-carry, design 18.1 D1): a signed-in tenant that differs from the values file refuses naming both ids, before any plan' {
        Edit-FakeState { param($s) $s.account.tenantId = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'wrong-tenant'
        $r.output | Should -Match 'tenant DIFFERS'
        $r.output | Should -Match 'subscription equal'
        @((Read-FakeState).calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 0
    }
    It 'twin: another member in the device group refuses, at the plan and again when it came after the plan; nothing is made and nobody is removed' {
        $add = { foreach ($g in $args[0].groups) { if ($g.id -eq '33333333-3333-3333-3333-333333333333') { $g.members = @($g.members) + '0e0e0e0e-0000-4000-8000-00000000000e' } } }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState $add
        foreach ($verb in 'plan', 'apply') {
            $r = Invoke-Stamp -Verb $verb -Values $w.values -Typed 'yes'
            $r.exit | Should -Be 2 -Because $r.output
            (Get-LatestReadback $w).refusal | Should -Be 'workstation-group-others'
            $r.output | Should -Match 'holds 1 member\(s\) besides the stamped desktop'
            $r.output | Should -Not -Match '0e0e0e0e'
        }
        @((Read-FakeState).calls | Where-Object { $_ -like 'apply:*' }).Count | Should -Be 0
        @((Read-FakeState).groups | Where-Object { $_.id -eq '33333333-3333-3333-3333-333333333333' })[0].members | Should -Contain '0e0e0e0e-0000-4000-8000-00000000000e'
    }
    It 'an earlier desktop''s device with the same name is no stranger in the device group: that gate lets the plan go on' {
        $graph = (New-FakeClients).graph; $v = Get-Content -LiteralPath $w.values -Raw | ConvertFrom-Json -AsHashtable
        { Assert-DeviceGroupIsTheDesktops -Graph $graph -V $v } | Should -Not -Throw -Because 'the group is empty before the first build'
        Edit-FakeState { param($s)
            $s.devices = @(foreach ($n in 1, 2) { [ordered]@{ id = "de0${n}de0${n}-0000-4000-8000-00000000000$n"; deviceId = "5656565$n-5656-5656-5656-565656565656"; displayName = (Get-FakeVmName); trustType = 'AzureAd'; operatingSystem = 'Windows' } })
            foreach ($g in $s.groups) { if ($g.id -eq '33333333-3333-3333-3333-333333333333') { $g.members = @($s.devices | ForEach-Object { $_.id }) } } }
        { Assert-DeviceGroupIsTheDesktops -Graph $graph -V $v } | Should -Not -Throw
    }
    It 'twin: a device group whose members can''t be read refuses by name; not knowing is not "nobody"' {
        $graph = (New-FakeClients).graph; $v = Get-Content -LiteralPath $w.values -Raw | ConvertFrom-Json -AsHashtable
        $graph | Add-Member ScriptMethod ListGroupMembers { param($id) throw "fake: GET groups/$id/members failed (503)" } -Force
        { Assert-DeviceGroupIsTheDesktops -Graph $graph -V $v } | Should -Throw -ExpectedMessage '*can''t be read*failed (503)*'
    }
    It 'twin: a subscription in the right tenant but not the values file one refuses too' {
        Edit-FakeState { param($s) $s.account.id = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'subscription DIFFERS'
    }
    It 'twin: a values file without tenant_id refuses by name' {
        Set-TestValues -World $w -Changes @{ tenant_id = '' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'values-missing-key'
    }
    It 'twin: a missing licence plan refuses naming the plan (data names, no literal)' {
        Edit-FakeState { param($s) $s.subscribed_skus[0].servicePlans = @($s.subscribed_skus[0].servicePlans | Where-Object { $_.servicePlanName -ne 'INTUNE_A' }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'licence-missing'
        $r.output | Should -Match 'INTUNE_A \(Microsoft Intune Plan 1\)'
    }
    It 'twin: a suspended SKU does not count, even with the plans on it' {
        Edit-FakeState { param($s) $s.subscribed_skus[0].capabilityStatus = 'Suspended' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'licence-missing'
    }
    It 'twin (NB13): P1 only, with neither Entra ID P2 nor ID Governance, refuses by name' {
        Edit-FakeState { param($s) $s.subscribed_skus[0].servicePlans = @($s.subscribed_skus[0].servicePlans | Where-Object { $_.servicePlanName -notin @('AAD_PREMIUM_P2', 'Entra_Identity_Governance') }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'licence-p2-missing'
        $r.output | Should -Match 'PIM'
    }
    It 'ID Governance alone satisfies NB13 (no P2)' {
        Edit-FakeState { param($s) $s.subscribed_skus[0].servicePlans = @($s.subscribed_skus[0].servicePlans | Where-Object { $_.servicePlanName -ne 'AAD_PREMIUM_P2' }) }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
    }
    It 'twin: no SKU at all refuses by name' {
        Edit-FakeState { param($s) $s.subscribed_skus = @() }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'licence-none'
    }
    It 'twin: no emergency group refuses by name' {
        Edit-FakeState { param($s) $s.groups = @($s.groups | Where-Object { $_.displayName -ne 'Emergency Access' }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'emergency-group-missing'
    }
    It 'twin (J9, J8b review point 2): a values emergency_group_id that is not the id of the group found by name refuses naming both ids, before any plan' {
        Set-TestValues -World $w -Changes @{ emergency_group_id = '34343434-3434-3434-3434-343434343434' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'emergency-group-id-mismatch'
        $r.output | Should -Match '12121212-1212-1212-1212-121212121212'
        $r.output | Should -Match '34343434-3434-3434-3434-343434343434'
        @((Read-FakeState).calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 0
    }
    It 'twin (J9): a values file without emergency_group_id refuses by name' {
        Set-TestValues -World $w -Changes @{ emergency_group_id = '' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'values-missing-key'
        $r.output | Should -Match "'emergency_group_id'"
    }
    It 'a values emergency_group_id equal to the group found by name passes (the id is named in the log)' {
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'id 12121212-1212-1212-1212-121212121212 equals the values file'
    }
    It 'twin: an emergency group with one member (below the data minimum) refuses naming the counts' {
        Edit-FakeState { param($s) foreach ($g in $s.groups) { if ($g.displayName -eq 'Emergency Access') { $g.members = @($g.members[0]) } } }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'emergency-group-short'
        $r.output | Should -Match 'has 1 member\(s\), minimum 2'
    }
    It 'Windows for the desktop: <plan> is enough' -ForEach @(
        @{ plan = 'WIN10_PRO_ENT_SUB'; id = '21b439ba-a0ca-424f-a6cc-52f954a5b111' }
        @{ plan = 'WINBIZ'; id = '8e229017-d77b-43d5-9305-903395523b99' }
        @{ plan = 'WIN10_ENT_LOC_F1'; id = 'e041597c-9c7f-4ed9-99b0-2663301576f7' }
        @{ plan = 'Virtualization Rights for Windows 10'; id = 'e7c91390-7625-45be-94e0-e16907e03118' }   # one of the three spellings in Microsoft's list; data has another
    ) {
        Edit-FakeState { param($s) foreach ($p in $s.subscribed_skus[0].servicePlans) { if ($p.servicePlanName -eq 'WIN10_PRO_ENT_SUB') { $p.servicePlanName = $plan; $p.servicePlanId = $id } } }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
    }
    It 'twin: the right name with another id does not count' {
        Edit-FakeState { param($s) foreach ($p in $s.subscribed_skus[0].servicePlans) { if ($p.servicePlanName -eq 'WIN10_PRO_ENT_SUB') { $p.servicePlanId = '00000000-0000-0000-0000-000000000001' } } }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'licence-missing'
    }
    It 'twin: none of the four refuses, and names all four' {
        Edit-FakeState { param($s) $s.subscribed_skus[0].servicePlans = @($s.subscribed_skus[0].servicePlans | Where-Object { $_.servicePlanName -ne 'WIN10_PRO_ENT_SUB' }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'licence-missing'
        ($r.output -replace '\s+', ' ') | Should -Match 'WIN10_PRO_ENT_SUB or Virtualization Rights for Windows 10 \(E3/E5\+VDA\) or WIN10_ENT_LOC_F1 or WINBIZ'
    }
    It 'twin: the operator outside the stamp-admin group refuses by name' {
        Edit-FakeState { param($s) foreach ($g in $s.groups) { if ($g.id -eq '22222222-2222-2222-2222-222222222222') { $g.members = @() } } }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'operator-not-stamp-admin'
    }
    It 'twin: a stamp-admin group id that does not exist refuses by name (a 404 is not an empty group)' {
        Set-TestValues -World $w -Changes @{ stamp_admin_group_id = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'stamp-admin-group-missing'
    }
    It 'twin: an existing policy carrying a stamp display name, with nothing stamped, refuses naming it' {
        $name = "stamp: $((Get-StampData 'ca-templates').templates['mfa-all-users'].display_name)"
        Edit-FakeState { param($s) $s.ca_policies = @(@{ id = 'ffffffff-0000-0000-0000-000000000001'; displayName = $name; state = 'enabled'; conditions = @{ users = @{ excludeGroups = @() } } }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'name-conflict'
        $r.output | Should -Match "conditional-access-policy 'stamp: "
    }
    It 'an existing Intune policy with a stamp name is a conflict too' {
        $name = "stamp: $((Get-StampData 'intune').compliance.display_name)"
        Edit-FakeState { param($s) $s.compliance_policies = @(@{ id = 'ffffffff-0000-0000-0000-000000000002'; displayName = $name; assignments = @() }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'intune-compliance'
    }
    It 'after apply, a re-plan sees the stamp''s own objects and does not call them conflicts' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'check skipped'
    }
    It 'apply and undo run the account guard before the typed confirmation' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.account.tenantId = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'wrong-tenant'
    }
}

Describe 'gate data (unit)' {
    It 'every required service plan and any-of plan in data names a Learn page and a service plan id' {
        $lic = $Gates.licences
        $lic.learn | Should -Match 'learn.microsoft.com'
        foreach ($k in $lic.required_service_plans.Keys) { $lic.required_service_plans[$k].service_plan_id | Should -Match '^[0-9a-f-]{36}$' }
        $other = $lic.required_service_plans.WIN10_PRO_ENT_SUB.instead
        $other.learn | Should -Match 'virtual-desktop/licensing'
        foreach ($k in $other.plans.Keys) { $other.plans[$k].service_plan_id | Should -Match '^[0-9a-f-]{36}$' }
        foreach ($k in $lic.any_of_service_plans.plans.Keys) { $lic.any_of_service_plans.plans[$k].service_plan_id | Should -Match '^[0-9a-f-]{36}$' }
        $lic.any_of_service_plans.learn | Should -Match 'licensing-fundamentals'
        @($lic.any_of_service_plans.plans.Keys) | Should -Contain 'AAD_PREMIUM_P2'
    }
    It 'the stamp names the gate compares come from the same data the modules render' {
        $names = @(Get-StampDisplayNames)
        $names.Count | Should -BeGreaterThan 4
        @($names | Where-Object { $_.kind -eq 'authentication-strength' }).Count | Should -Be 1
    }
}

Describe 'Read-SignedInAccount: only the CLI''s own "nobody" is out' {
    It '<why>: <state>' -ForEach @(
        @{ why = 'the CLI says nobody is signed in'; reason = 'operator-not-signed-in'; state = 'out' }
        @{ why = 'the CLI is missing'; reason = 'az-cli-missing'; state = 'unread' }
        @{ why = 'the CLI wrote something else'; reason = 'az-cli-output'; state = 'unread' }
    ) {
        $client = [pscustomobject]@{ why = $reason }
        $client | Add-Member ScriptMethod AccountShow { throw (New-Refusal $this.why 'refused: made up') }
        (Read-SignedInAccount -Client $client).state | Should -Be $state
    }
}
