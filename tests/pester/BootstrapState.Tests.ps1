# J10b: stamp bootstrap creates the state location (its own group, the hardened account, containers, data roles) and the
# stamp-admin and device groups, outside Terraform state; the 1b, N1 and N2 refusals and kept lists. End-to-end on the fakes
# (stamp.ps1 as a process) unless marked unit. No tenant, no sign-in.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Rules = Get-StampData 'bootstrap'
    $script:Firewall = Get-StampData 'state-firewall'
    $script:Phrases = (Get-StampData 'confirmations').phrases
    $script:Sub = '44444444-4444-4444-4444-444444444444'
    $script:Operator = '77777777-7777-7777-7777-777777777777'
    $script:StateRg = 'rg-stamp-state-example'
    $script:Account = 'ststampexample'
    $script:AccountScope = "/subscriptions/$script:Sub/resourcegroups/$script:StateRg/providers/Microsoft.Storage/storageAccounts/$script:Account"
    function Invoke-Bootstrap { param([Parameter(Mandatory)] $World) Invoke-Stamp -Verb 'bootstrap' -Values $World.values }
    function Get-DataRoleRows { param($State) @($State.azure_role_assignments | Where-Object { ([string] $_.properties.roleDefinitionId -split '/')[-1] -eq [string] $script:Rules.state.data_role.id -and ([string] $_.properties.scope) -ieq $script:AccountScope }) }
    function Get-GroupByName { param($State, [string] $Name) @($State.groups | Where-Object { $_.displayName -ceq $Name }) }
}

