# The workstation (lib/Workstation.ps1): the desktop's device in its group and its policies on it (A), the redirections named
# and read back (B), the disk read from the live virtual machine and the plan's refusal (C). Kinds: end-to-end through
# stamp.ps1 on the fakes unless a test says unit or live client (the real client over a scripted answer).
# Each twin (the mutant a test fails on) is listed with its failing line in the pull request's checks.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    . (Join-Path $PSScriptRoot 'LiveClientsConstants.ps1')
    $script:Rules = Get-StampData 'workstation'
    $script:Avd = Get-StampData 'avd'
    $script:Intune = Get-StampData 'intune'
    $script:PolicyCount = @(Get-StampDisplayNames | Where-Object { $_.kind -in 'intune-compliance', 'intune-catalog' }).Count   # the stamp's Intune policies, from data
    $script:ApplyTyped = @($Typed.apply)
    $script:UndoTyped = @([string] (Get-StampData 'confirmations').phrases.undo)
    $script:VmName = [string] $script:Avd.session_host.vm_name
    $script:GroupId = '33333333-3333-3333-3333-333333333333'
    $script:DeviceObjectId = 'de01de01-0000-4000-8000-000000000001'   # the fake device's DIRECTORY object id
    $script:DeviceId = '55555555-5555-5555-5555-555555555555'         # its deviceId: another value
    $script:LeftOut = @('bitLockerEnabled', 'storageRequireEncryption', 'passwordRequired', 'passwordBlockSimple', 'passwordRequiredType', 'passwordMinimumCharacterSetCount', 'passwordMinimumLength', 'passwordMinutesOfInactivityBeforeLock', 'passwordExpirationDays', 'passwordPreviousPasswordBlockCount', 'passwordRequiredToUnlockFromIdle')
    function Get-Calls { @((Read-FakeState).calls) }
    function Get-CallsSince { param([int] $Index) @((Read-FakeState).calls | Select-Object -Skip $Index) }
    function Invoke-PlanApply { param($World) $p = Invoke-Stamp -Verb plan -Values $World.values; $a = Invoke-Stamp -Verb apply -Values $World.values -Typed $script:ApplyTyped; [ordered]@{ plan = $p; apply = $a } }
    function Get-Record { param($World) Get-Content -LiteralPath (Join-Path $World.state 'current.json') -Raw | ConvertFrom-Json -AsHashtable }
    function Get-PlanRecordPath { param($World) (Get-ChildItem -LiteralPath (Join-Path $World.state 'plans') -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc, Name | Select-Object -Last 1).FullName }
    function Get-Card { param($World) (Get-LatestReadback $World).card }
    function Get-CardRow { param($World, [string] $Id) @((Get-Card $World).rows | Where-Object { $_.id -eq $Id })[0] }
    function Get-Object { param($World, [string] $Type) @((Get-LatestReadback $World).objects | Where-Object { $_.type -eq $Type }) }
    function Get-AssignedCount {
        $s = Read-FakeState
        @(@($s.compliance_policies) + @($s.configuration_policies) | Where-Object { @($_.assignments).Count -eq 1 -and [string] $_.assignments[0].target.groupId -eq $script:GroupId }).Count
    }
    function Get-DeviceGroupMembers { @(@((Read-FakeState).groups | Where-Object { $_.id -eq $script:GroupId })[0].members) }
    function New-StampedWorld {
        return New-StampedTestWorld   # built once for this file, put back for each test
    }
}

