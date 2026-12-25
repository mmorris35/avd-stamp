# Giving the desktop to somebody else (lib/DesktopUser.ps1, stamp move-user). End-to-end through stamp.ps1 on the fakes, which
# refuse another user without force as Azure did in the rehearsal of 2026-12-24.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:New = 'daily@example.onmicrosoft.com'; $script:NewId = '88888888-1111-4000-8000-000000000001'
    $script:Old = 'operator@example.onmicrosoft.com'; $script:OldId = '77777777-7777-7777-7777-777777777777'
    $script:Assign = [string] (Get-TakeoverRules).assign_address
    function New-BuiltWorld {
        $script:w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
    }
    function Move-To { param([string] $To = $New, [string[]] $Say = @('yes')) Invoke-Stamp -Verb 'move-user' -Values $w.values -Typed $Say -ExtraArgs @('-To', $To) }
    function Get-V { Get-Content -LiteralPath $w.values -Raw | ConvertFrom-Json -AsHashtable }
    function Get-Calls { @((Read-FakeState).calls) }
    function Get-Why { [string] (Get-LatestReadback $w).refusal }
    function Get-PlanNotes { $f = @(Get-ChildItem (Join-Path (Get-V).state_dir 'plans') -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc)[-1]; @((Get-Content -LiteralPath $f -Raw | ConvertFrom-Json).notes) }
    function Get-PlanRows { $f = @(Get-ChildItem (Join-Path (Get-V).state_dir 'plans') -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc)[-1]; @((Get-Content -LiteralPath $f -Raw | ConvertFrom-Json).changes | ForEach-Object { "$($_.action) $($_.address)" }) }
}

Describe 'the move, from end to end' {
    It 'the plan shows two roles and the assignment and nothing else; the assignment goes first, with force; the next plan is empty; the way back is the same' {
        New-BuiltWorld
        Get-Calls | Should -Contain 'terraform sessionHosts assignedUser PATCH' -Because 'a first assignment sends no force'
        $r = Move-To
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Not -Match ([regex]::Escape($New)) -Because 'no user name goes into the log'
        $v = Get-V
        "$($v.desktop_user_upn) $($v.desktop_user_object_id) $($v.desktop_user_previous_upn) $($v.desktop_user_previous_object_id)" | Should -Be "$New $NewId $Old $OldId"
        (Read-FakeState).session_host.assigned_user | Should -Be $Old -Because 'move-user itself changes nothing in Azure'
        (Get-PlanNotes) | Should -BeNullOrEmpty -Because 'twin: a first desktop is given to nobody else'
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Get-PlanNotes | Should -Be @([string] (Get-TakeoverRules).lines.plan_note) -Because 'the page shows it before the yes'
        @(Get-PlanRows | Sort-Object) | Should -Be (@("update $Assign", 'replace module.avd.azurerm_role_assignment.desktop_user_application_group[0]', 'replace module.avd.azurerm_role_assignment.desktop_user_vm_login[0]') | Sort-Object)
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $r.exit | Should -Be 0 -Because $r.output
        $s = Read-FakeState
        $s.session_host.assigned_user | Should -Be $New
        @($s.avd_role_assignments | Where-Object { $_.principal -eq $NewId }).Count | Should -Be 2
        $calls = @(Get-Calls)
        $stages = @($calls | Where-Object { $_ -like 'terraform desktop-user: *' -or $_ -like 'terraform ca: *' -or $_ -like 'terraform all: *' })[-3..-1]
        @($stages | ForEach-Object { ($_ -split ':')[0] }) | Should -Be @('terraform desktop-user', 'terraform ca', 'terraform all')
        $stages[0].EndsWith(" -target=$Assign", [System.StringComparison]::Ordinal) | Should -BeTrue
        $calls | Should -Contain 'terraform sessionHosts assignedUser PATCH force'
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        @(Get-PlanRows).Count | Should -Be 0 -Because 'the parameter stays, so nothing changes any more'
        # back
        Edit-FakeState { param($s) $s.directory_users = @($s.directory_users) + @([ordered]@{ id = $OldId; userPrincipalName = $Old; userType = 'Member'; accountEnabled = $true; licences = @('21b439ba-a0ca-424f-a6cc-52f954a5b111'); mfa = $true; admin_roles = @('Global Administrator') }) }
        (Move-To -To $Old -Say @('this person may keep the admin role', 'yes')).exit | Should -Be 0
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        (Read-FakeState).session_host.assigned_user | Should -Be $Old
    }
    It 'Azure refuses the assignment: both roles are still the old person''s, and a second build finishes it' {
        New-BuiltWorld
        (Move-To).exit | Should -Be 0
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.desktop_user_patch_fails = $true }
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 2
        $s = Read-FakeState
        @($s.avd_role_assignments | Where-Object { $_.principal -eq $OldId }).Count | Should -Be 2
        $s.session_host.assigned_user | Should -Be $Old
        Edit-FakeState { param($s) $s.desktop_user_patch_fails = $false }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        (Read-FakeState).session_host.assigned_user | Should -Be $New
    }
    It 'a second move before the first was built keeps the name of the one who has the desktop' {
        New-BuiltWorld
        Edit-FakeState { param($s) $s.directory_users = @($s.directory_users) + @([ordered]@{ id = '88888888-1111-4000-8000-000000000002'; userPrincipalName = 'third@example.onmicrosoft.com'; userType = 'Member'; accountEnabled = $true; licences = @('8e229017-d77b-43d5-9305-903395523b99'); mfa = $true; admin_roles = @() }) }
        (Move-To).exit | Should -Be 0
        (Move-To -To 'third@example.onmicrosoft.com').exit | Should -Be 0
        "$((Get-V).desktop_user_upn) $((Get-V).desktop_user_previous_upn)" | Should -Be "third@example.onmicrosoft.com $Old"
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
    }
}

