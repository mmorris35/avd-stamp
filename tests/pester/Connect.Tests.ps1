# PR `connect`: what a connection needs (A1 to A4), encryption at host (A6, E1 to E3), and the three verbs signin, status
# and connect (B1 to B3, N1, R1, R2). Offline: the fakes of tests/pester/fakes/Clients.ps1. The plan-level checks of the
# role assignments and the user's assignment are tests/avd.tftest.hcl.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:ApplyTyped = @($script:Typed.apply)
    $script:Upn = 'operator@example.onmicrosoft.com'
    $script:Avd = Get-StampData 'avd'
    $script:Rules = Get-StampData 'connect'
    $script:EncVar = "TF_VAR_$($Avd.encryption_at_host.terraform_variable)"
    function Get-Calls { @((Read-FakeState).calls) }
    function Invoke-PlanApply { param($World) $p = Invoke-Stamp -Verb plan -Values $World.values; $a = Invoke-Stamp -Verb apply -Values $World.values -Typed $script:ApplyTyped; [ordered]@{ plan = $p; apply = $a } }
    function Get-PlanRecord { param($World) Get-Content -LiteralPath ((Get-ChildItem -LiteralPath (Join-Path $World.state 'plans') -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc, Name | Select-Object -Last 1).FullName) -Raw | ConvertFrom-Json -AsHashtable }
    function Get-Values { param($World) Get-Content -LiteralPath $World.values -Raw | ConvertFrom-Json -AsHashtable }
    function New-Row { param([string] $Id, [string] $Value) [ordered]@{ id = $Id; label = $Id; value = $Value; text = $Value; reason = $null; read_utc = '2026-12-21T12:00:00.0000000Z' } }
    function New-Rows { param([string] $Assigned = 'yours', [string] $Power = 'running', [string] $Status = 'Available', [string] $Device = 'not-checked', [string] $Remote = 'on')
        @((New-Row power $Power), (New-Row desktop_ready $Status), (New-Row assigned $Assigned), (New-Row device_rules $Device), (New-Row remote_sign_in $Remote)) }
    function Get-Card { param($World) (Get-LatestReadback $World).card }
    function Get-CardRow { param($World, [string] $Id) @((Get-Card $World).rows | Where-Object { $_.id -eq $Id })[0] }
}

Describe 'A1: bootstrap finds and writes the three connect keys' {
    It 'writes the desktop user (the signed-in operator) and the Azure Virtual Desktop service principal; the log names the keys, never the values' {
        $w = New-TestWorld -Bare
        $r = Invoke-Stamp -Verb bootstrap -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $v = Get-Values $w
        $v.desktop_user_object_id | Should -Be '77777777-7777-7777-7777-777777777777'
        $v.desktop_user_upn | Should -Be $Upn
        $v.avd_service_principal_object_id | Should -Be '99999999-0000-4000-8000-000000000009'
        $r.output | Should -Match 'connect keys found: desktop_user_object_id, desktop_user_upn, avd_service_principal_object_id \(values not shown\)'
        $r.output | Should -Not -Match ([regex]::Escape($Upn))
        $r.output | Should -Not -Match '99999999-0000-4000-8000-000000000009'
    }
    It 'a second run writes nothing more and says the keys are filled' {
        $w = New-TestWorld -Bare
        (Invoke-Stamp -Verb bootstrap -Values $w.values).exit | Should -Be 0
        Set-TestValues -World $w -Changes @{ client_id = [string] (Read-FakeState).apps[0].appId }   # the id bootstrap printed
        $before = Get-Content -LiteralPath $w.values -Raw
        $r = Invoke-Stamp -Verb bootstrap -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'the connect keys are already filled'
        Get-Content -LiteralPath $w.values -Raw | Should -Be $before
    }
    It 'keys the operator filled for another user are left as they are' {
        $w = New-TestWorld -Bare
        Set-TestValues -World $w -Changes @{ desktop_user_object_id = '88888888-8888-8888-8888-888888888888'; desktop_user_upn = 'someone@example.onmicrosoft.com' }
        (Invoke-Stamp -Verb bootstrap -Values $w.values).exit | Should -Be 0
        $v = Get-Values $w
        $v.desktop_user_object_id | Should -Be '88888888-8888-8888-8888-888888888888'
        $v.desktop_user_upn | Should -Be 'someone@example.onmicrosoft.com'
    }
    It 'a guest operator is refused by name, before any write' {
        $w = New-TestWorld -Bare
        Edit-FakeState { param($s) $s.operator_upn = 'someone_example.org#EXT#@example.onmicrosoft.com' }
        $r = Invoke-Stamp -Verb bootstrap -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'desktop-user-guest'
        [int] (Read-FakeState).bootstrap_writes | Should -Be 0
        $r.output | Should -Not -Match 'EXT#'
    }
    It 'the service principal that appears late is polled for to the data cap' {
        $w = New-TestWorld -Bare
        Edit-FakeState { param($s) $s.avd_sp_lag_polls = 2 }
        $r = Invoke-Stamp -Verb bootstrap -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        @(Get-Calls | Where-Object { $_ -eq "sleep $($Avd.connect_access.avd_service_principal.poll.wait_seconds)" }).Count | Should -Be 2
        (Get-Values $w).avd_service_principal_object_id | Should -Be '99999999-0000-4000-8000-000000000009'
    }
    It 'no service principal at the cap, or two of them, refuses by name' {
        $w = New-TestWorld -Bare
        Edit-FakeState { param($s) $s.avd_service_principals = @() }
        $r = Invoke-Stamp -Verb bootstrap -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'avd-service-principal-missing'
        $w2 = New-TestWorld -Bare
        Edit-FakeState { param($s) $s.avd_service_principals = @(@{ id = '99999999-0000-4000-8000-000000000009'; appId = 'x' }, @{ id = '99999999-0000-4000-8000-00000000000a'; appId = 'x' }) }
        (Invoke-Stamp -Verb bootstrap -Values $w2.values).exit | Should -Be 2
        (Get-LatestReadback $w2).refusal | Should -Be 'avd-service-principal-ambiguous'
    }
    It 'stamp plan refuses desktop-user-missing when a key is absent and says to run bootstrap again' {
        foreach ($key in 'desktop_user_object_id', 'desktop_user_upn', 'avd_service_principal_object_id') {
            $w = New-TestWorld
            Set-TestValues -World $w -Changes @{ $key = '' }
            $r = Invoke-Stamp -Verb plan -Values $w.values
            $r.exit | Should -Be 2 -Because $key
            (Get-LatestReadback $w).refusal | Should -Be 'desktop-user-missing'
            $r.output | Should -Match "no $key"
            $r.output | Should -Match 'Run stamp bootstrap again'
            @(Get-Calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 0
        }
    }
}

Describe 'A2, A3: the fake makes the role assignments and assigns the user as the service would' {
    It 'apply assigns the desktop to the desktop user after the host has registered, and no role sits above the resource group' {
        $w = New-TestWorld
        $r = Invoke-PlanApply $w
        $r.apply.exit | Should -Be 0 -Because $r.apply.output
        $s = Read-FakeState
        $s.session_host.assigned_user | Should -Be $Upn
        $s.assigned_vm_id | Should -Be $s.vm.vm_id
        @($s.avd_role_assignments).Count | Should -Be 3
        foreach ($a in $s.avd_role_assignments) { $a.scope | Should -Match '/resourceGroups/rg-stamp-example' }
        @($s.avd_role_assignments | ForEach-Object { $_.role } | Sort-Object) | Should -Be @(@($Avd.connect_access.roles.Values) | Sort-Object)
        @((Get-PlanRecord $w).changes | Where-Object { $_.address -eq 'module.avd.azapi_resource_action.assign_desktop_user[0]' }).Count | Should -Be 1
    }
    It 'a host that never registers: the assignment is refused, the apply fails, and the assignment is not in the state' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.session_host_never_registers = $true }
        $r = Invoke-PlanApply $w
        $r.apply.exit | Should -Be 2
        $r.apply.output | Should -Match ([regex]::Escape((Get-FakeLiveService).facts.session_host_assign_before_registration.error))
        @((Read-FakeState).tf_state) | Should -Not -Contain 'module.avd.azapi_resource_action.assign_desktop_user[0]'
    }
    It 'a host that belongs to another user is not taken: the apply fails and the other user stays assigned' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.vm = [ordered]@{ vm_id = 'aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa'; power_state = 'running'; encryption_at_host = $true }; $s.session_host = [ordered]@{ status = 'Available'; last_heartbeat = '2026-12-21T12:00:00Z'; assigned_user = 'other@example.onmicrosoft.com' } }
        $r = Invoke-PlanApply $w
        $r.apply.exit | Should -Be 2
        $r.apply.output | Should -Match ([regex]::Escape((Get-FakeLiveService).facts.session_host_assigned_to_another.error))
        (Read-FakeState).session_host.assigned_user | Should -Be 'other@example.onmicrosoft.com'
    }
    It 'a VM rebuilt under the SAME name (same ARM id, new unique id) gets its user again: the plan lists the assignment, the apply sends it' {
        $w = New-TestWorld
        (Invoke-PlanApply $w).apply.exit | Should -Be 0
        $idBefore = @((Read-FakeState).azure_resources | Where-Object { $_.type -eq 'Microsoft.Compute/virtualMachines' })[0].id
        Edit-FakeState { param($s) $s.vm.vm_id = 'bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb'; $s.session_host.assigned_user = '' }
        $r = Invoke-PlanApply $w
        $r.apply.exit | Should -Be 0 -Because $r.apply.output
        @((Get-PlanRecord $w).changes | Where-Object { $_.address -eq 'module.avd.azapi_resource_action.assign_desktop_user[0]' -and $_.action -eq 'replace' }).Count | Should -Be 1
        $s = Read-FakeState
        @($s.azure_resources | Where-Object { $_.type -eq 'Microsoft.Compute/virtualMachines' })[0].id | Should -Be $idBefore
        $s.session_host.assigned_user | Should -Be $Upn
        $s.assigned_vm_id | Should -Be 'bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb'
    }
}