Describe 'B: every device redirection is named, not left to a default' {
    BeforeAll {
        $script:Page = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures' 'rdp-device-redirection.2026-11-17.json') -Raw | ConvertFrom-Json -AsHashtable
        $script:Rdp = $script:Avd.rdp_properties
    }
    It 'B1 (unit): data covers the list on Learn''s page (the fixture, with the page''s date): every property is a redirection or named as none' {
        [string] $Page.page_updated | Should -Be '2026-11-17'
        @($Page.device_redirection).Count | Should -Be 16
        $named = @($Rdp.device_redirection | ForEach-Object { [string] $_.name }) + @($Rdp.not_a_redirection.properties | ForEach-Object { [string] $_.name })
        @($named | Sort-Object) | Should -Be @($Page.device_redirection | Sort-Object)
        @($named | Group-Object | Where-Object { $_.Count -gt 1 }).Count | Should -Be 0
        foreach ($p in $Rdp.not_a_redirection.properties) { [string] $p.why | Should -Not -BeNullOrEmpty -Because $p.name }
    }
    It 'B1 (unit): off is off; the two that are on are on by choice; nothing else is on' {
        $byName = @{}; foreach ($p in $Rdp.device_redirection) { $byName[[string] $p.name] = $p }
        foreach ($n in 'redirectclipboard', 'redirectprinters', 'redirectsmartcards', 'redirectcomports', 'redirectlocation', 'audiocapturemode') { "$($byName[$n].type):$($byName[$n].value)" | Should -Be 'i:0' -Because $n; $byName[$n].state | Should -Be 'off'; $byName[$n].send | Should -BeTrue }
        foreach ($n in 'drivestoredirect', 'usbdevicestoredirect', 'camerastoredirect', 'devicestoredirect') { "$($byName[$n].type):$($byName[$n].value)" | Should -Be 's:' -Because $n; $byName[$n].state | Should -Be 'off'; $byName[$n].send | Should -BeTrue }
        "$($byName.redirectwebauthn.type):$($byName.redirectwebauthn.value)" | Should -Be 'i:1'
        "$($byName.audiomode.type):$($byName.audiomode.value)" | Should -Be 'i:0'
        @($Rdp.device_redirection | Where-Object { $_.state -eq 'on-by-choice' } | ForEach-Object { [string] $_.what } | Sort-Object) | Should -Be @('security keys', 'sound')
        @($Rdp.device_redirection | Where-Object { $_.state -notin @('off', 'on-by-choice', 'not-documented') }).Count | Should -Be 0
        (Get-StampData 'connect').card.redirections.closed.text | Should -Be 'Closed at the host pool, webcam and microphone too. Only security keys and sound cross'
    }
    It 'B2 (unit): a text property is sent as none only with Learn''s own words for none; one Learn gives no value for is not sent and says why' {
        foreach ($p in @($Rdp.device_redirection | Where-Object { $_.type -eq 's' })) {
            if ($p.send) { [string] $p.value | Should -Be '' -Because $p.name; [string] $p.learn_quote | Should -Match "Don't redirect any|disables (camera redirection|redirection of plug and play devices)" -Because $p.name }
            else { $p.state | Should -Be 'not-documented' -Because $p.name; [string] $p.why_not_sent | Should -Match 'No value is guessed' -Because $p.name; [string] $p.unsent_effect | Should -BeIn @('open', 'not-known') }
        }
        @($Rdp.device_redirection | Where-Object { -not $_.send } | ForEach-Object { [string] $_.name } | Sort-Object).Count | Should -Be 0 -Because 'Learn names the empty value for every one of them'
        foreach ($p in $Rdp.device_redirection) { [string] $p.learn | Should -Match '^https://learn\.microsoft\.com/'; [string] $p.learn_quote | Should -Not -BeNullOrEmpty }
    }
    It 'B3 (unit): the comparison is property by property, in any order' {
        $live = Get-FakeRdpPropertyString
        (Compare-RdpProperties -Live $live).ok | Should -BeTrue
        $shuffled = (@($live.TrimEnd(';') -split ';') | Sort-Object -Descending) -join ';'
        (Compare-RdpProperties -Live $shuffled).ok | Should -BeTrue
        (Compare-RdpProperties -Live $live.Replace('redirectclipboard:i:0;', '')).missing | Should -Be @('redirectclipboard')
        (Compare-RdpProperties -Live $live.Replace('redirectclipboard:i:0', 'redirectclipboard:i:1')).different | Should -Be @('redirectclipboard')
        (Compare-RdpProperties -Live $live.Replace('drivestoredirect:s:', 'drivestoredirect:s:*')).different | Should -Be @('drivestoredirect')
        foreach ($n in 'camerastoredirect', 'devicestoredirect') {
            $live | Should -Match "(^|;)${n}:s:;"
            (Compare-RdpProperties -Live $live.Replace(";${n}:s:;", ";")).missing | Should -Be @($n)
            (Compare-RdpProperties -Live $live.Replace(";${n}:s:;", ";${n}:s:*;")).different | Should -Be @($n)
        }
        (Compare-RdpProperties -Live ($live + 'somethingnew:s:*;')).unexpected | Should -Be @('somethingnew')
        (Compare-RdpProperties -Live ($live + 'keyboardhook:i:2;')).ok | Should -BeTrue   # named in data as not a redirection: never judged
        (Compare-RdpProperties -Live '').ok | Should -BeFalse
        (Compare-RdpProperties -Live $null).missing.Count | Should -Be (@($Rdp.values).Count + @($Rdp.device_redirection | Where-Object { $_.send }).Count)
    }
    Context 'on a stamped desktop' {
        BeforeAll { $script:w = New-StampedWorld; $script:Sent = [string] (Read-FakeState).host_pool_rdp }
        AfterEach { $sent = $script:Sent; Edit-FakeState { param($s) $s.host_pool_rdp = $sent; $s.host_pool_read_throws = $false } }
        It 'B3: read-back says OK when the live string is data''s' {
            $r = Invoke-Stamp -Verb readback -Values $w.values
            $r.exit | Should -Be 0 -Because $r.output
            @(Get-Object $w 'redirections')[0].state | Should -Be 'OK'
        }
        It 'B3 twin: one property removed from the live string is MISSING' {
            Edit-FakeState { param($s) $s.host_pool_rdp = ([string] $s.host_pool_rdp).Replace('redirectsmartcards:i:0;', '') }
            $r = Invoke-Stamp -Verb readback -Values $w.values
            $r.exit | Should -Be 2
            (Get-LatestReadback $w).refusal | Should -Be 'readback-missing'
            @(Get-Object $w 'redirections')[0].state | Should -Be 'MISSING'
            $r.output | Should -Match 'read-back redirections: .*missing 1 \(redirectsmartcards\)'
        }
        It 'B3 twin: one value changed in the live string is MISSING' {
            Edit-FakeState { param($s) $s.host_pool_rdp = ([string] $s.host_pool_rdp).Replace('redirectclipboard:i:0', 'redirectclipboard:i:1') }
            $r = Invoke-Stamp -Verb readback -Values $w.values
            $r.exit | Should -Be 2
            @(Get-Object $w 'redirections')[0].state | Should -Be 'MISSING'
            $r.output | Should -Match 'different 1 \(redirectclipboard\)'
        }
        It 'B3: a host pool that cannot be read is not OK' {
            Edit-FakeState { param($s) $s.host_pool_read_throws = $true }
            (Invoke-Stamp -Verb readback -Values $w.values).exit | Should -Not -Be 0
        }
        It 'B3: status has ONE row for it, and it says that the webcam and the microphone are closed too' {
            $r = Invoke-Stamp -Verb status -Values $w.values
            $r.exit | Should -Be 0 -Because $r.output
            $row = Get-CardRow $w 'redirections'
            $row.value | Should -Be 'closed'
            $row.text | Should -Be 'Closed at the host pool, webcam and microphone too. Only security keys and sound cross'
            @((Get-Card $w).rows | Where-Object { $_.id -eq 'redirections' }).Count | Should -Be 1
        }
        It 'B3: a desktop the earlier version built: status names the two that are not closed yet, until the next build' {
            Edit-FakeState { param($s) $s.host_pool_rdp = ([string] $s.host_pool_rdp).Replace(';camerastoredirect:s:;devicestoredirect:s:;', ';') }
            (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
            (Get-CardRow $w 'redirections').value | Should -Be 'changed'
            (Get-CardRow $w 'redirections').text | Should -Be 'Not as the stamp set it: webcams, phones and cameras as storage'
        }
        It 'B3: status says what was changed when the live string is not data''s, and no evidence when it was not read' {
            Edit-FakeState { param($s) $s.host_pool_rdp = ([string] $s.host_pool_rdp).Replace('redirectclipboard:i:0', 'redirectclipboard:i:1').Replace('drivestoredirect:s:;', '') }
            (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
            (Get-CardRow $w 'redirections').value | Should -Be 'changed'
            (Get-CardRow $w 'redirections').text | Should -Be 'Not as the stamp set it: drives, clipboard'
            Edit-FakeState { param($s) $s.host_pool_read_throws = $true }
            (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
            (Get-CardRow $w 'redirections').value | Should -Be 'no-evidence'
        }
    }
}

Describe 'A: the VM in its group, and its policies on it' {
    Context 'apply ends with the workstation step' {
        BeforeAll { $script:w = New-TestWorld; $script:r = Invoke-PlanApply $w }
        It 'A1, A3, A4: the group holds the VM, by its directory object id, and every policy is assigned and read back' {
            $r.apply.exit | Should -Be 0 -Because $r.apply.output
            Get-DeviceGroupMembers | Should -Be @($DeviceObjectId)
            Get-AssignedCount | Should -Be $PolicyCount
            (Get-LatestReadback $w).counts.intune_policies_assigned | Should -Be $PolicyCount
            (Get-LatestReadback $w).counts.intune_policies_not_ok | Should -Be 0
            $r.apply.output | Should -Match ([regex]::Escape($Rules.lines.done))
        }
        It 'A3 twin (deviceId sent instead of id): the member reference is the directory object id' {
            Get-Calls | Should -Contain "POST groups/$GroupId/members/`$ref $DeviceObjectId"
            @(Get-Calls | Where-Object { $_ -like "POST groups/$GroupId/members/*" -and $_ -like "*$DeviceId" }).Count | Should -Be 0
            Get-DeviceGroupMembers | Should -Not -Contain $DeviceId
        }
        It 'A4 twin (the assignment before the group): the device is in the group before the first policy is assigned' {
            $calls = @(Get-Calls)
            $group = @(0..($calls.Count - 1) | Where-Object { $calls[$_] -like "POST groups/$GroupId/members/*" })[0]
            $assign = @(0..($calls.Count - 1) | Where-Object { $calls[$_] -like 'POST deviceManagement/*/assign*' })[0]
            $group | Should -Not -BeNullOrEmpty
            $group | Should -BeLessThan $assign
        }
        It 'A1, N2: it runs after the record says applied and after the state account is closed; the record is on this machine' {
            $rec = Get-Record $w
            $rec.state | Should -Be 'applied'
            $rec[[string] $Rules.record_key] | Should -BeTrue
            $reads = @((Read-FakeState).device_reads)
            $reads.Count | Should -BeGreaterThan 0
            # the plan gate reads devices too (before any rule is opened); the workstation's read is the last one
            $reads[-1].open_rules | Should -Be 0
            $reads[-1].public_network_access | Should -Be 'Disabled'
            [string] $Rules.record_where | Should -Match 'on this machine only'
        }
        It 'A5, A5 twin (read-back still expecting unassigned): read-back expects the assignments and the device in its group' {
            $rb = Invoke-Stamp -Verb readback -Values $w.values
            $rb.exit | Should -Be 0 -Because $rb.output
            @((Get-LatestReadback $w).objects | Where-Object { $_.state -eq 'MISSING' }).Count | Should -Be 0
            @(Get-Object $w 'device-group-member')[0].state | Should -Be 'OK'
            $rb.output | Should -Match "expected assignment group $GroupId"
        }
        It 'A1: run twice, no second write' {
            $n = @(Get-Calls).Count
            $again = Invoke-Stamp -Verb workstation -Values $w.values
            $again.exit | Should -Be 0 -Because $again.output
            @(Get-CallsSince $n | Where-Object { $_ -like 'POST *' }).Count | Should -Be 0
            $again.output | Should -Match ([regex]::Escape($Rules.lines.group_already))
            $again.output | Should -Match 'already assigned to the device group; nothing written'
            Get-DeviceGroupMembers | Should -Be @($DeviceObjectId)
        }
        It 'A5: a plain apply keeps them (no second write), and the record still says so' {
            $n = @(Get-Calls).Count
            $r2 = Invoke-PlanApply $w
            $r2.apply.exit | Should -Be 0 -Because $r2.apply.output
            @(Get-CallsSince $n | Where-Object { $_ -like 'POST groups/*' -or $_ -like 'POST deviceManagement/*' }).Count | Should -Be 0
            Get-AssignedCount | Should -Be $PolicyCount
            (Get-Record $w)[[string] $Rules.record_key] | Should -BeTrue
        }
        It 'status: the policies row says they are on this desktop' {
            (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
            (Get-CardRow $w 'policies').value | Should -Be 'on'
            (Get-CardRow $w 'policies').text | Should -Be "On this desktop ($PolicyCount of $PolicyCount)"
        }
        It 'A5: undo after it removes the assignments as before, and the record is gone' {
            $u = Invoke-Stamp -Verb undo -Values $w.values -Typed $UndoTyped
            $u.exit | Should -Be 0 -Because $u.output
            $s = Read-FakeState
            @($s.compliance_policies).Count | Should -Be 0
            @($s.configuration_policies).Count | Should -Be 0
            @(Get-Calls | Where-Object { $_ -like 'POST deviceManagement/*/assign 0' }).Count | Should -Be $PolicyCount
            Test-Path -LiteralPath (Join-Path $w.state 'current.json') | Should -BeFalse
        }
    }
    It 'A2, N2: the device arrives on the third poll; nothing is open while it waits' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.device_hidden_reads = 2; $s.device_reads = @() }
        $n = @(Get-Calls).Count
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $reads = @((Read-FakeState).device_reads)
        @($reads | ForEach-Object { [int] $_.answered }) | Should -Be @(0, 0, 1)
        foreach ($read in $reads) { $read.open_rules | Should -Be 0; $read.public_network_access | Should -Be 'Disabled' }
        @(Get-CallsSince $n | Where-Object { $_ -eq "sleep $($Rules.device_wait.poll_seconds)" }).Count | Should -Be 2
        $a.output | Should -Match 'the desktop''s device is registered \(after 3 read\(s\)\)'
        Get-DeviceGroupMembers | Should -Be @($DeviceObjectId)
    }
    It 'A1, A2: no device at the cap: workstation-device-missing, exit 2, the desktop is there, and stamp workstation finishes it later' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.device_hidden_reads = 100000; $s.device_reads = @() }
        $n = @(Get-Calls).Count
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 2 -Because $a.output
        (Get-LatestReadback $w).refusal | Should -Be 'workstation-device-missing'
        $a.output | Should -Match ([regex]::Escape('the desktop is there, its policies are not on it yet: run stamp workstation'))
        $polls = [int] $Rules.device_wait.cap_minutes * 60 / [int] $Rules.device_wait.poll_seconds
        $polls | Should -Be 30   # 15 minutes
        @(Get-CallsSince $n | Where-Object { $_ -eq "sleep $($Rules.device_wait.poll_seconds)" }).Count | Should -Be $polls
        $reads = @((Read-FakeState).device_reads)
        $reads.Count | Should -Be ($polls + 1)
        @($reads | Where-Object { [int] $_.open_rules -ne 0 -or [string] $_.public_network_access -ne 'Disabled' }).Count | Should -Be 0   # N2: closed for the whole wait
        $rec = Get-Record $w
        $rec.state | Should -Be 'applied'
        $rec.Contains([string] $Rules.record_key) | Should -BeFalse
        (Read-FakeState).vm | Should -Not -BeNullOrEmpty
        Get-AssignedCount | Should -Be 0
        @(Get-DeviceGroupMembers).Count | Should -Be 0
        # read-back with a record that has no key still expects unassigned
        (Invoke-Stamp -Verb readback -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.device_hidden_reads = 0 }
        $later = Invoke-Stamp -Verb workstation -Values $w.values
        $later.exit | Should -Be 0 -Because $later.output
        Get-AssignedCount | Should -Be $PolicyCount
        (Get-Record $w)[[string] $Rules.record_key] | Should -BeTrue
    }
    It 'a policy that Intune does not list: refused by name, nothing assigned or recorded; twin: one that is only late is waited for' {
        $w = New-StampedWorld
        $rule = "stamp: $($Intune.updates.display_name)"
        foreach ($c in @(@{ reads = 1000; exit = 2 }, @{ reads = 2; exit = 0 })) {
            Edit-FakeState { param($s) $s['compliance_hidden'] = @{ name = $rule; reads = $c.reads }; foreach ($p in @($s.compliance_policies) + @($s.configuration_policies)) { $p.assignments = @() } }
            $rec = Get-Record $w; $rec.Remove([string] $Rules.record_key); $rec | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $w.state 'current.json') -Encoding utf8
            $r = Invoke-Stamp -Verb workstation -Values $w.values
            $r.exit | Should -Be $c.exit -Because $r.output
            if ($c.exit -eq 2) {
                (Get-LatestReadback $w).refusal | Should -Be 'workstation-policies-missing'
                ($r.output -replace '\s+', ' ') | Should -Match ([regex]::Escape($rule))
                Get-AssignedCount | Should -Be 0
                (Get-Record $w).Contains([string] $Rules.record_key) | Should -BeFalse
            } else { Get-AssignedCount | Should -Be $PolicyCount; (Get-Record $w)[[string] $Rules.record_key] | Should -BeTrue }
        }
    }
    It 'A2: a leftover device with the same name: workstation-device-ambiguous, says how many, writes nothing' {
        $w = New-StampedWorld
        Edit-FakeState { param($s)
            $s.devices = @($s.devices) + @([ordered]@{ id = 'de02de02-0000-4000-8000-000000000002'; deviceId = '56565656-5656-5656-5656-565656565656'; displayName = (Get-FakeVmName); trustType = 'AzureAd'; operatingSystem = 'Windows' })
            foreach ($g in $s.groups) { if ($g.id -eq '33333333-3333-3333-3333-333333333333') { $g.members = @() } } }
        $n = @(Get-Calls).Count
        $r = Invoke-Stamp -Verb workstation -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'workstation-device-ambiguous'
        $r.output | Should -Match "refused: 2 Microsoft Entra devices are named $VmName"
        @(Get-CallsSince $n | Where-Object { $_ -like 'POST *' }).Count | Should -Be 0
        @(Get-DeviceGroupMembers).Count | Should -Be 0
    }
    It 'A3: another member came into the group after the build: refused by name before the first write, and never removed' {
        $w = New-StampedWorld
        Edit-FakeState { param($s) foreach ($g in $s.groups) { if ($g.id -eq '33333333-3333-3333-3333-333333333333') { $g.members = @('0e0e0e0e-0000-4000-8000-00000000000e') } } }
        $n = @(Get-Calls).Count
        $r = Invoke-Stamp -Verb workstation -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'workstation-group-others'
        @(Get-CallsSince $n | Where-Object { $_ -like 'POST *' }).Count | Should -Be 0
        @(Get-DeviceGroupMembers) | Should -Be @('0e0e0e0e-0000-4000-8000-00000000000e')
    }
    It 'A1: nothing stamped, or an apply that did not finish, refuses by name' {
        $w = New-TestWorld
        $r = Invoke-Stamp -Verb workstation -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'nothing-stamped'
        $w2 = New-StampedWorld
        $rec = Get-Record $w2; $rec.state = 'applying'; $rec | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $w2.state 'current.json') -Encoding utf8
        $r2 = Invoke-Stamp -Verb workstation -Values $w2.values
        $r2.exit | Should -Be 2
        (Get-LatestReadback $w2).refusal | Should -Be 'apply-incomplete'
    }
    It 'A4: an assignment the service ignores is refused by name and not recorded' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.assign_ignored = $true }
        $r = Invoke-PlanApply $w
        $r.apply.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'intune-assign-readback'
        (Get-Record $w).Contains([string] $Rules.record_key) | Should -BeFalse
    }
    It 'B2: a password setting that is still on has its OWN refusal, names the setting, never says "not assigned", and the bundle is kept' {
        $w = New-StampedWorld
        Edit-FakeState { param($s) foreach ($p in $s.compliance_policies) { $p['passwordMinimumLength'] = 0 } }
        $r = Invoke-Stamp -Verb workstation -Values $w.values
        $r.exit | Should -Be 2
        $rb = Get-LatestReadback $w
        $rb.refusal | Should -Be 'intune-settings-readback'
        $r.output | Should -Match 'refused: 1 Intune setting\(s\) are not as the stamp''s data says: passwordMinimumLength\.'
        $r.output | Should -Match 'running stamp workstation again does not help'
        $r.output | Should -Not -Match 'do not read back assigned'
        $dir = Join-Path $w.state 'bundles' $rb.run_id
        Get-Content -LiteralPath (Join-Path $dir 'log.txt') -Raw | Should -Match '\(left out of this bundle: secret-word\)'
        Test-RunBundle -Dir $dir | Should -Be 0
    }
    It 'B2: a settings-catalog value that differs is the settings refusal too, with the policy''s name' {
        $w = New-StampedWorld
        Edit-FakeState { param($s) $s.configuration_policies[0].settings = @() }
        $r = Invoke-Stamp -Verb workstation -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'intune-settings-readback'
        $r.output | Should -Match 'setting count 0 vs'
    }
    It 'B2: enforce says the same, and that Security Defaults stays as it is' {
        $w = New-StampedWorld
        Edit-FakeState { param($s) foreach ($p in $s.compliance_policies) { $p['passwordMinimumLength'] = 0 } }
        $e = Invoke-Stamp -Verb enforce -Values $w.values -Typed @([string] (Get-StampData 'confirmations').phrases.enforce)
        $e.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'intune-settings-readback'
        $e.output | Should -Match 'passwordMinimumLength'
        $e.output | Should -Match 'Security Defaults stays as it is'
    }
    It 'S1: the listing does not show the device yet though it is a member: Graph''s "already exist" goes on to the read-back' {
        $w = New-StampedWorld
        Edit-FakeState { param($s) $s.member_listing_lag = 2 }
        $r = Invoke-Stamp -Verb workstation -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match ([regex]::Escape($Rules.lines.group_already))
        @(Get-DeviceGroupMembers | Where-Object { $_ -eq $DeviceObjectId }).Count | Should -Be 1
    }
    It 'S1 twin: another 400 is still a refusal' {
        $wrong = [pscustomobject]@{}; $wrong | Add-Member ScriptMethod Invoke { throw (New-Refusal 'http-400' 'refused: answered 400 Request_BadRequest: something else') }
        $graph = [pscustomobject]@{}; $graph | Add-Member ScriptMethod ListGroupMembers { @() }
        { Add-WorkstationDeviceToGroup -Clients @{ graph = $graph; bootstrap = $wrong; clock = (New-FakeClients).clock } -GroupId $GroupId -DeviceObjectId $DeviceObjectId } | Should -Throw '*something else*'
    }
    It 'A4 twin (enforce using its own copy): the assignment is ONE function, and enforce calls it' {
        $enforce = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'gates' 'Enforce.ps1') -Raw
        $enforce | Should -Not -Match 'AssignCompliancePolicy|AssignConfigurationPolicy'
        $enforce | Should -Match 'Set-StampIntuneAssignments -Graph \$graph -GroupId \$deviceGroup'
        $withGroupTarget = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'lib') -Recurse -Filter '*.ps1' | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match 'assignment\.target_type[\s\S]{0,400}groupId\s*=' } | ForEach-Object { $_.Name })
        $withGroupTarget | Should -Be @('Workstation.ps1')
        ([regex]::Matches((Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'Workstation.ps1') -Raw), '(?m)^function Set-StampIntuneAssignments\b')).Count | Should -Be 1
    }
}