Describe 'check 1: bootstrap creates the state group and the hardened state account, reads it back, and completes what is missing (end-to-end)' {
    BeforeAll {
        $script:w = New-TestWorld -Bare
        Set-TestValues -World $script:w -Changes @{ client_id = $null }
        $script:r1 = Invoke-Bootstrap -World $script:w
        $script:s1 = Read-FakeState
    }
    It 'exits 0 and creates the STATE resource group (its own, from state_resource_group_name, in the values location) beside the stamp''s' {
        $r1.exit | Should -Be 0 -Because $r1.output
        @($s1.resource_groups).Count | Should -Be 2
        $state = @($s1.resource_groups | Where-Object { $_.name -eq $StateRg }); $state.Count | Should -Be 1
        $state[0].location | Should -Be 'eastus'
        $state[0].Contains('tags') | Should -BeFalse -Because 'only the stamp''s own group carries the stamp tag'
        $StateRg | Should -Not -Be 'rg-stamp-example'
    }
    It 'creates the storage account in the state group with every data setting: shared key OFF, TLS 1.2, no anonymous blob access, selected networks (Deny) with NO IP rule, public access = the firewall''s between-runs value, versioning ON' {
        @($s1.storage_accounts).Count | Should -Be 1
        $a = $s1.storage_accounts[0]
        $a.name | Should -Be $Account
        $a.id | Should -Be $AccountScope
        $a.properties.allowSharedKeyAccess | Should -BeFalse
        $a.properties.minimumTlsVersion | Should -Be 'TLS1_2'
        $a.properties.allowBlobPublicAccess | Should -BeFalse
        $a.properties.networkAcls.defaultAction | Should -Be 'Deny'
        @($a.properties.networkAcls.ipRules).Count | Should -Be 0
        $a.properties.publicNetworkAccess | Should -Be ([string] $Firewall.public_network_access_between_runs)
        $s1.blob_services[$Account].isVersioningEnabled | Should -BeTrue
    }
    It 'creates the two containers named by their owners (data/terraform.json backend; data/singletons.json record)' {
        @($s1.containers[$Account] | Sort-Object) | Should -Be @(@([string] (Get-StampData 'terraform').backend.config_fixed.container_name, [string] (Get-StampData 'singletons').record.container) | Sort-Object)
    }
    It 'assigns Storage Blob Data Contributor on the account to the stamp service principal and to the operator (by object id from /me)' {
        $rows = @(Get-DataRoleRows -State $s1)
        $rows.Count | Should -Be 2
        @($rows | ForEach-Object { [string] $_.properties.principalId } | Sort-Object) | Should -Be @(@([string] $s1.sps[0].id, $Operator) | Sort-Object)
        @($rows | Where-Object { $_.properties.principalId -eq $Operator })[0].properties.principalType | Should -Be 'User'
    }
    It 'records the read-back: 7 state writes, the group and the account as created, and prints the counts' {
        $rb = Get-LatestReadback $w
        $rb.counts.state_writes_sent | Should -Be 7
        @($rb.objects | Where-Object { $_.type -eq 'state-resource-group' -and $_.id -eq $StateRg -and $_.state -eq 'created' }).Count | Should -Be 1
        @($rb.objects | Where-Object { $_.type -eq 'state-storage-account' -and $_.id -eq $Account -and $_.state -eq 'created' }).Count | Should -Be 1
        $r1.output | Should -Match 'state: read-back: 7 setting\(s\) as data, 2 container\(s\), 2 Storage Blob Data Contributor assignment\(s\); 7 write\(s\)'
    }
    It 'is idempotent: a re-run sends 0 state writes and reports the group and account as OK' {
        Set-TestValues -World $w -Changes @{ client_id = [string] $s1.apps[0].appId }
        $before = [int] $s1.bootstrap_writes
        $r2 = Invoke-Bootstrap -World $w
        $r2.exit | Should -Be 0 -Because $r2.output
        [int] (Read-FakeState).bootstrap_writes | Should -Be $before
        $rb = Get-LatestReadback $w
        $rb.counts.state_writes_sent | Should -Be 0
        $rb.counts.bootstrap_writes_sent | Should -Be 0
        @($rb.objects | Where-Object { $_.type -eq 'state-storage-account' -and $_.state -eq 'OK' }).Count | Should -Be 1
    }
    It 'completes a missing container: exactly 1 write, and the container is back' {
        Edit-FakeState { param($s) $s.containers[$script:Account] = @([string] (Get-StampData 'terraform').backend.config_fixed.container_name) }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        (Get-LatestReadback $w).counts.bootstrap_writes_sent | Should -Be 1
        @((Read-FakeState).containers[$Account]).Count | Should -Be 2
    }
    It 'completes a missing role assignment: exactly 1 write, and the operator''s data role is back' {
        Edit-FakeState { param($s) $s.azure_role_assignments = @($s.azure_role_assignments | Where-Object { -not (([string] $_.properties.roleDefinitionId -split '/')[-1] -eq [string] $script:Rules.state.data_role.id -and $_.properties.principalId -eq $script:Operator) }) }
        @(Get-DataRoleRows -State (Read-FakeState)).Count | Should -Be 1
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        (Get-LatestReadback $w).counts.bootstrap_writes_sent | Should -Be 1
        @(Get-DataRoleRows -State (Read-FakeState)).Count | Should -Be 2
    }
    It 'twin: an existing account with shared key ON refuses by name (never silently fixed), with 0 writes' {
        Edit-FakeState { param($s) $s.storage_accounts[0].properties.allowSharedKeyAccess = $true }
        $before = [int] (Read-FakeState).bootstrap_writes
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'bootstrap-state-account-differs'
        $r.output | Should -Match "allowSharedKeyAccess is 'True' \(data: 'False'\)"
        [int] (Read-FakeState).bootstrap_writes | Should -Be $before
        (Read-FakeState).storage_accounts[0].properties.allowSharedKeyAccess | Should -BeTrue -Because 'bootstrap never changes an account someone else configured'
        Edit-FakeState { param($s) $s.storage_accounts[0].properties.allowSharedKeyAccess = $false }
    }
    It 'twin: an existing account with versioning OFF refuses by name with 0 writes' {
        Edit-FakeState { param($s) $s.blob_services[$script:Account].isVersioningEnabled = $false }
        $before = [int] (Read-FakeState).bootstrap_writes
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'bootstrap-state-account-differs'
        $r.output | Should -Match 'isVersioningEnabled'
        [int] (Read-FakeState).bootstrap_writes | Should -Be $before
        Edit-FakeState { param($s) $s.blob_services[$script:Account].isVersioningEnabled = $true }
    }
    It 'twin: the account existing in another resource group refuses by name (never adopted) with 0 writes' {
        Edit-FakeState { param($s) $s.storage_accounts[0].id = "/subscriptions/$script:Sub/resourcegroups/rg-somewhere-else/providers/Microsoft.Storage/storageAccounts/$script:Account" }
        $before = [int] (Read-FakeState).bootstrap_writes
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'bootstrap-state-account-elsewhere'
        [int] (Read-FakeState).bootstrap_writes | Should -Be $before
        Edit-FakeState { param($s) $s.storage_accounts[0].id = $script:AccountScope }
    }
    It 'twin: a values file without state_resource_group_name refuses by name before any write' {
        $w2 = New-TestWorld -Bare
        Set-TestValues -World $w2 -Changes @{ state_resource_group_name = $null }
        $r = Invoke-Bootstrap -World $w2
        $r.exit | Should -Be 2
        (Get-LatestReadback $w2).refusal | Should -Be 'values-missing-key'
        $r.output | Should -Match "'state_resource_group_name'"
        [int] (Read-FakeState).bootstrap_writes | Should -Be 0
    }
    It 'unit: every state setting in data names its value and a Learn page; publicNetworkAccess is the firewall''s, not a second copy' {
        foreach ($k in @($Rules.state.account.properties.Keys)) { $Rules.state.account.properties[$k].ContainsKey('value') | Should -BeTrue; $Rules.state.account.properties[$k].learn | Should -Match '^https://learn\.microsoft\.com/' }
        foreach ($k in @($Rules.state.blob_service.properties.Keys)) { $Rules.state.blob_service.properties[$k].learn | Should -Match '^https://learn\.microsoft\.com/' }
        $Rules.state.account.properties.ContainsKey('publicNetworkAccess') | Should -BeFalse
        foreach ($k in 'resource_group', 'account', 'blob_service', 'containers', 'data_role', 'operator_roles') { @(@($Rules.state[$k].Keys) | Where-Object { $_ -like '*learn*' }).Count | Should -BeGreaterThan 0 }
        $Rules.state.data_role.id | Should -Be 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
    }
}