Describe 'A3, A4, A6: the module text (what a plan with mocks cannot show)' {
    BeforeAll {
        $script:Tf = ((Get-Content -LiteralPath (Join-Path $RepoRoot 'modules' 'avd' 'main.tf')) | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $script:Action = [regex]::Match($Tf, '(?s)resource "azapi_resource_action" "assign_desktop_user" \{.*?\n\}\n?').Value
    }
    It 'the assignment is one PATCH, after the agent has registered, never an update resource' {
        $Action | Should -Match '(?m)^\s*method\s*=\s*"PATCH"'
        $Action | Should -Match '(?m)^\s*depends_on\s*=\s*\[azurerm_virtual_machine_run_command\.register_session_host\]'
        $Tf | Should -Not -Match 'azapi_update_resource'
    }
    It 'force is sent only for a desktop that changes hands, and by nothing else in this module' {
        [regex]::Matches($Action, '(?m)^\s*query_parameters\s*=.*$').Value.Trim() | Should -BeExactly 'query_parameters = var.desktop_user_takeover ? { force = ["true"] } : null'
        [regex]::Matches($Tf, 'force\s*=').Count | Should -Be 1
    }
    It 'the action is tied to the VM''s unique id, not to its ARM id (a VM rebuilt under the same name keeps its ARM id)' {
        $Action | Should -Match '(?m)^\s*replace_triggered_by\s*=\s*\[terraform_data\.session_host_unique_id\]'
        $Tf | Should -Match '(?s)resource "terraform_data" "session_host_unique_id" \{.*?triggers_replace\s*=\s*azurerm_windows_virtual_machine\.session_host\.virtual_machine_id\s*\n\}'
        $Action | Should -Not -Match 'replace_triggered_by\s*=\s*\[[^\]]*session_host\.id\b'
    }
    It 'the retry and the timeout come from data' {
        $Action | Should -Match 'local\.avd\.connect_access\.session_host\.retry_error_message_regex'
        $Action | Should -Match 'local\.avd\.connect_access\.session_host\.timeout'
    }
    It 'encryption at host is the input, never a literal; the rehearsal keeps it false and has no connect access' {
        $Tf | Should -Match '(?m)^\s*encryption_at_host_enabled\s*=\s*var\.encryption_at_host_enabled'
        $reh = Get-Content -LiteralPath (Join-Path $RepoRoot 'rehearsal' 'avd-only' 'main.tf') -Raw
        $reh | Should -Match '(?m)^\s*encryption_at_host_enabled\s*=\s*false'
        $reh | Should -Match '(?m)^\s*connect_access\s*=\s*false'
    }
    It 'every role the module assigns is one the stamp identity may assign (no new permission)' {
        $allowed = @((Get-StampData 'identity-permissions').constrained_roles | ForEach-Object { $_.name })
        foreach ($name in @($Avd.connect_access.roles.Values)) { $allowed | Should -Contain $name }
        @($Avd.connect_access.roles.Values).Count | Should -Be 3
    }
}

Describe 'A6: encryption at host from the first desktop on' {
    It 'registered: the plan sends true, records it, and the apply sends the same' {
        $w = New-TestWorld
        $r = Invoke-PlanApply $w
        $r.apply.exit | Should -Be 0 -Because $r.apply.output
        (Get-PlanRecord $w).encryption_at_host | Should -BeTrue
        Get-Calls | Should -Contain "plan tfvar $EncVar=true"
        Get-Calls | Should -Contain "tfvar $EncVar=true"
        (Read-FakeState).vm.encryption_at_host | Should -BeTrue
        $r.plan.output | Should -Match ([regex]::Escape($Avd.encryption_at_host.plan_line_on))
    }
    It 'missing: bootstrap registers the feature ONCE, waits, then registers the resource provider again once, and ends well' {
        $w = New-TestWorld -Bare
        Edit-FakeState { param($s) $s.features['Microsoft.Compute/EncryptionAtHost'] = 'NotRegistered'; $s.feature_registering_reads = 2 }
        $r = Invoke-Stamp -Verb bootstrap -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        @(Get-Calls | Where-Object { $_ -eq 'POST feature register Microsoft.Compute/EncryptionAtHost' }).Count | Should -Be 1
        @(Get-Calls | Where-Object { $_ -eq 'POST register Microsoft.Compute' }).Count | Should -Be 1
        (Read-FakeState).features['Microsoft.Compute/EncryptionAtHost'] | Should -Be 'Registered'
        (Read-FakeState).resource_providers['Microsoft.Compute'] | Should -Be 'Registered'
        Test-Path -LiteralPath (Join-Path $w.state $Avd.encryption_at_host.pending_marker_file) | Should -BeFalse
        # and the run after it sends nothing
        $n = [int] (Read-FakeState).bootstrap_writes
        Set-TestValues -World $w -Changes @{ client_id = [string] (Read-FakeState).apps[0].appId }   # the id bootstrap printed
        (Invoke-Stamp -Verb bootstrap -Values $w.values).exit | Should -Be 0
        [int] (Read-FakeState).bootstrap_writes | Should -Be $n
    }
    It 'stuck in Registering: bootstrap says so and ends well; plan REFUSES and says to run bootstrap; a later bootstrap finishes the step' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.features['Microsoft.Compute/EncryptionAtHost'] = 'NotRegistered'; $s.feature_registering_reads = -1 }
        $b = Invoke-Stamp -Verb bootstrap -Values $w.values
        $b.exit | Should -Be 0 -Because $b.output
        $b.output | Should -Match 'the subscription feature is not registered yet \(state Registering\)'
        @(Get-Calls | Where-Object { $_ -eq 'POST feature register Microsoft.Compute/EncryptionAtHost' }).Count | Should -Be 1
        @(Get-Calls | Where-Object { $_ -eq "sleep $($Avd.encryption_at_host.poll.wait_seconds)" }).Count | Should -Be ([int] $Avd.encryption_at_host.poll.attempts - 1)
        Test-Path -LiteralPath (Join-Path $w.state $Avd.encryption_at_host.pending_marker_file) | Should -BeTrue
        # Workstation C2: the plan refuses by name (the first desktop only warned), plans nothing and records nothing.
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 2 -Because $p.output
        (Get-LatestReadback $w).refusal | Should -Be 'encryption-at-host-not-registered'
        $p.output | Should -Match 'reads Registering, not Registered\. Run stamp bootstrap'
        @(Get-Calls | Where-Object { $_ -like 'plan:*' -or $_ -like 'plan tfvar *' }).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $w.state 'plans') | Should -BeFalse
        # a second bootstrap while it is still Registering does not register it again
        (Invoke-Stamp -Verb bootstrap -Values $w.values).exit | Should -Be 0
        @(Get-Calls | Where-Object { $_ -eq 'POST feature register Microsoft.Compute/EncryptionAtHost' }).Count | Should -Be 1
        # the registration finishes between two runs: the next bootstrap still registers the provider again, once
        Edit-FakeState { param($s) $s.features['Microsoft.Compute/EncryptionAtHost'] = 'Registered' }
        (Invoke-Stamp -Verb bootstrap -Values $w.values).exit | Should -Be 0
        @(Get-Calls | Where-Object { $_ -eq 'POST register Microsoft.Compute' }).Count | Should -Be 1
        Test-Path -LiteralPath (Join-Path $w.state $Avd.encryption_at_host.pending_marker_file) | Should -BeFalse
    }
    It 'the feature cannot be read at bootstrap: said, bootstrap ends well, and the connect keys are written' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.feature_read_throws = $true }
        $b = Invoke-Stamp -Verb bootstrap -Values $w.values
        $b.exit | Should -Be 0 -Because $b.output
        $b.output | Should -Match 'encryption at host: the subscription feature could not be read or registered'
        [string] (Get-Content -LiteralPath $w.values -Raw | ConvertFrom-Json).desktop_user_upn | Should -Not -BeNullOrEmpty
    }
    It 'the feature cannot be read: the plan refuses by the same name, and never plans true' {
        # Workstation C2: a feature that was not read is not taken as registered, and no desktop is planned without it.
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.feature_read_throws = $true }
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 2 -Because $p.output
        (Get-LatestReadback $w).refusal | Should -Be 'encryption-at-host-not-registered'
        $p.output | Should -Match 'could not be read'
        Get-Calls | Should -Not -Contain "plan tfvar $EncVar=true"
        @(Get-Calls | Where-Object { $_ -like 'plan:*' -or $_ -like 'plan tfvar *' }).Count | Should -Be 0
    }
    It 'E1: the VM has it and the feature cannot be read: true (false would turn it off)' {
        $w = New-TestWorld
        (Invoke-PlanApply $w).apply.exit | Should -Be 0
        (Read-FakeState).vm.encryption_at_host | Should -BeTrue
        foreach ($edit in { param($s) $s.feature_read_throws = $true }, { param($s) $s.feature_read_throws = $false; $s.features['Microsoft.Compute/EncryptionAtHost'] = 'Unregistered' }) {
            Edit-FakeState $edit
            $n = @(Get-Calls).Count
            $r = Invoke-PlanApply $w
            $r.apply.exit | Should -Be 0 -Because $r.apply.output
            $since = @(Get-Calls | Select-Object -Skip $n)
            $since | Should -Contain "plan tfvar $EncVar=true"
            $since | Should -Contain "tfvar $EncVar=true"
            $since | Should -Not -Contain 'terraform vm encryption_at_host=False'
            (Read-FakeState).vm.encryption_at_host | Should -BeTrue
        }
    }
    It 'E1: a VM that exists and cannot be read refuses the plan by name' {
        $w = New-TestWorld
        (Invoke-PlanApply $w).apply.exit | Should -Be 0
        Edit-FakeState { param($s) $s.vm_read_throws = $true }
        $n = @(Get-Calls).Count
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'encryption-at-host-vm-unreadable'
        @(Get-Calls | Select-Object -Skip $n | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 0
    }
    It 'E2: a plan record that says false, Registered at apply: the apply sends false (the plan''s value) and reads the feature no more' {
        # Workstation C2: a plan no longer records false while the feature is not registered (it refuses), so the record of
        # an older plan stands in for it: the value is set to false by hand. The rule under test is unchanged: apply passes
        # the plan's value and decides nothing.
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $path = (Get-ChildItem -LiteralPath (Join-Path $w.state 'plans') -Filter 'plan-*.json')[0].FullName
        $rec = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
        $rec['encryption_at_host'] = $false; $rec | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath $path -Encoding utf8
        (Read-FakeState).features['Microsoft.Compute/EncryptionAtHost'] | Should -Be 'Registered'
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        Get-Calls | Should -Contain "tfvar $EncVar=false"
        Get-Calls | Should -Not -Contain "tfvar $EncVar=true"
        (Read-FakeState).vm.encryption_at_host | Should -BeFalse
        (Get-LatestReadback $w).counts.changes_not_in_plan | Should -Be 0
    }
    It 'E2: a plan record that does not hold the value refuses the apply (plan-stale)' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $path = (Get-ChildItem -LiteralPath (Join-Path $w.state 'plans') -Filter 'plan-*.json')[0].FullName
        $rec = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
        $rec.Remove('encryption_at_host'); $rec | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath $path -Encoding utf8
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $ApplyTyped
        $a.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'plan-stale'
        @(Get-Calls | Where-Object { $_ -like 'apply:*' }).Count | Should -Be 0
    }
    It 'the service fact the fake holds: true while the feature is not registered is refused, and no VM is made' {
        $null = New-TestWorld
        $s = Read-FakeState
        $s.features['Microsoft.Compute/EncryptionAtHost'] = 'Registering'
        $s.tf_values = @{ subscription_id = 'x'; resource_group_name = 'rg'; desktop_user_object_id = 'u'; desktop_user_upn = $Upn; avd_service_principal_object_id = 'p' }
        $refused = Add-FakeDesktop -State $s -Vars @{ $EncVar = 'true' }
        $refused.error | Should -Be (Get-FakeLiveService).facts.encryption_at_host_feature_required.error
        $s.vm | Should -BeNullOrEmpty
    }
    It 'the default VM size is on the allowed list, and the data names where its support for encryption at host is checked' {
        @($Avd.vm_sizes.allowed) | Should -Contain $Avd.built.vm.size
        $Avd.encryption_at_host.source | Should -Match 'EncryptionAtHostSupported'
    }
}