Describe 'A6, N1: a setting that is left out is OFF on the live policy' {
    It 'A6 (unit): data leaves out BitLocker, storage encryption and every password setting for personal-research, each with its reason; customer-enclave keeps all' {
        @(Get-ComplianceLeftOut -ProfileName 'personal-research') | Should -Be @($LeftOut | Sort-Object)
        @(Get-ComplianceLeftOut -ProfileName 'customer-enclave').Count | Should -Be 0
        @(Get-ComplianceLeftOut -ProfileName '').Count | Should -Be 0
        @($Intune.compliance.settings.Keys | Where-Object { $_ -like 'password*' } | Sort-Object) | Should -Be @($LeftOut | Where-Object { $_ -like 'password*' } | Sort-Object)
        foreach ($k in $LeftOut) { [string] $Intune.compliance.left_out.profiles['personal-research'][$k].reason | Should -Match 'learn\.microsoft\.com' -Because $k }
        [string] $Intune.compliance.left_out.profiles['personal-research'].bitLockerEnabled.reason | Should -Match 'virtual machines'
        [string] $Intune.compliance.left_out.profiles['personal-research'].passwordRequired.reason | Should -Match 'change their password at the next sign-in'
    }
    It 'A6 (unit): off is absent, null, false or deviceDefault, by type; 0, true and the text False are not off' {
        Test-ComplianceSettingOff -Value $null | Should -BeTrue
        Test-ComplianceSettingOff -Value $false | Should -BeTrue
        Test-ComplianceSettingOff -Value 'deviceDefault' | Should -BeTrue
        foreach ($v in $true, 0, 14, 'False', 'alphanumeric', '') { Test-ComplianceSettingOff -Value $v | Should -BeFalse -Because "[$v]" }
    }
    It 'A6: a new policy for personal-research holds none of them, and read-back says OK' {
        $w = New-StampedWorld
        $policy = @((Read-FakeState).compliance_policies)[0]
        foreach ($k in $LeftOut) { $policy.Contains($k) | Should -BeFalse -Because $k }
        $policy.secureBootEnabled | Should -BeTrue
        $rb = Invoke-Stamp -Verb readback -Values $w.values
        $rb.exit | Should -Be 0 -Because $rb.output
        $rb.output | Should -Match '11 setting\(s\) left out for this profile, 0 of them still on'
    }
    It 'N1 twin: a live policy with bitLockerEnabled true and the key left out is MISSING, and says which' {
        $w = New-StampedWorld
        Edit-FakeState { param($s) foreach ($p in $s.compliance_policies) { $p['bitLockerEnabled'] = $true } }
        $rb = Invoke-Stamp -Verb readback -Values $w.values
        $rb.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'readback-missing'
        @(Get-Object $w 'intune-compliance')[0].state | Should -Be 'MISSING'
        $rb.output | Should -Match '1 of them still on \(bitLockerEnabled\)'
    }
    It 'N1: a stamp that is already there (the policy holds every setting): the plan shows a delete and a create, apply replaces it, and it is assigned again' {
        $w = New-StampedWorld
        $newAddress = (Get-FakeTerraformAddresses -State (Read-FakeState)).compliance
        $oldAddress = 'module.intune.msgraph_resource.compliance["full"]'
        $newAddress | Should -Not -Be $oldAddress
        # the stamp as the version before this one left it: the full policy, under the full key, with BitLocker and the passwords on
        Edit-FakeState { param($s)
            $s.tf_state = @($s.tf_state | ForEach-Object { if ($_ -like 'module.intune.msgraph_resource.compliance*') { 'module.intune.msgraph_resource.compliance["full"]' } else { $_ } })
            $d = Get-StampData 'intune'
            foreach ($p in $s.compliance_policies) { foreach ($k in $d.compliance.settings.Keys) { $p[$k] = $d.compliance.settings[$k].default } } }
        $oldId = [string] @((Read-FakeState).compliance_policies)[0].id
        (Invoke-Stamp -Verb readback -Values $w.values).exit | Should -Be 2   # still on: MISSING until it is replaced
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $plan = Get-Content -LiteralPath (Get-PlanRecordPath $w) -Raw | ConvertFrom-Json -AsHashtable
        @($plan.changes | ForEach-Object { "$($_.address) $($_.action)" }) | Should -Contain "$oldAddress delete"
        @($plan.changes | ForEach-Object { "$($_.address) $($_.action)" }) | Should -Contain "$newAddress create"
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $a.output | Should -Match ([regex]::Escape("$oldAddress")) # named before the typed confirmation, with the plan
        $policies = @((Read-FakeState).compliance_policies | Where-Object { $_.displayName -ceq "stamp: $($Intune.compliance.display_name)" })
        $policies.Count | Should -Be 1
        [string] $policies[0].id | Should -Not -Be $oldId
        foreach ($k in $LeftOut) { $policies[0].Contains($k) | Should -BeFalse -Because $k }
        Get-AssignedCount | Should -Be $PolicyCount
        $rb = Invoke-Stamp -Verb readback -Values $w.values
        $rb.exit | Should -Be 0 -Because $rb.output
    }
}