Describe 'check 1b: the state group is never the stamp group; undo and verify-clean keep the state location (end-to-end)' {
    It 'twin: state_resource_group_name equal to resource_group_name refuses bootstrap by name with 0 writes' {
        $w = New-TestWorld -Bare
        Set-TestValues -World $w -Changes @{ client_id = $null; state_resource_group_name = 'rg-stamp-example' }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'state-group-is-stamp-group'
        [int] (Read-FakeState).bootstrap_writes | Should -Be 0
    }
    It 'twin: the same equal names refuse stamp plan by name, before the other gates' {
        $w = New-TestWorld
        Set-TestValues -World $w -Changes @{ state_resource_group_name = 'RG-STAMP-EXAMPLE' }   # ARM compares names case-insensitively
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'state-group-is-stamp-group'
        (Get-LatestReadback $w).counts.gates_passed | Should -Be 0
    }
    It 'a full offline cycle (bootstrap, plan, apply, enforce, undo, verify-clean) leaves the state group and account and both groups untouched, and names them as kept' {
        $w = New-TestWorld
        (Invoke-Bootstrap -World $w).exit | Should -Be 0
        $s = Read-FakeState
        @($s.resource_groups).Count | Should -Be 2
        @($s.storage_accounts).Count | Should -Be 1
        $groupsBefore = @($s.groups).Count
        $typed = @($Typed.apply)
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed $typed).exit | Should -Be 0
        $e = Invoke-Stamp -Verb enforce -Values $w.values -Typed @([string] $Phrases.enforce); $e.exit | Should -Be 0 -Because $e.output
        $callsBefore = @((Read-FakeState).calls).Count
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed @([string] $Phrases.undo); $u.exit | Should -Be 0 -Because $u.output
        $u.output | Should -Match "undo: never touched: break-glass group and accounts; stamp-admin and device groups; the stamp's resource group itself \(emptied, not deleted\); state resource group '$StateRg' and account '$Account'"
        $s2 = Read-FakeState
        @($s2.resource_groups).Count | Should -Be 2 -Because 'undo empties the stamp group and leaves it: the identity''s roles sit on it'
        @($s2.storage_accounts).Count | Should -Be 1
        $s2.storage_accounts[0].properties.allowSharedKeyAccess | Should -BeFalse
        @($s2.containers[$Account]).Count | Should -Be 2
        @(Get-DataRoleRows -State $s2).Count | Should -Be 2
        @($s2.groups).Count | Should -Be $groupsBefore
        @(Get-GroupByName -State $s2 -Name ([string] $Rules.groups.stamp_admin.display_name)).Count | Should -Be 1
        @(Get-GroupByName -State $s2 -Name ([string] $Rules.groups.device.display_name)).Count | Should -Be 1
        # No call after enforce named the state group, the account's ARM path, or deleted a group (the firewall's rule calls are the Storage client's, not these).
        $calls = @($s2.calls | Select-Object -Skip $callsBefore)
        @($calls | Where-Object { $_ -like "*$StateRg*" -or $_ -like '*storageAccounts*' -or $_ -like 'DELETE groups*' }).Count | Should -Be 0
        $v = Invoke-Stamp -Verb verify-clean -Values $w.values
        $v.exit | Should -Be 0 -Because $v.output
        $v.output | Should -Match 'kept on purpose \(never touched\): stamp-admin and device groups, 2 object\(s\); state resource group and storage account, 2 object\(s\); the stamp''s resource group ''rg-stamp-example'' itself'
        @((Get-LatestReadback $w).objects | Where-Object { $_.type -eq 'stamp-resource-group' -and $_.id -eq 'rg-stamp-example' -and $_.state -eq 'kept' }).Count | Should -Be 1
        $rb = Get-LatestReadback $w
        $rb.counts.groups_kept | Should -Be 2
        $rb.counts.state_kept | Should -Be 2
        @($rb.objects | Where-Object { $_.state -eq 'kept' -and $_.type -in 'stamp-admin-group', 'device-group', 'state-resource-group', 'state-storage-account' }).Count | Should -Be 4
        @($rb.objects | Where-Object { $_.type -eq 'state-storage-account' -and $_.id -eq $Account }).Count | Should -Be 1
    }
}