Describe 'B2: the readiness rule and the device rules row (unit)' {
    It 'running and Available, assigned to the desktop user: ready' { (Get-ConnectReady -Rows (New-Rows)).ready | Should -BeTrue }
    It 'N1: running and NeedsAssistance is ready (users can connect in that state)' {
        (Get-ConnectReady -Rows (New-Rows -Status 'NeedsAssistance')).ready | Should -BeTrue
        @($Rules.connect_ready.ready_statuses) | Should -Be @('Available', 'NeedsAssistance')
    }
    It 'VM off and host Unavailable (or Shutdown): ready, Start VM on Connect starts it' {
        (Get-ConnectReady -Rows (New-Rows -Power 'deallocated' -Status 'Unavailable')).ready | Should -BeTrue
        (Get-ConnectReady -Rows (New-Rows -Power 'stopped' -Status 'Shutdown')).ready | Should -BeTrue
    }
    It 'VM running and host Unavailable: not ready, and the reason shows the word' {
        $r = Get-ConnectReady -Rows (New-Rows -Status 'Unavailable')
        $r.ready | Should -BeFalse
        ($r.reasons -join ' ') | Should -Match 'Unavailable'
    }
    It 'off or on its way: ready, and connect starts it or waits for it first; running: no start; a word data does not know: not ready' {
        foreach ($p in 'stopped', 'deallocated', 'starting', 'stopping', 'deallocating') { $r = Get-ConnectReady -Rows (New-Rows -Power $p -Status 'Unavailable'); $r.ready | Should -BeTrue -Because $p; $r.start | Should -BeTrue -Because $p }
        (Get-ConnectReady -Rows (New-Rows)).start | Should -BeFalse
        (Get-ConnectReady -Rows (New-Rows -Power 'dreaming')).ready | Should -BeFalse
    }
    It 'assigned to someone else, or to nobody: not ready' {
        (Get-ConnectReady -Rows (New-Rows -Assigned 'someone-else')).ready | Should -BeFalse
        (Get-ConnectReady -Rows (New-Rows -Assigned 'nobody')).ready | Should -BeFalse
    }
    It 'one of the three rows unread: not ready, whichever it is' {
        foreach ($rows in (New-Rows -Power 'no-evidence'), (New-Rows -Status 'no-evidence'), (New-Rows -Assigned 'no-evidence')) {
            $r = Get-ConnectReady -Rows $rows
            $r.ready | Should -BeFalse
            ($r.reasons -join ' ') | Should -Match 'could not be read'
        }
    }
    It 'Device rules and Remote sign-in inform and never block' {
        (Get-ConnectReady -Rows (New-Rows -Device 'does-not-meet' -Remote 'off')).ready | Should -BeTrue
        (Get-ConnectReady -Rows (New-Rows -Device 'no-evidence' -Remote 'no-evidence')).ready | Should -BeTrue
        @($Rules.connect_ready.rows_used | Sort-Object) | Should -Be @('assigned', 'desktop_ready', 'power')
    }
    It 'R1: once the sign-in rules are enforced, and until the rule for an outside PC exists, not ready with that reason' {
        $r = Get-ConnectReady -Rows (New-Rows) -Enforced $true
        $r.ready | Should -BeFalse
        $r.reasons | Should -Contain 'the sign-in rules block a PC outside this tenant'
        $Rules.connect_ready.outside_pc.rule_exists | Should -BeFalse
    }
    It 'isCompliant true with 0 assignments: "Not checked yet", never "meets"' {
        $row = Get-DeviceRulesRow -PolicyAssignments 0 -Device @{ isCompliant = $true } -Failure $null -ReadUtc ([datetime]::UtcNow)
        $row.value | Should -Be 'not-checked'
        $row.text | Should -Be 'Not checked yet: the device rules are in test mode'
    }
    It 'assigned and compliant: meets; assigned and not compliant: does not meet; assigned and no device: no evidence' {
        (Get-DeviceRulesRow -PolicyAssignments 1 -Device @{ isCompliant = $true } -Failure $null -ReadUtc ([datetime]::UtcNow)).text | Should -Be 'Meets the device rules'
        (Get-DeviceRulesRow -PolicyAssignments 1 -Device @{ isCompliant = $false } -Failure $null -ReadUtc ([datetime]::UtcNow)).value | Should -Be 'does-not-meet'
        (Get-DeviceRulesRow -PolicyAssignments 1 -Device $null -Failure $null -ReadUtc ([datetime]::UtcNow)).value | Should -Be 'no-evidence'
        (Get-DeviceRulesRow -PolicyAssignments $null -Device @{ isCompliant = $true } -Failure $null -ReadUtc ([datetime]::UtcNow)).value | Should -Be 'no-evidence'
    }
    It 'R2: the Device rules label says it is about the desktop, not the PC in front of you; no label says compliant or certified' {
        @($Rules.card.rows | Where-Object { $_.id -eq 'device_rules' })[0].label | Should -Match 'about the desktop, not the PC in front of you'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'data' 'connect.json') -Raw) | Should -Not -Match '(?i)"(label|text)":\s*"[^"]*(compliant|certified)'
    }
}