Describe 'C: the disk' {
    It 'C1: read-back and status read encryption at host from the live virtual machine' {
        $w = New-StampedWorld
        (Invoke-Stamp -Verb readback -Values $w.values).exit | Should -Be 0
        @(Get-Object $w 'encryption-at-host')[0].state | Should -Be 'OK'
        (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
        (Get-CardRow $w 'disk').value | Should -Be 'encrypted-at-host'
        (Get-CardRow $w 'disk').text | Should -Be 'Encrypted at the host'
    }
    It 'C1 twin (read-back from the plan and not from the VM): the plan says on, the virtual machine says off: MISSING' {
        $w = New-StampedWorld
        (Get-Content -LiteralPath (Get-PlanRecordPath $w) -Raw | ConvertFrom-Json -AsHashtable).encryption_at_host | Should -BeTrue
        Edit-FakeState { param($s) $s.vm.encryption_at_host = $false }
        $rb = Invoke-Stamp -Verb readback -Values $w.values
        $rb.exit | Should -Be 2
        @(Get-Object $w 'encryption-at-host')[0].state | Should -Be 'MISSING'
        $rb.output | Should -Match 'encryption at host is OFF on the virtual machine'
        (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
        (Get-CardRow $w 'disk').value | Should -Be 'not-encrypted-at-host'
    }
    It 'C1: not read is not OK' {
        $w = New-StampedWorld
        Edit-FakeState { param($s) $s.vm_read_throws = $true }
        (Invoke-Stamp -Verb readback -Values $w.values).exit | Should -Not -Be 0
        (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
        (Get-CardRow $w 'disk').value | Should -Be 'no-evidence'
    }
    It 'C2, C2 twin (the plan going on with the feature missing): <state> refuses encryption-at-host-not-registered and plans nothing' -ForEach @(@{ state = 'NotRegistered' }, @{ state = 'Unregistered' }, @{ state = 'Pending' }) {
        $w = New-TestWorld
        $st = $state
        Edit-FakeState { param($s) $s.features['Microsoft.Compute/EncryptionAtHost'] = $st; $s.feature_registering_reads = -1 }
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 2 -Because $p.output
        (Get-LatestReadback $w).refusal | Should -Be 'encryption-at-host-not-registered'
        $p.output | Should -Match "reads $state, not Registered\. Run stamp bootstrap"
        @(Get-Calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 0
    }
    It 'C3: a desktop built without it: the plan says what turning it on does, apply says it again before the yes, and the desktop is the same one' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $path = Get-PlanRecordPath $w
        $rec = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
        $rec['encryption_at_host'] = $false; $rec | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath $path -Encoding utf8   # a desktop from before the feature was registered
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 0
        $vmId = [string] (Read-FakeState).vm.vm_id
        (Read-FakeState).vm.encryption_at_host | Should -BeFalse
        $line = [string] $Avd.encryption_at_host.plan_line_turning_on
        $line | Should -Match 'stopped \(deallocated\), changed, and started again'
        $line | Should -Match 'It stays the same desktop: nothing saved on it is lost'
        [string] $Avd.encryption_at_host.turn_on_source | Should -Match 'terraform-provider-azurerm/blob/v5\.16\.0/.*r_update\.go'
        [string] $Avd.encryption_at_host.turn_on_source | Should -Match 'shouldDeallocate = true'
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $p.output | Should -Match ([regex]::Escape($line))
        (Get-Content -LiteralPath (Get-PlanRecordPath $w) -Raw | ConvertFrom-Json -AsHashtable).disk_note | Should -Be $line
        @((Get-Content -LiteralPath (Get-PlanRecordPath $w) -Raw | ConvertFrom-Json -AsHashtable).notes) | Should -Be @($line)   # what the page shows
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $lines = @($a.lines | ForEach-Object { [string] $_ })
        $note = @(0..($lines.Count - 1) | Where-Object { $lines[$_] -like "*plan summary*$line*" })[0]
        $changed = @(0..($lines.Count - 1) | Where-Object { $lines[$_] -like '*module.avd.azurerm_windows_virtual_machine.session_host*update*' })
        $note | Should -Not -BeNullOrEmpty
        $changed.Count | Should -BeGreaterThan 0
        $note | Should -BeLessThan $changed[-1]   # said before the change is made
        (Read-FakeState).vm.encryption_at_host | Should -BeTrue
        [string] (Read-FakeState).vm.vm_id | Should -Be $vmId
        # and a desktop that has it gets no such line
        (Invoke-Stamp -Verb plan -Values $w.values).output | Should -Not -Match 'built without encryption at host'
    }
    It 'C4 (unit): every size in data is a current general-purpose v5 size; the per-size support read needs a subscription' {
        foreach ($size in @($Avd.vm_sizes.allowed)) { $size | Should -Match '^Standard_D(2|4|8)a?s_v5$' }
        [string] $Avd.vm_sizes.encryption_at_host_support | Should -Match 'EncryptionAtHostSupported'
    }
}

Describe 'Live-only lines: every live client function this change adds or calls anew, through the real client over a scripted answer' {
    BeforeAll {
        $script:ArmRoot = "/subscriptions/$S/resourceGroups/rg-stamp-example/providers"
        $script:HostPool = "$ArmRoot/Microsoft.DesktopVirtualization/hostPools/stamp-hp"
        function New-Wire {
            # Routes: ordered @{ match = 'METHOD url' with * wildcards; reply = response or scriptblock(request, hit number) }.
            param([object[]] $Routes)
            $rec = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Hits = @{}; Routes = $Routes }
            $rec | Add-Member ScriptProperty Transport {
                $self = $this
                { param($Request)
                    $self.Calls.Add([pscustomobject]@{ method = [string] $Request.method; url = [string] $Request.url; body = $Request.body })
                    $key = "$($Request.method) $($Request.url)"
                    foreach ($route in $self.Routes) {
                        if ($key -like ([string] $route.match).Replace('?', '[?]')) {
                            $n = 1 + [int] $(if ($self.Hits.ContainsKey($route.match)) { $self.Hits[$route.match] } else { 0 }); $self.Hits[$route.match] = $n
                            if ($route.reply -is [scriptblock]) { return (& $route.reply $Request $n) }
                            return $route.reply
                        }
                    }
                    throw "scripted wire: no route for $key"
                }.GetNewClosure()
            }
            return $rec
        }
        # A closure runs in its own module and does not see this file's functions: closures build replies with $mk (a scriptblock).
        $script:MakeReply = { param([int] $Status = 200, $Body = $null) [ordered]@{ status = $Status; headers = @{}; body = $(if ($null -eq $Body) { '' } elseif ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 12 -Compress }) } }
        function New-Reply { param([int] $Status = 200, $Body = $null) & $script:MakeReply $Status $Body }
        function New-ErrorReply { param([int] $Status, [string] $Code) New-Reply -Status $Status -Body @{ error = @{ code = $Code; message = "$Code (scripted)" } } }
        function New-LiveClientsOver {
            # The live client set (fake switch off): the stamp identity's token from a scripted token endpoint, the operator's from a scripted az.
            param($Wire)
            $token = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes('{"alg":"none"}')); $token = "$token.$(ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes('{"aud":"x"}'))).sig"
            $az = { param([string[]] $Arguments) $null = $Arguments; [pscustomobject]@{ exit = 0; stdout = (([ordered]@{ accessToken = $token; expires_on = 4102444800; tokenType = 'Bearer' }) | ConvertTo-Json -Compress); stderr = '' } }.GetNewClosure()
            $saved = $env:STAMP_FAKE_CLIENTS
            try { $env:STAMP_FAKE_CLIENTS = $null; return (New-StampClients -Values $script:LiveValues -Transport $Wire.Transport -AssertionSource { 'assertion' } -AzInvoker $az -Sleeper { }) } finally { $env:STAMP_FAKE_CLIENTS = $saved }
        }
        function Get-ReasonOf {
            param([scriptblock] $Block)
            try { $null = & $Block } catch { $ex = $_.Exception; while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }; if ($ex -is [StampRefusal]) { return "$($ex.Reason): $($ex.Message)" }; return "OTHER: $($ex.Message)" }
            return 'NO-THROW'
        }
        $script:TokenRoute = @{ match = "POST https://login.microsoftonline.com/$T/oauth2/v2.0/token"; reply = (New-Reply -Body @{ token_type = 'Bearer'; expires_in = 3599; access_token = 'stamp-token' }) }
    }
    It 'Arm GetHostPoolRdpProperties (live client): 200 is the string, 404 is not there, 403 is a refusal' {
        $ok = New-Wire -Routes @($TokenRoute, @{ match = "GET $A$HostPool`?api-version=2024-04-03"; reply = (New-Reply -Body @{ properties = @{ customRdpProperty = 'enablerdsaadauth:i:1;redirectclipboard:i:0;' } }) })
        (New-LiveClientsOver $ok).arm.GetHostPoolRdpProperties($HostPool) | Should -Be 'enablerdsaadauth:i:1;redirectclipboard:i:0;'
        @($ok.Calls | Where-Object { $_.method -eq 'GET' })[0].url | Should -Be "$A$HostPool`?api-version=2024-04-03"
        $gone = New-Wire -Routes @($TokenRoute, @{ match = "GET $A$HostPool*"; reply = (New-ErrorReply 404 'ResourceNotFound') })
        (New-LiveClientsOver $gone).arm.GetHostPoolRdpProperties($HostPool) | Should -BeNullOrEmpty
        $denied = New-Wire -Routes @($TokenRoute, @{ match = "GET $A$HostPool*"; reply = (New-ErrorReply 403 'AuthorizationFailed') })
        Get-ReasonOf { (New-LiveClientsOver $denied).arm.GetHostPoolRdpProperties($HostPool) } | Should -Match '403'
        Get-ReasonOf { (New-LiveClientsOver $ok).arm.GetHostPoolRdpProperties('/subscriptions/x/not-a-host-pool') } | Should -Match '^arm-id-shape'
        # read-back over it: the object says what the live string says
        $rb = New-Readback -Verb readback -RunId 'aaaaaaaaaaaa'
        Invoke-RedirectionsReadback -Arm (New-LiveClientsOver $ok).arm -HostPoolId $HostPool -Readback $rb
        $rb.objects[0].state | Should -Be 'MISSING'
        $rb2 = New-Readback -Verb readback -RunId 'aaaaaaaaaaaa'
        $full = New-Wire -Routes @($TokenRoute, @{ match = "GET $A$HostPool*"; reply = (New-Reply -Body @{ properties = @{ customRdpProperty = (Get-FakeRdpPropertyString) } }) })
        Invoke-RedirectionsReadback -Arm (New-LiveClientsOver $full).arm -HostPoolId $HostPool -Readback $rb2
        $rb2.objects[0].state | Should -Be 'OK'
    }
    It 'the group write (live bootstrap client, the operator''s sign-in): 204 adds and reads back; 404 and 403 are refusals; the body names the directory object' {
        $members = [System.Collections.Generic.List[string]]::new(); $mk = $script:MakeReply
        $list = { param($Request, $n) $null = $Request, $n; & $mk 200 @{ value = @($members | ForEach-Object { @{ id = $_ } }) } }.GetNewClosure()
        $add = { param($Request, $n) $null = $n; $members.Add((([string] ($Request.body | ConvertFrom-Json).'@odata.id') -split '/')[-1]); & $mk 204 $null }.GetNewClosure()
        $wire = New-Wire -Routes @($TokenRoute, @{ match = "GET $G/groups/$GroupId/members"; reply = $list }, @{ match = "POST $G/groups/$GroupId/members/`$ref"; reply = $add })
        $clients = New-LiveClientsOver $wire
        $r = Add-WorkstationDeviceToGroup -Clients $clients -GroupId $GroupId -DeviceObjectId $DeviceObjectId
        $r.written | Should -Be 1
        $post = @($wire.Calls | Where-Object { $_.method -eq 'POST' -and $_.url -like '*members*' })
        $post.Count | Should -Be 1
        $post[0].url | Should -Be "$G/groups/$GroupId/members/`$ref"
        ([string] ($post[0].body | ConvertFrom-Json).'@odata.id') | Should -Be "$G/directoryObjects/$DeviceObjectId"
        # again: already a member, nothing written
        (Add-WorkstationDeviceToGroup -Clients $clients -GroupId $GroupId -DeviceObjectId $DeviceObjectId).written | Should -Be 0
        @($wire.Calls | Where-Object { $_.method -eq 'POST' -and $_.url -like '*members*' }).Count | Should -Be 1
        foreach ($case in @(@{ status = 404; code = 'Request_ResourceNotFound' }, @{ status = 403; code = 'Authorization_RequestDenied' })) {
            $bad = New-Wire -Routes @($TokenRoute, @{ match = "GET $G/groups/$GroupId/members"; reply = (New-Reply -Body @{ value = @() }) }, @{ match = "POST $G/groups/$GroupId/members/`$ref"; reply = (New-ErrorReply $case.status $case.code) })
            Get-ReasonOf { Add-WorkstationDeviceToGroup -Clients (New-LiveClientsOver $bad) -GroupId $GroupId -DeviceObjectId $DeviceObjectId } | Should -Match ([string] $case.status) -Because $case.code
        }
        # a member that never reads back is a refusal, not a pass
        $never = New-Wire -Routes @($TokenRoute, @{ match = "GET $G/groups/$GroupId/members"; reply = (New-Reply -Body @{ value = @() }) }, @{ match = "POST $G/groups/$GroupId/members/`$ref"; reply = (New-Reply -Status 204) })
        $clients = New-LiveClientsOver $never
        $waits = [System.Collections.Generic.List[int]]::new()   # the wall clock would really wait
        $clients.clock = [pscustomobject]@{ Waits = $waits }
        $clients.clock | Add-Member ScriptMethod Now { return [datetime]::UtcNow }
        $clients.clock | Add-Member ScriptMethod Sleep { param([int] $Seconds) $this.Waits.Add($Seconds) }
        Get-ReasonOf { Add-WorkstationDeviceToGroup -Clients $clients -GroupId $GroupId -DeviceObjectId $DeviceObjectId } | Should -Match '^workstation-group-readback'
        $waits.Count | Should -Be ([int] $Rules.group_member.readback.attempts - 1); @($waits | Sort-Object -Unique) | Should -Be @([int] $Rules.group_member.readback.wait_seconds)
    }
    It 'the whole step over the live clients: device read, group write, the assignments, read back, recorded' {
        # The tenant's answers are the rows a fake apply made (so they equal data), served through the scripted wire.
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.device_hidden_reads = 100000 }   # apply stops at the wait: the policies stay unassigned
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped).exit | Should -Be 2
        $s = Read-FakeState
        $compliance = @($s.compliance_policies); $catalog = @($s.configuration_policies)
        $assignments = @{}; $mk = $script:MakeReply
        $members = [System.Collections.Generic.List[string]]::new()
        $strip = { param($row, [string[]] $drop) $o = [ordered]@{}; foreach ($k in $row.Keys) { if ($k -notin $drop) { $o[$k] = $row[$k] } }; $o }
        $routes = @(
            $TokenRoute,
            @{ match = "GET $G/devices*"; reply = (New-Reply -Body @{ value = @(@{ id = $DeviceObjectId; deviceId = $DeviceId; displayName = $VmName }) }) },
            @{ match = "GET $G/groups/$GroupId/members"; reply = { param($Request, $n) $null = $Request, $n; & $mk 200 @{ value = @($members | ForEach-Object { @{ id = $_ } }) } }.GetNewClosure() },
            @{ match = "POST $G/groups/$GroupId/members/`$ref"; reply = { param($Request, $n) $null = $n; $members.Add((([string] ($Request.body | ConvertFrom-Json).'@odata.id') -split '/')[-1]); & $mk 204 $null }.GetNewClosure() },
            @{ match = "GET $GB/deviceManagement/*/assignments"; reply = { param($Request, $n) $null = $n; $id = ([string] $Request.url -split '/')[-2]; & $mk 200 @{ value = @($(if ($assignments.ContainsKey($id)) { $assignments[$id] } else { @() })) } }.GetNewClosure() },
            @{ match = "GET $GB/deviceManagement/configurationPolicies/*/settings"; reply = { param($Request, $n) $null = $n; $id = ([string] $Request.url -split '/')[-2]; & $mk 200 @{ value = @(@($catalog | Where-Object { $_.id -eq $id })[0].settings) } }.GetNewClosure() },
            @{ match = "POST $GB/deviceManagement/*/assign"; reply = { param($Request, $n) $null = $n; $id = ([string] $Request.url -split '/')[-2]; $assignments[$id] = @(($Request.body | ConvertFrom-Json -AsHashtable).assignments); & $mk 200 @{ value = @($assignments[$id]) } }.GetNewClosure() },
            @{ match = "GET $GB/deviceManagement/deviceCompliancePolicies"; reply = (New-Reply -Body @{ value = @($compliance | ForEach-Object { & $strip $_ @('assignments') }) }) },
            @{ match = "GET $GB/deviceManagement/configurationPolicies"; reply = (New-Reply -Body @{ value = @($catalog | ForEach-Object { & $strip $_ @('assignments', 'settings') }) }) }
        )
        $wire = New-Wire -Routes $routes
        $clients = New-LiveClientsOver $wire
        $rb = New-Readback -Verb workstation -RunId 'bbbbbbbbbbbb'
        $v = Get-Content -LiteralPath $w.values -Raw | ConvertFrom-Json -AsHashtable
        $current = Get-Record $w
        Invoke-StampWorkstation -Clients $clients -V $v -Readback $rb -Current $current -StateDir $w.state
        $members | Should -Be @($DeviceObjectId)
        @($wire.Calls | Where-Object { $_.method -eq 'POST' -and $_.url -like '*/assign' }).Count | Should -Be $PolicyCount
        foreach ($c in @($wire.Calls | Where-Object { $_.method -eq 'POST' -and $_.url -like '*/assign' })) {
            $body = $c.body | ConvertFrom-Json -AsHashtable
            @($body.assignments).Count | Should -Be 1
            $body.assignments[0].target.groupId | Should -Be $GroupId
            $body.assignments[0].target.'@odata.type' | Should -Be '#microsoft.graph.groupAssignmentTarget'
        }
        $rb.counts.intune_policies_ok | Should -Be $PolicyCount
        $rb.counts.intune_policies_not_ok | Should -Be 0
        (Get-Record $w)[[string] $Rules.record_key] | Should -BeTrue
        # safe to run again over the same answers: no second write
        $before = @($wire.Calls | Where-Object { $_.method -eq 'POST' -and $_.url -notlike '*oauth2*' }).Count
        Invoke-StampWorkstation -Clients $clients -V $v -Readback (New-Readback -Verb workstation -RunId 'cccccccccccc') -Current (Get-Record $w) -StateDir $w.state
        @($wire.Calls | Where-Object { $_.method -eq 'POST' -and $_.url -notlike '*oauth2*' }).Count | Should -Be $before
        # the three status rows over the same live clients
        $ids = [ordered]@{ host_pool = $null; virtual_machine = $null }
        $policies = Get-PoliciesRow -Graph $clients.graph -V $v -ReadUtc ([datetime]::UtcNow)
        $policies.value | Should -Be 'on'
        @(Get-WorkstationRows -Clients $clients -V $v -Ids $ids -ListFailure $null | ForEach-Object { $_.id }) | Should -Be @('redirections', 'disk', 'policies')
    }
    It 'the fake and the live client have the same new method, and the verb is dispatched' {
        (New-StampClientsLiveForTest).arm.PSObject.Methods['GetHostPoolRdpProperties'] | Should -Not -BeNullOrEmpty
        (New-FakeClients).arm.PSObject.Methods['GetHostPoolRdpProperties'] | Should -Not -BeNullOrEmpty
        (Get-StampData 'live-clients').arm.calls.GetHostPool.learn | Should -Match '^https://learn\.microsoft\.com/'
        (Get-Content -LiteralPath $StampScript -Raw) | Should -Match "'workstation' \{"
    }
}