Describe 'what stops it' {
    BeforeAll { New-BuiltWorld; $script:Clean = Get-Content -LiteralPath $w.values -Raw; $script:Fake = Read-FakeState }
    BeforeEach { [System.IO.File]::WriteAllText($w.values, $Clean); Save-FakeState $Fake }
    It 'move-user: <why>' -ForEach @(
        @{ why = 'no such user'; to = 'nobody@example.onmicrosoft.com'; edit = {}; refusal = 'move-user-unknown' }
        @{ why = 'not a user name'; to = "x' or 1 eq 1"; edit = {}; refusal = 'move-user-name' }
        @{ why = 'a guest'; to = ''; edit = { param($s) $s.directory_users[0].userType = 'Guest' }; refusal = 'desktop-user-guest' }
        @{ why = 'an account that is off'; to = ''; edit = { param($s) $s.directory_users[0].accountEnabled = $false }; refusal = 'move-user-off' }
        @{ why = 'no licence for the desktop'; to = ''; edit = { param($s) $s.directory_users[0].licences = @('41781fb2-bc02-4b7c-bd55-b576c07bb09d') }; refusal = 'move-user-not-ready' }
        @{ why = 'an admin role, and no typed words'; to = ''; edit = { param($s) $s.directory_users[0].admin_roles = @('User Administrator') }; refusal = 'confirm-phrase-mismatch' }
        @{ why = 'somebody left programs open'; to = ''; edit = { param($s) $s.user_sessions = @('Disconnected') }; refusal = 'desktop-user-session' }
        @{ why = 'the sessions can''t be read'; to = ''; edit = { param($s) $s.user_sessions_throw = $true }; refusal = 'desktop-user-unread' }
        @{ why = 'a stranger has the desktop'; to = ''; edit = { param($s) $s.session_host.assigned_user = 'stranger@example.onmicrosoft.com' }; refusal = 'desktop-user-stranger' }
        @{ why = 'nobody is signed in to the stamp'; to = ''; edit = { param($s) $s.signed_out = $true }; refusal = 'operator-not-signed-in' }
    ) {
        Edit-FakeState $edit
        $r = Move-To -To $(if ($to) { $to } else { $New })
        $r.exit | Should -Be 2 -Because $r.output
        Get-Why | Should -Be $refusal
        Get-Content -LiteralPath $w.values -Raw | Should -BeExactly $Clean
    }
    It 'no licence, no second factor and an admin role: both things in one answer, and no question before it' {
        Edit-FakeState { param($s) $s.directory_users[0].licences = @(); $s.directory_users[0].mfa = $false; $s.directory_users[0].admin_roles = @('User Administrator') }
        $r = Move-To
        $r.exit | Should -Be 2
        $flat = $r.output -replace '\s+', ' '
        $flat | Should -Match 'No licence for the desktop: .* The report shows no second factor for this person\. It can be up to 36 hours old'
        $flat | Should -Not -Match 'has an admin role|will belong to the person'
    }
    It 'no second factor in the report is said and does not stop it' {
        Edit-FakeState { param($s) $s.directory_users[0].mfa = $false }
        $r = Move-To
        $r.exit | Should -Be 0 -Because $r.output
        ($r.output -replace '\s+', ' ') | Should -Match 'move-user: The report shows no second factor for this person'
    }
    It 'a person who is only in groups is not asked about admin roles, and the roles were read' {
        $r = Move-To
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Not -Match 'not known|has an admin role|second factor'
    }
    It 'a second factor that can''t be read is said and does not stop it' {
        Edit-FakeState { param($s) $s.directory_users[0].mfa = 'unread' }
        $r = Move-To
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'not known: whether this person has a second factor'
    }
    It 'a session that is opened between plan and build stops the build before anything changes' {
        (Move-To).exit | Should -Be 0
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.user_sessions = @('Active') }
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 2
        Get-Why | Should -Be 'desktop-user-session'
        (Read-FakeState).session_host.assigned_user | Should -Be $Old
    }
    It 'plan refuses a stranger too, and an ordinary build asks nothing about sessions' {
        Edit-FakeState { param($s) $s.user_sessions = @('Active') }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0 -Because 'this plan does not send the assignment'
        Edit-FakeState { param($s) $s.session_host.assigned_user = 'stranger@example.onmicrosoft.com' }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 2
        Get-Why | Should -Be 'desktop-user-stranger'
    }
}