Describe 'B2: stamp status' {
    It 'nothing stamped: the card says so, exit 0' {
        $w = New-TestWorld
        $r = Invoke-Stamp -Verb status -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        (Get-Card $w).stamped | Should -BeFalse
        (Get-Card $w).connect_ready.ready | Should -BeFalse
        $r.output | Should -Match 'Nothing is stamped'
    }
    Context 'a stamped desktop' {
        BeforeAll {
            $script:w = New-TestWorld
            (Invoke-PlanApply $w).apply.exit | Should -Be 0
            Edit-FakeState { param($s) foreach ($d in $s.devices) { $d['isCompliant'] = $true } }
            $script:n = @(Get-Calls).Count
            $script:r = Invoke-Stamp -Verb status -Values $w.values
        }
        It 'reads the six rows (and the three the workstation adds after them) and is ready: running, Available, yours' {
            $r.exit | Should -Be 0 -Because $r.output
            $card = Get-Card $w
            $card.stamped | Should -BeTrue
            @($card.rows | ForEach-Object { $_.id }) | Should -Be @('power', 'desktop_ready', 'assigned', 'device_rules', 'remote_sign_in', 'redirections', 'disk', 'policies', 'stamp_sign_in', 'settings_review')
            (Get-CardRow $w power).value | Should -Be 'running'; (Get-CardRow $w power).text | Should -Be 'Running'
            (Get-CardRow $w desktop_ready).value | Should -Be 'Available'
            (Get-CardRow $w assigned).value | Should -Be 'yours'
            (Get-CardRow $w remote_sign_in).value | Should -Be 'on'
            foreach ($row in $card.rows) { ([datetime] $row.read_utc).Year | Should -Be 2026 }
            $card.connect_ready.ready | Should -BeTrue
            $card.connect_ready.reasons.Count | Should -Be 0
        }
        It 'isCompliant true with the policy assigned (apply ends with the workstation step) reads "Meets the device rules"' {
            (Get-CardRow $w device_rules).value | Should -Be 'meets'
            $r.output | Should -Match 'Meets the device rules'
        }
        It 'isCompliant true with 0 assignments reads "Not checked yet: the device rules are in test mode"' {
            # The policies were assigned by apply's workstation step; taken off again here, the row must not say "meets".
            Edit-FakeState { param($s) foreach ($p in $s.compliance_policies) { $p.assignments = @() } }
            try {
                $r2 = Invoke-Stamp -Verb status -Values $w.values
                (Get-CardRow $w device_rules).value | Should -Be 'not-checked'
                $r2.output | Should -Match 'Not checked yet: the device rules are in test mode'
                $r2.output | Should -Not -Match 'Meets the device rules'
            } finally { Edit-FakeState { param($s) foreach ($p in $s.compliance_policies) { $p.assignments = @(@{ target = @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = '33333333-3333-3333-3333-333333333333' } }) } } }
        }
        It 'reads only: no state account, no firewall change, no Terraform, no write' {
            $since = @(Get-Calls | Select-Object -Skip $n)
            @($since | Where-Object { $_ -match 'plan|apply|terraform|PATCH|POST|PUT|rule|public' }).Count | Should -Be 0 -Because ($since -join '; ')
            (Get-LatestReadback $w).state_network.public_network_access | Should -Be 'unknown'
        }
        It 'the card and the output hold no user name, domain, tenant id, subscription id or object id' {
            $json = (Get-Card $w) | ConvertTo-Json -Depth 8
            foreach ($secret in $Upn, 'example.onmicrosoft.com', '11111111-2222-3333-4444-555555555555', '44444444-4444-4444-4444-444444444444', '77777777-7777-7777-7777-777777777777', 'd0d0d0d0-0000-4000-8000-00000000000d') {
                $json | Should -Not -Match ([regex]::Escape($secret))
                $r.output | Should -Not -Match ([regex]::Escape($secret))
            }
        }
        It 'the policy assigned and the device compliant: "Meets the device rules"' {
            Edit-FakeState { param($s) foreach ($p in $s.compliance_policies) { $p.assignments = @(@{ target = @{ groupId = '33333333-3333-3333-3333-333333333333' } }) } }
            (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
            (Get-CardRow $w device_rules).text | Should -Be 'Meets the device rules'
            Edit-FakeState { param($s) foreach ($p in $s.compliance_policies) { $p.assignments = @() } }
        }
        It 'no Entra device and the three rows good: ready' {
            $saved = @((Read-FakeState).devices)
            Edit-FakeState { param($s) $s.devices = @() }
            (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
            (Get-Card $w).connect_ready.ready | Should -BeTrue
            (Get-CardRow $w device_rules).value | Should -Be 'not-checked'
            Edit-FakeState { param($s) $s.devices = $saved }
        }
        It 'VM off and host Unavailable: ready; VM running and host Unavailable: not ready; running and NeedsAssistance: ready, and the row shows the word' {
            Edit-FakeState { param($s) $s.vm.power_state = 'deallocated'; $s.session_host.status = 'Unavailable' }
            (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
            (Get-Card $w).connect_ready.ready | Should -BeTrue
            Edit-FakeState { param($s) $s.vm.power_state = 'running' }
            (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
            (Get-Card $w).connect_ready.ready | Should -BeFalse
            Edit-FakeState { param($s) $s.session_host.status = 'NeedsAssistance' }
            $x = Invoke-Stamp -Verb status -Values $w.values
            (Get-Card $w).connect_ready.ready | Should -BeTrue
            (Get-CardRow $w desktop_ready).value | Should -Be 'NeedsAssistance'
            $x.output | Should -Match 'Desktop ready: NeedsAssistance'
            Edit-FakeState { param($s) $s.session_host.status = 'Available' }
        }
        It 'assigned to another user: "someone-else", not ready, and the other name is nowhere' {
            Edit-FakeState { param($s) $s.session_host.assigned_user = 'other@example.onmicrosoft.com' }
            $x = Invoke-Stamp -Verb status -Values $w.values
            (Get-CardRow $w assigned).value | Should -Be 'someone-else'
            (Get-Card $w).connect_ready.ready | Should -BeFalse
            $x.output | Should -Not -Match 'other@'
            Edit-FakeState { param($s) $s.session_host.assigned_user = $script:Upn }
        }
        It 'a failed read is no evidence with a reason, never "off" or "none", and the verb still ends well' {
            Edit-FakeState { param($s) $s.vm_read_throws = $true; $s.remote_sign_in = 'refused' }
            $x = Invoke-Stamp -Verb status -Values $w.values
            $x.exit | Should -Be 0 -Because $x.output
            (Get-CardRow $w power).value | Should -Be 'no-evidence'
            (Get-CardRow $w power).reason | Should -Match 'forbidden'
            (Get-CardRow $w remote_sign_in).value | Should -Be 'no-evidence'
            (Get-CardRow $w remote_sign_in).reason | Should -Match '^not checked'
            (Get-Card $w).connect_ready.ready | Should -BeFalse
            $x.output | Should -Match 'Remote sign-in: not checked'
            $x.output | Should -Match ([regex]::Escape($Rules.remote_sign_in.clicks))
            Edit-FakeState { param($s) $s.vm_read_throws = $false; $s.remote_sign_in = $false }
            $y = Invoke-Stamp -Verb status -Values $w.values
            (Get-CardRow $w remote_sign_in).value | Should -Be 'off'
            (Get-Card $w).connect_ready.ready | Should -BeTrue -Because 'remote sign-in informs and never blocks'
            $y.output | Should -Match 'Remote sign-in: OFF'
            $y.output | Should -Match ([regex]::Escape($Rules.remote_sign_in.clicks))
            Edit-FakeState { param($s) $s.remote_sign_in = $true }
        }
    }
    It 'every row whose read lacks only the sign-in says "Sign in to see this"; twin: another refusal is a failed read with its name' {
        $why = { param([string] $Name) Get-ReadFailure -ErrorRecord ([System.Management.Automation.ErrorRecord]::new([System.Exception]::new('outer', (New-Refusal $Name 'x')), 'x', 'NotSpecified', $null)) }
        foreach ($id in @($Rules.card.rows | ForEach-Object { [string] $_.id })) {
            $row = New-CardRow -Id $id -Value $null -Text $null -Reason (& $why 'operator-not-signed-in') -ReadUtc ([datetime]::UtcNow)
            "$($row.value) $($row.text)" | Should -Be 'sign-in Sign in to see this' -Because $id
            $row = New-CardRow -Id $id -Value $null -Text $null -Reason (& $why 'forbidden') -ReadUtc ([datetime]::UtcNow)
            "$($row.value) $($row.reason)" | Should -Be 'no-evidence the read failed (forbidden)' -Because $id
        }
    }
    It 'a row that waits for the sign-in never makes the desktop ready' {
        (Get-ConnectReady -Rows (New-Rows)).ready | Should -BeTrue -Because 'or the next line proves nothing'
        (Get-ConnectReady -Rows (New-Rows -Assigned 'sign-in')).ready | Should -BeFalse
        (Get-ConnectReady -Rows (New-Rows -Remote 'sign-in')).ready | Should -BeTrue -Because 'remote sign-in informs and never blocks'
    }
    It 'stamp plan prints the remote sign-in clicks when it is off' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.remote_sign_in = $false }
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $p.output | Should -Match ([regex]::Escape($Rules.remote_sign_in.clicks))
    }
}

Describe 'B3: stamp connect' {
    BeforeAll {
        $script:w = New-TestWorld
        (Invoke-PlanApply $w).apply.exit | Should -Be 0
        $script:Encoded = [uri]::EscapeDataString($Upn)
    }
    BeforeEach { Edit-FakeState { param($s) $s.launcher_calls = @(); $s.ms_avd_handler = $false } }
    It 'no handler for the Windows App link: the web client address, with the login hint last, and the log says which way' {
        $r = Invoke-Stamp -Verb connect -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        @((Read-FakeState).launcher_calls) | Should -Be @("https://windows.cloud.microsoft/webclient/avd/e0e0e0e0-0000-4000-8000-00000000000e/d0d0d0d0-0000-4000-8000-00000000000d#loginHint=$Encoded")
        $r.output | Should -Match 'connect: opened in the default browser'
    }
    It 'a handler is registered: the ms-avd link with the data parameter name; -Web takes the browser all the same' {
        Edit-FakeState { param($s) $s.ms_avd_handler = $true }
        $r = Invoke-Stamp -Verb connect -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        @((Read-FakeState).launcher_calls) | Should -Be @("ms-avd:connect?resourceid=d0d0d0d0-0000-4000-8000-00000000000d&user=$Encoded")
        $r.output | Should -Match 'connect: opened with the Windows App link \(ms-avd\)'
        $Rules.launcher.ms_avd.user_parameter | Should -Be 'user'
        $x = Invoke-Stamp -Verb connect -Values $w.values -ExtraArgs @('-Web')
        $x.exit | Should -Be 0 -Because $x.output
        @((Read-FakeState).launcher_calls)[-1] | Should -Match '^https://windows\.cloud\.microsoft/webclient/avd/'
    }
    It 'the address is never logged: no user name, plain or encoded, in the output, the read-back or the bundle' {
        $r = Invoke-Stamp -Verb connect -Values $w.values
        $r.exit | Should -Be 0
        foreach ($text in $r.output, ((Get-LatestReadback $w) | ConvertTo-Json -Depth 16)) {
            $text | Should -Not -Match ([regex]::Escape($Upn))
            $text | Should -Not -Match ([regex]::Escape($Encoded))
            $text | Should -Not -Match 'loginHint|resourceid='
        }
        $bundle = Get-ChildItem -LiteralPath $w.state -Recurse -File | Where-Object { $_.FullName -notmatch 'values' } | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }
        ($bundle -join "`n") | Should -Not -Match 'loginHint|resourceid='
    }
    It 'not ready: refused by name with the reasons, and nothing is opened' {
        Edit-FakeState { param($s) $s.session_host.status = 'Unavailable' }
        $r = Invoke-Stamp -Verb connect -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'connect-not-ready'
        $r.output | Should -Match 'Unavailable'
        @((Read-FakeState).launcher_calls).Count | Should -Be 0
        Edit-FakeState { param($s) $s.session_host.status = 'Available' }
    }
    It 'R1: with the sign-in rules enforced, not ready: "the sign-in rules block a PC outside this tenant"' {
        $path = Join-Path $w.state 'current.json'
        $cur = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
        $cur.enforced = $true; $cur | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8
        $r = Invoke-Stamp -Verb connect -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'the sign-in rules block a PC outside this tenant'
        @((Read-FakeState).launcher_calls).Count | Should -Be 0
        $cur.enforced = $false; $cur | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8
    }
    It 'nothing stamped: refused by name' {
        $w2 = New-TestWorld
        (Invoke-Stamp -Verb connect -Values $w2.values).exit | Should -Be 2
        (Get-LatestReadback $w2).refusal | Should -Be 'nothing-stamped'
    }
    It 'every part of the address is URL-encoded' {
        $a = New-ConnectAddress -Way ms_avd -DesktopObjectId 'd0d0d0d0-0000-4000-8000-00000000000d' -WorkspaceObjectId $null -Upn 'a+b&c=d e@example.org'
        $a | Should -Be 'ms-avd:connect?resourceid=d0d0d0d0-0000-4000-8000-00000000000d&user=a%2Bb%26c%3Dd%20e%40example.org'
        { New-ConnectAddress -Way web -DesktopObjectId 'not-a-guid' -WorkspaceObjectId 'e0e0e0e0-0000-4000-8000-00000000000e' -Upn 'a@example.org' } | Should -Throw '*object id*'
    }
    It 'the live launcher starts only the two address shapes, without a shell, and never anything else' {
        $seen = [System.Collections.Generic.List[object]]::new()
        $starter = { param($StartInfo) $seen.Add($StartInfo) }.GetNewClosure()
        $linux = New-LiveLauncher -Starter $starter -OnWindows $false -OnMacOS $false
        $linux.HasHandler('ms-avd') | Should -BeFalse
        $web = 'https://windows.cloud.microsoft/webclient/avd/e0e0e0e0-0000-4000-8000-00000000000e/d0d0d0d0-0000-4000-8000-00000000000d#loginHint=a%40example.org'
        $linux.Open($web)
        $seen[0].FileName | Should -Be 'xdg-open'
        @($seen[0].ArgumentList) | Should -Be @($web)
        $seen[0].UseShellExecute | Should -BeFalse
        (New-LiveLauncher -Starter $starter -OnWindows $false -OnMacOS $true).Open($web)
        $seen[1].FileName | Should -Be 'open'
        $win = New-LiveLauncher -Starter $starter -OnWindows $true -OnMacOS $false -HandlerProbe { param($Scheme) $Scheme -eq 'ms-avd' }
        $win.HasHandler('ms-avd') | Should -BeTrue
        $win.HasHandler('ms-avd & calc') | Should -BeFalse
        $link = 'ms-avd:connect?resourceid=d0d0d0d0-0000-4000-8000-00000000000d&user=a%40example.org'
        $win.Open($link)
        $seen[2].FileName | Should -Be $link
        @($seen[2].ArgumentList).Count | Should -Be 0
        foreach ($bad in 'https://example.org/', 'file:///etc/passwd', 'ms-avd:subscribe?x', 'calc.exe', "$web `"x", 'https://windows.cloud.microsoft.example.org/webclient/avd/x') {
            { $linux.Open($bad) } | Should -Throw '*not one of the two shapes*'
        }
        $seen.Count | Should -Be 3
    }
}