Describe 'check 1c (N1): the operator must be able to make role assignments, checked before any write (end-to-end)' {
    It 'twin: an operator with neither Owner nor User Access Administrator refuses by name; nothing is created (no app, no group, no resource group)' {
        $w = New-TestWorld -Bare
        Set-TestValues -World $w -Changes @{ client_id = $null }
        Edit-FakeState { param($s) $s.azure_role_assignments = @() }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'bootstrap-operator-cannot-assign'
        $r.output | Should -Match 'Nothing was created'
        $s = Read-FakeState
        [int] $s.bootstrap_writes | Should -Be 0
        @($s.apps).Count | Should -Be 0
        @($s.resource_groups).Count | Should -Be 0
        @($s.groups).Count | Should -Be 0
    }
    It 'User Access Administrator on the STATE group alone is enough (the data names both roles)' {
        $w = New-TestWorld -Bare
        Set-TestValues -World $w -Changes @{ client_id = $null }
        Edit-FakeState { param($s) $s.azure_role_assignments = @([ordered]@{ id = "/subscriptions/$script:Sub/resourceGroups/$script:StateRg/providers/Microsoft.Authorization/roleAssignments/0f0f0f0f-0000-4000-8000-0000000000bb"; name = '0f0f0f0f-0000-4000-8000-0000000000bb'; properties = [ordered]@{ roleDefinitionId = "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/18d7d88d-d35e-4fb5-a5c3-7773c20a72d9"; principalId = $script:Operator; principalType = 'User'; scope = "/subscriptions/$script:Sub/resourceGroups/$script:StateRg" } }) }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'operator: holds User Access Administrator'
    }
    It 'twin: Owner on an unrelated resource group does not count' {
        $w = New-TestWorld -Bare
        Set-TestValues -World $w -Changes @{ client_id = $null }
        Edit-FakeState { param($s) $s.azure_role_assignments = @([ordered]@{ id = "/subscriptions/$script:Sub/resourceGroups/rg-other/providers/Microsoft.Authorization/roleAssignments/0f0f0f0f-0000-4000-8000-0000000000cc"; name = '0f0f0f0f-0000-4000-8000-0000000000cc'; properties = [ordered]@{ roleDefinitionId = "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/8e3af657-a8ff-443c-a75c-2fe8c4bcb635"; principalId = $script:Operator; principalType = 'User'; scope = "/subscriptions/$script:Sub/resourceGroups/rg-other" } }) }
        (Invoke-Bootstrap -World $w).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'bootstrap-operator-cannot-assign'
    }
}