Describe 'the stage and the values file (unit)' {
    It 'the assignment has a stage of its own only on a desktop that stays: <case>' -ForEach @(
        @{ case = 'changed'; rows = @(@{ address = 'A'; action = 'update' }); own = $true }
        @{ case = 'the machine is new'; rows = @(@{ address = 'A'; action = 'create' }, @{ address = 'M'; action = 'create' }); own = $false }
        @{ case = 'the machine is replaced'; rows = @(@{ address = 'A'; action = 'replace' }, @{ address = 'M'; action = 'replace' }); own = $false }
        @{ case = 'nothing about it'; rows = @(); own = $false }
    ) {
        $changes = @($rows | ForEach-Object { @{ address = $_.address.Replace('A', $Assign).Replace('M', [string] (Get-TakeoverRules).machine_address); action = $_.action } })
        $stages = @(Get-DesktopUserStages -Stages @(Get-TerraformApplyStages) -Changes $changes)
        ($stages[0].name -eq 'desktop-user') | Should -Be $own
        $stages.Count | Should -Be $(if ($own) { 3 } else { 2 })
    }
    It 'the roles carry no create_before_destroy: Terraform would hand it on to the machine' {
        Get-Content -LiteralPath (Join-Path $RepoRoot 'modules' 'avd' 'main.tf') -Raw | Should -Not -Match '(?m)^\s*create_before_destroy'
    }
    It 'Set-ValuesFileKeys changes the named keys, keeps the others and the old file' {
        $f = Join-Path $TestDrive 'v.json'; '{"a":"1","list":["x"],"n":{"k":2}}' | Set-Content -LiteralPath $f -NoNewline
        (Set-ValuesFileKeys -Path $f -Keys ([ordered]@{ a = '2'; new = '3' })).changed | Should -BeTrue
        (Set-ValuesFileKeys -Path $f -Keys ([ordered]@{ a = '2'; new = '3' })).changed | Should -BeFalse -Because 'the same again would put the new file over the old copy'
        (Get-Content -LiteralPath $f -Raw | ConvertFrom-Json | ConvertTo-Json -Compress) | Should -BeExactly '{"a":"2","list":["x"],"n":{"k":2},"new":"3"}'
        Get-Content -LiteralPath "$f.bak" -Raw | Should -BeExactly '{"a":"1","list":["x"],"n":{"k":2}}'
    }
}