Describe 'B1: stamp signin' {
    BeforeAll {
        function New-Az { param([int[]] $Exits = @(0, 0))
            $rec = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Env = [System.Collections.Generic.List[string]]::new(); Exits = $Exits }
            $rec | Add-Member -MemberType NoteProperty -Name Invoker -Value ({ param([string[]] $Arguments)
                    $i = $rec.Calls.Count; $rec.Calls.Add(@($Arguments)); $rec.Env.Add([string] $env:AZURE_CORE_LOGIN_EXPERIENCE_V2)
                    [pscustomobject]@{ exit = $rec.Exits[$i]; stdout = 'operator@example.onmicrosoft.com Contoso subscription'; stderr = 'ERROR: operator@example.onmicrosoft.com is not in tenant' } }.GetNewClosure())
            return $rec
        }
        $script:T = '11111111-2222-3333-4444-555555555555'; $script:S = '44444444-4444-4444-4444-444444444444'
    }
    It 'az login for the values file''s tenant, then its subscription; the subscription selector is off for those two processes only' {
        $az = New-Az
        $env:AZURE_CORE_LOGIN_EXPERIENCE_V2 = $null
        Invoke-AzSignIn -AzInvoker $az.Invoker -TenantId $T -SubscriptionId $S
        $az.Calls.Count | Should -Be 2
        ($az.Calls[0] -join ' ') | Should -Be "login --tenant $T --output none"
        ($az.Calls[1] -join ' ') | Should -Be "account set --subscription $S --output none"
        @($az.Env) | Should -Be @('off', 'off')
        $env:AZURE_CORE_LOGIN_EXPERIENCE_V2 | Should -BeNullOrEmpty
    }
    It 'a failed sign-in is refused by name and az''s output (which names accounts) is dropped' {
        $az = New-Az -Exits @(1, 0)
        $err = $null
        try { Invoke-AzSignIn -AzInvoker $az.Invoker -TenantId $T -SubscriptionId $S } catch { $err = $_.Exception }
        $err.Reason | Should -Be 'signin-failed'
        $err.Message | Should -Not -Match 'operator@|Contoso'
        $az.Calls.Count | Should -Be 1
        $az2 = New-Az -Exits @(0, 1)
        try { Invoke-AzSignIn -AzInvoker $az2.Invoker -TenantId $T -SubscriptionId $S } catch { $err = $_.Exception }
        $err.Reason | Should -Be 'signin-subscription'
        $err.Message | Should -Not -Match 'operator@|Contoso'
    }
    It 'ids that are not GUIDs are refused before az is started' {
        $az = New-Az
        { Invoke-AzSignIn -AzInvoker $az.Invoker -TenantId 'contoso.example & calc' -SubscriptionId $S } | Should -Throw '*not a GUID*'
        { Invoke-AzSignIn -AzInvoker $az.Invoker -TenantId $T -SubscriptionId '--help' } | Should -Throw '*not a GUID*'
        $az.Calls.Count | Should -Be 0
    }
    It 'the verb signs in, then runs the account guard; a wrong account after sign-in is refused (wrong-tenant)' {
        $w = New-TestWorld
        $r = Invoke-Stamp -Verb signin -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        Get-Calls | Should -Contain "az login --tenant $T"
        Get-Calls | Should -Contain "az account set --subscription $S"
        $r.output | Should -Match 'signed-in account: tenant id and subscription id both equal the values file'
        $r.output | Should -Match 'signin: (this sign-in is the stamp''s own|AZURE_CONFIG_DIR is set)'
        Edit-FakeState { param($s) $s.account.id = '99999999-9999-9999-9999-999999999999' }
        (Invoke-Stamp -Verb signin -Values $w.values).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'wrong-tenant'
    }
    It 'sign out removes every sign-in from the stamp''s own folder; twins: a folder the caller named is never touched, and a failure is said' {
        $saved = $env:AZURE_CONFIG_DIR
        try {
            $env:AZURE_CONFIG_DIR = $null
            $az = New-Az -Exits @(0)
            Invoke-AzSignOut -AzInvoker $az.Invoker
            ($az.Calls[0] -join ' ') | Should -Be 'account clear --output none'
            $err = $null
            try { Invoke-AzSignOut -AzInvoker (New-Az -Exits @(1)).Invoker } catch { $err = $_.Exception }
            $err.Reason | Should -Be 'signout-failed'
            $err.Message | Should -Not -Match 'operator@|Contoso'
            $env:AZURE_CONFIG_DIR = Join-Path ([System.IO.Path]::GetTempPath()) 'someone-elses'
            $az = New-Az -Exits @(0)
            try { Invoke-AzSignOut -AzInvoker $az.Invoker } catch { $err = $_.Exception }
            $err.Reason | Should -Be 'signout-shared-folder'
            $az.Calls.Count | Should -Be 0
        } finally { $env:AZURE_CONFIG_DIR = $saved }
    }
    It 'after a sign-out: status, stop and connect go on, and nothing opens a sign-in; twin: a change is refused by name' {
        $saved = $env:AZURE_CONFIG_DIR   # set on GitHub's Windows runner: there the stamp would refuse to sign out
        try {
            $env:AZURE_CONFIG_DIR = $null
            $w = New-TestWorld
            (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
            (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
            $r = Invoke-Stamp -Verb signout -Values $w.values -Typed @('')
            $r.exit | Should -Be 0 -Because $r.output
            $r.output | Should -Match 'Windows App still remembers you'
            $r.output | Should -Match 'the desktop stays on'
            Get-Calls | Should -Contain 'az account clear'
            # With nobody signed in, a row that needs the person says so in plain words: no failed read, no code word, nothing to turn on.
            $s = Invoke-Stamp -Verb status -Values $w.values
            $s.exit | Should -Be 0 -Because $s.output
            $row = Get-CardRow $w remote_sign_in
            "$($row.value) | $($row.text) | $($row.reason)" | Should -Be 'sign-in | Sign in to see this | '
            $s.output | Should -Match 'Remote sign-in: not looked at, because nobody is signed in'
            $s.output | Should -Not -Match 'operator-not-signed-in|the read failed'
            $s.output | Should -Not -Match ([regex]::Escape($Rules.remote_sign_in.clicks))
            (Invoke-Stamp -Verb stop -Values $w.values -Typed @('yes')).exit | Should -Be 0
            (Invoke-Stamp -Verb connect -Values $w.values).exit | Should -Be 0
            @(Get-Calls | Where-Object { $_ -like 'az login*' }).Count | Should -Be 0
            (Invoke-Stamp -Verb workstation -Values $w.values).exit | Should -Be 2
            (Get-LatestReadback $w).refusal | Should -Be 'operator-not-signed-in'
        } finally { $env:AZURE_CONFIG_DIR = $saved }
    }
    It 'signin is the only place a sign-in is started: no other file holds az login arguments, and no text says the stamp never signs in' {
        $files = Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'lib') -Recurse -Filter '*.ps1'
        foreach ($f in $files) { (Get-Content -LiteralPath $f.FullName -Raw) | Should -Not -Match 'never starts a sign-in' -Because $f.Name }
        @((Get-StampData 'live-clients').operator.signin.login_arguments)[0] | Should -Be 'login'
        @($files | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match 'signin\.login_arguments|\.login_arguments' } | ForEach-Object Name) | Should -Be @('AzCli.ps1')
    }
}