Describe 'check 2: the stamp-admin and device groups (end-to-end)' {
    BeforeAll {
        $script:w = New-TestWorld -Bare
        Set-TestValues -World $script:w -Changes @{ client_id = $null }
        $script:r1 = Invoke-Bootstrap -World $script:w
        $script:s1 = Read-FakeState
    }
    It 'creates both security groups by the data display names, the operator a member of stamp-admin only' {
        $r1.exit | Should -Be 0 -Because $r1.output
        $admin = @(Get-GroupByName -State $s1 -Name ([string] $Rules.groups.stamp_admin.display_name)); $admin.Count | Should -Be 1
        $device = @(Get-GroupByName -State $s1 -Name ([string] $Rules.groups.device.display_name)); $device.Count | Should -Be 1
        $admin[0].securityEnabled | Should -BeTrue
        $admin[0].mailNickname | Should -Be ([string] $Rules.groups.stamp_admin.mail_nickname)
        @($admin[0].members) | Should -Be @($Operator)
        @($device[0].members).Count | Should -Be 0
        (Get-LatestReadback $w).counts.group_writes_sent | Should -Be 3
    }
    It 'check 3: the summary prints every id for the values file in one block: client_id, the two group ids (equal to the groups made), and that emergency_group_id comes from breakglass' {
        $admin = @(Get-GroupByName -State $s1 -Name ([string] $Rules.groups.stamp_admin.display_name))[0]
        $device = @(Get-GroupByName -State $s1 -Name ([string] $Rules.groups.device.display_name))[0]
        $lines = @($r1.lines)
        $start = @(0..($lines.Count - 1) | Where-Object { $lines[$_] -like '*values file: the ids*' })
        $start.Count | Should -Be 1
        $block = @($lines | Select-Object -Skip $start[0] -First 8) -join "`n"
        $block | Should -Match "client_id: $($s1.apps[0].appId)"
        $block | Should -Match "operator_user_object_id: $Operator"
        $block | Should -Match "stamp_admin_group_id: $($admin.id)"
        $block | Should -Match "device_group_id: $($device.id)"
        $block | Should -Match 'emergency_group_id: from stamp breakglass \(data/breakglass.json\), not bootstrap'
        $block | Should -Match "state_resource_group_name: $StateRg"
        $rb = Get-LatestReadback $w
        @($rb.objects | Where-Object { $_.type -eq 'stamp-admin-group' -and $_.id -eq $admin.id -and $_.state -eq 'created' }).Count | Should -Be 1
        @($rb.objects | Where-Object { $_.type -eq 'device-group' -and $_.id -eq $device.id -and $_.state -eq 'created' }).Count | Should -Be 1
    }
    It 'is idempotent: a re-run finds both groups, adds nobody, sends 0 group writes' {
        Set-TestValues -World $w -Changes @{ client_id = [string] $s1.apps[0].appId }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        $rb.counts.group_writes_sent | Should -Be 0
        $rb.counts.bootstrap_writes_sent | Should -Be 0
        @((Read-FakeState).groups).Count | Should -Be 2
        @($rb.objects | Where-Object { $_.type -eq 'stamp-admin-group' -and $_.state -eq 'OK' }).Count | Should -Be 1
    }
    It 'completes a missing membership: the operator removed from stamp-admin is added back (1 write)' {
        Edit-FakeState { param($s) foreach ($g in $s.groups) { if ($g.displayName -ceq [string] $script:Rules.groups.stamp_admin.display_name) { $g.members = @() } } }
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 0 -Because $r.output
        (Get-LatestReadback $w).counts.bootstrap_writes_sent | Should -Be 1
        @(@(Get-GroupByName -State (Read-FakeState) -Name ([string] $Rules.groups.stamp_admin.display_name))[0].members) | Should -Be @($Operator)
    }
    It 'twin: two groups carrying the stamp-admin display name refuse by name with 0 writes (never picks one)' {
        Edit-FakeState { param($s) $s.groups = @($s.groups) + @([ordered]@{ id = [guid]::NewGuid().ToString(); displayName = [string] $script:Rules.groups.stamp_admin.display_name; mailNickname = 'dup'; securityEnabled = $true; members = @() }) }
        $before = [int] (Read-FakeState).bootstrap_writes
        $r = Invoke-Bootstrap -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'bootstrap-group-ambiguous'
        [int] (Read-FakeState).bootstrap_writes | Should -Be $before
    }
    It 'the full tenant''s seeded groups (the names plan''s gates expect) are the data names, so bootstrap finds them and plan passes' {
        $w2 = New-TestWorld
        $r = Invoke-Bootstrap -World $w2
        $r.exit | Should -Be 0 -Because $r.output
        (Get-LatestReadback $w2).counts.group_writes_sent | Should -Be 0
        $r.output | Should -Match 'stamp_admin_group_id: 22222222-2222-2222-2222-222222222222'
        $r.output | Should -Match 'device_group_id: 33333333-3333-3333-3333-333333333333'
    }
}

Describe 'check 4: nothing in Terraform claims the state account (unit over the tree)' {
    It 'modules/state declares no resource and no data source; its outputs remain for the backend settings' {
        $main = Get-Content -LiteralPath (Join-Path $RepoRoot 'modules' 'state' 'main.tf') -Raw
        $main | Should -Not -Match '(?m)^\s*(resource|data)\s+"'
        $main | Should -Not -Match 'Stub:'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'modules' 'state' 'outputs.tf') -Raw) | Should -Match 'output "backend_settings"'
        @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'modules') -Recurse -Filter '*.tf' | Select-String -Pattern 'azurerm_storage_account"' ).Count | Should -Be 0
    }
}