Describe 'the guide and the trusted paths' {
    It 'docs/secure-desktop.md says the desktop disconnects at 15 minutes (it does not show a lock screen), in Learn''s words' {
        $doc = Get-Content -LiteralPath (Join-Path $RepoRoot 'docs' 'secure-desktop.md') -Raw
        $doc | Should -Match 'The default behavior is to disconnect the session when it locks'
        $doc | Should -Match 'Reconnect'
        $doc | Should -Match 'not a fault'
        [string] $Rules.session_lock.learn_quote | Should -Match 'The default behavior is to disconnect the session when it locks'
        [int] (@((Get-StampData 'intune').settings_catalog.policies['screen-lock-inactivity'].settings)[0].value) | Should -Be 900
    }
    It 'the step reads only what its trusted-path list names, and writes one member reference under the operator''s sign-in' {
        $lib = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'Workstation.ps1') -Raw
        ([regex]::Matches($lib, '\$Clients\.bootstrap\.Invoke\(')).Count | Should -Be 1
        $lib | Should -Match "\`$Clients\.bootstrap\.Invoke\('POST', \`$url, \`$body\)"
        $lib | Should -Not -Match '\.(storage|network|terraform)\.'
        [string] $Rules.comment | Should -Match 'It writes ONE thing under the operator''s sign-in'
    }
}