Describe 'the new ARM reads (data/live-clients.json arm.calls)' {
    BeforeAll {
        $script:V = @{ subscription_id = '44444444-4444-4444-4444-444444444444' }
        $script:Rg = '/subscriptions/44444444-4444-4444-4444-444444444444/resourceGroups/rg-stamp-example/providers'
    }
    It 'each new call names a Learn page and builds the documented URL' {
        $calls = (Get-StampData 'live-clients').arm.calls
        foreach ($k in 'GetVirtualMachine', 'GetSessionHost', 'GetDesktop', 'GetWorkspace') { [string] $calls[$k].learn | Should -Match '^https://learn\.microsoft\.com/' -Because $k }
        (New-ArmClientRequest -Name GetVirtualMachine -Values $V -Arguments @{ id = "$Rg/Microsoft.Compute/virtualMachines/stamp-sh-0" }).url | Should -Be "https://management.azure.com$Rg/Microsoft.Compute/virtualMachines/stamp-sh-0?`$expand=instanceView&api-version=2024-07-01"
        (New-ArmClientRequest -Name GetSessionHost -Values $V -Arguments @{ id = "$Rg/Microsoft.DesktopVirtualization/hostPools/stamp-hp"; name = 'stamp-sh-0' }).url | Should -Be "https://management.azure.com$Rg/Microsoft.DesktopVirtualization/hostPools/stamp-hp/sessionHosts/stamp-sh-0?api-version=2024-04-03"
        (New-ArmClientRequest -Name GetDesktop -Values $V -Arguments @{ id = "$Rg/Microsoft.DesktopVirtualization/applicationGroups/stamp-dag"; name = 'SessionDesktop' }).url | Should -Be "https://management.azure.com$Rg/Microsoft.DesktopVirtualization/applicationGroups/stamp-dag/desktops/SessionDesktop?api-version=2024-04-03"
        (New-ArmClientRequest -Name GetWorkspace -Values $V -Arguments @{ id = "$Rg/Microsoft.DesktopVirtualization/workspaces/stamp-ws" }).url | Should -Be "https://management.azure.com$Rg/Microsoft.DesktopVirtualization/workspaces/stamp-ws?api-version=2024-04-03"
        foreach ($k in 'GetVirtualMachine', 'GetSessionHost', 'GetDesktop', 'GetWorkspace') { [string] $calls[$k].method | Should -Be 'GET' }
    }
    It 'an id of another type, or one that could change the URL, is refused' {
        foreach ($bad in "$Rg/Microsoft.Storage/storageAccounts/x", "$Rg/Microsoft.Compute/virtualMachines/x?y=1", "$Rg/Microsoft.Compute/virtualMachines/x/extensions/y", 'https://example.org/') {
            { New-ArmClientRequest -Name GetVirtualMachine -Values $V -Arguments @{ id = $bad } } | Should -Throw '*is not the id of one*'
        }
    }
    It 'the power state is the instance view status with the data prefix' {
        Get-ArmPowerState ([pscustomobject]@{ statuses = @([pscustomobject]@{ code = 'ProvisioningState/succeeded' }, [pscustomobject]@{ code = 'PowerState/deallocated' }) }) | Should -Be 'deallocated'
        Get-ArmPowerState ([pscustomobject]@{ statuses = @() }) | Should -BeNullOrEmpty
    }
    Context 'the LIVE Arm client over a scripted transport (the lines the fakes never run)' {
        BeforeAll {
            $script:ArmId = '/subscriptions/44444444-4444-4444-4444-444444444444/resourceGroups/rg-stamp-example/providers'
            $script:Desk = '11111111-1111-1111-1111-111111111111'; $script:Space = '22222222-2222-2222-2222-222222222222'
            $script:Bodies = [ordered]@{
                '/resources\?'        = @{ value = @(
                        @{ id = "$ArmId/Microsoft.Compute/virtualMachines/stamp-sh-0"; type = 'Microsoft.Compute/virtualMachines' }
                        @{ id = "$ArmId/Microsoft.DesktopVirtualization/hostPools/stamp-hp"; type = 'Microsoft.DesktopVirtualization/hostpools' }
                        @{ id = "$ArmId/Microsoft.DesktopVirtualization/applicationGroups/stamp-dag"; type = 'Microsoft.DesktopVirtualization/applicationgroups' }
                        @{ id = "$ArmId/Microsoft.DesktopVirtualization/workspaces/stamp-ws"; type = 'Microsoft.DesktopVirtualization/workspaces' }) }
                '/virtualMachines/'   = @{ properties = @{ vmId = 'vm-unique'; securityProfile = @{ encryptionAtHost = $true }; instanceView = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }, @{ code = 'PowerState/running' }) } } }
                '/sessionHosts/'      = @{ properties = @{ status = 'Available'; lastHeartBeat = '2026-01-02T03:04:05Z'; assignedUser = 'operator@example.onmicrosoft.com' } }
                '/desktops/'          = @{ properties = @{ objectId = $Desk } }
                '/workspaces/'        = @{ properties = @{ objectId = $Space } }
            }
            function New-LiveArmForTest {
                param([int] $Status = 200)
                $tokens = [pscustomobject]@{}; $tokens | Add-Member ScriptMethod Get { param($Resource) "token-for-$Resource" }
                $bodies = $script:Bodies; $answer = $Status
                $wire = { param($Request)
                    foreach ($k in $bodies.Keys) { if ($Request.url -match $k) { return [ordered]@{ status = $(if ($k -like '*resources*') { 200 } else { $answer }); headers = @{}; body = ($bodies[$k] | ConvertTo-Json -Depth 8) } } }
                    throw "no scripted answer for $($Request.url)" }.GetNewClosure()
                New-LiveArmClient -Transport (New-LiveTransportClient -TokenProvider $tokens -Transport $wire -Sleeper { }) -Values $script:V
            }
        }
        It 'each read returns what the answer holds' {
            $arm = New-LiveArmForTest
            $vm = $arm.GetVirtualMachine("$ArmId/Microsoft.Compute/virtualMachines/stamp-sh-0")
            $vm.power_state | Should -Be 'running'; $vm.encryption_at_host | Should -BeTrue; $vm.vm_id | Should -Be 'vm-unique'
            $h = $arm.GetSessionHost("$ArmId/Microsoft.DesktopVirtualization/hostPools/stamp-hp", 'stamp-sh-0')
            $h.status | Should -Be 'Available'; $h.assigned_user | Should -Be 'operator@example.onmicrosoft.com'
            $arm.GetDesktopObjectId("$ArmId/Microsoft.DesktopVirtualization/applicationGroups/stamp-dag") | Should -Be $Desk
            $arm.GetWorkspaceObjectId("$ArmId/Microsoft.DesktopVirtualization/workspaces/stamp-ws") | Should -Be $Space
        }
        It 'a 404 is not there ($null); a 403 is a refusal, never not there' {
            (New-LiveArmForTest -Status 404).GetVirtualMachine("$ArmId/Microsoft.Compute/virtualMachines/stamp-sh-0") | Should -BeNullOrEmpty
            { (New-LiveArmForTest -Status 403).GetVirtualMachine("$ArmId/Microsoft.Compute/virtualMachines/stamp-sh-0") } | Should -Throw '*403*'
        }
        It 'the status card over it reads ready, and the plan reads encryption at host from the VM' {
            $fake = New-FakeClients
            $clients = @{ arm = (New-LiveArmForTest); graph = $fake.graph; bootstrap = $fake.bootstrap; clock = $fake.clock }
            $values = @{ resource_group_name = 'rg-stamp-example'; desktop_user_upn = 'operator@example.onmicrosoft.com'; subscription_id = $V.subscription_id }
            $null = New-TestWorld
            $card = Get-StatusCard -Clients $clients -V $values -Current @{ state = 'applied'; enforced = $false }
            @($card.connect_ready.reasons) -join '; ' | Should -BeNullOrEmpty
            $card.connect_ready.ready | Should -BeTrue
            (Resolve-EncryptionAtHost -Clients $clients -V $values).source | Should -Be 'vm'
        }
    }
    It 'the fake and the live client have the same new methods' {
        $live = New-StampClientsLiveForTest
        $fake = New-FakeClients
        foreach ($m in 'GetVirtualMachine', 'GetSessionHost', 'GetDesktopObjectId', 'GetWorkspaceObjectId') { $live.arm.PSObject.Methods[$m] | Should -Not -BeNullOrEmpty; $fake.arm.PSObject.Methods[$m] | Should -Not -BeNullOrEmpty }
        foreach ($m in 'HasHandler', 'Open') { $live.launcher.PSObject.Methods[$m] | Should -Not -BeNullOrEmpty; $fake.launcher.PSObject.Methods[$m] | Should -Not -BeNullOrEmpty }
        $live.bootstrap.PSObject.Methods['SignIn'] | Should -Not -BeNullOrEmpty; $fake.bootstrap.PSObject.Methods['SignIn'] | Should -Not -BeNullOrEmpty
    }
}
