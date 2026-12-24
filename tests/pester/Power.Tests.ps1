# stamp stop, stamp start and the start stamp connect does first (lib/Power.ps1, data/connect.json power), on the fakes, and the
# three ARM calls of the live client over a scripted transport. Each refusal has a twin that goes through.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Rules = (Get-StampData 'connect').power
    $script:Yes = [string] (Get-StampData 'confirmations').phrases.stop
    $script:world = New-TestWorld
    $p = Invoke-Stamp -Verb plan -Values $world.values
    $a = Invoke-Stamp -Verb apply -Values $world.values -Typed @($script:Typed.apply)
    if ($p.exit -ne 0 -or $a.exit -ne 0) { throw "setup: $($p.output) $($a.output)" }
    $script:Built = Get-Content -LiteralPath (Join-Path $env:STAMP_FAKE_STATE_DIR 'fake-state.json') -Raw
    $script:V = Get-StampValues -Path $world.values
    $script:Current = Read-JsonFile (Join-Path $world.state 'current.json')
    function Reset-World { param([string] $Power = 'running', [string] $HostStatus = 'Available') Set-Content -LiteralPath (Join-Path $env:STAMP_FAKE_STATE_DIR 'fake-state.json') -Value $script:Built -NoNewline; Edit-FakeState { param($s) $s.launcher_calls = @(); $s.calls = @() }; $s = Read-FakeState; $s.vm.power_state = $Power; $s.session_host.status = $HostStatus; Save-FakeState $s }
    function Get-Posts { @((Read-FakeState).calls | Where-Object { $_ -like 'POST vm*' }) }
    function Get-Slept { $n = 0; foreach ($c in @((Read-FakeState).calls)) { if ($c -match '^sleep (\d+)$') { $n += [int] $Matches[1] } }; $n }
    function Get-Args { @{ Clients = (New-FakeClients); V = $script:V; Current = $script:Current; Account = [string] $script:V.state_storage_account; StateDir = [string] $script:V.state_dir } }
    # The verb's own function in this process: its refusal name ('' when it ended well), and the card it left.
    function Invoke-Power {
        param([ValidateSet('stop', 'start', 'connect')][string] $Do)
        $rb = New-Readback -Verb $Do -RunId ('0' * 12) -Clients 'fake'
        $a = Get-Args; $why = ''
        Mock Read-TypedLine { $script:Asked = $true; $script:Yes }
        Mock Write-StampLog { $script:Log.Add($Message) }
        $script:Asked = $false; $script:Log = [System.Collections.Generic.List[string]]::new()
        try {
            switch ($Do) { 'stop' { Invoke-StampStop @a -Readback $rb } 'start' { $null = Start-StampDesktop @a -Readback $rb } 'connect' { Invoke-StampConnect @a -Readback $rb } }
        } catch { $ex = $_.Exception; while ($null -ne $ex.InnerException -and -not ($ex -is [StampRefusal])) { $ex = $ex.InnerException }; $why = $(if ($ex -is [StampRefusal]) { [string] $ex.Reason } else { "ERROR $($ex.Message)" }) }
        [ordered]@{ why = $why; card = $rb.card; power = $(if ($rb.card) { [string] @($rb.card.rows | Where-Object { $_.id -eq 'power' })[0].value } else { '' }); log = ($Log -join "`n") }
    }
}

Describe 'stamp stop' {
    BeforeEach { Reset-World }
    It 'as a verb: asks once, asks Azure once, ends when Azure says deallocated, and the card says Off' {
        $r = Invoke-Stamp -Verb stop -Values $world.values -Typed @($Yes)
        $r.exit | Should -Be 0 -Because $r.output
        @(Get-Posts) | Should -Be @('POST vm deallocate')
        (Read-FakeState).vm.power_state | Should -Be 'deallocated'
        $card = (Get-LatestReadback $world).card
        $row = { param($Id) @($card.rows | Where-Object { $_.id -eq $Id })[0] }
        (& $row 'power').text | Should -Be 'Off'
        (& $row 'desktop_ready').text | Should -Be 'Not while it is off' -Because 'the service still says Available from before'
        (Read-FakeState).session_host.status | Should -Be 'Available'
        $card.connect_ready.ready | Should -BeTrue -Because 'connect starts it'
        $r.output | Should -Match 'Small costs stay: the disk and a little storage'
        $r.output | Should -Not -Match ([regex]::Escape([string] $V.desktop_user_upn))
    }
    It 'twin: no answer to the question, nothing is asked of Azure' {
        $r = Invoke-Stamp -Verb stop -Values $world.values -Typed @('')
        $r.exit | Should -Be 2
        (Get-LatestReadback $world).refusal | Should -Be 'confirm-phrase-empty'
        @(Get-Posts).Count | Should -Be 0
    }
    It 'the question fits who is on the desktop: <who>' -ForEach @(
        @{ who = 'nobody'; states = @(); throws = $false; phrase = 'stop' }
        @{ who = 'a session that is ending'; states = @('LogOff'); throws = $false; phrase = 'stop' }
        @{ who = 'someone active'; states = @('Active'); throws = $false; phrase = 'stop_open_session' }
        @{ who = 'a disconnected session'; states = @('Disconnected'); throws = $false; phrase = 'stop_open_session' }
        @{ who = 'a word nobody has seen before'; states = @('SomethingNew'); throws = $false; phrase = 'stop_open_session' }
        @{ who = 'the sessions could not be read'; states = @(); throws = $true; phrase = 'stop_sessions_unread' }
    ) {
        Edit-FakeState { param($s) $s.user_sessions = @($states); $s.user_sessions_throw = $throws }
        $script:Picked = ''
        Mock Confirm-TypedPhrase { $script:Picked = $Name; $true }
        (Invoke-Power stop).why | Should -Be ''
        $Picked | Should -Be $phrase
    }
    It 'a desktop shut down from inside Windows is still charged for: the same stop ends that, and asks nothing' {
        Reset-World -Power 'stopped' -HostStatus 'Shutdown'
        $r = Invoke-Power stop
        $r.why | Should -Be ''; $r.power | Should -Be 'deallocated'
        $Asked | Should -BeFalse -Because 'nobody has work open on a machine that is off'
        @(Get-Posts) | Should -Be @('POST vm deallocate')
    }
    It 'already deallocated: ends well, asks nothing and sends nothing' {
        Reset-World -Power 'deallocated'
        $r = Invoke-Power stop
        $r.why | Should -Be ''; $Asked | Should -BeFalse; @(Get-Posts).Count | Should -Be 0
    }
    It 'on its way off already: waits for that, and sends nothing' {
        Reset-World -Power 'deallocating'
        Edit-FakeState { param($s) $s.vm['next'] = 'deallocated'; $s.vm['reads'] = 2 }
        $r = Invoke-Power stop
        $r.why | Should -Be ''; $r.power | Should -Be 'deallocated'; @(Get-Posts).Count | Should -Be 0
    }
    It 'Azure takes the stop and never says deallocated: refused by name after the time in data, and the card says what is true' {
        Edit-FakeState { param($s) $s.power_stuck = $true }
        $r = Invoke-Power stop
        $r.why | Should -Be 'desktop-stop-late'
        $r.power | Should -Be 'deallocating'
        Get-Slept | Should -Be (60 * $Rules.stop_minutes)
    }
    It 'a power word this stamp does not know: refused, nothing is sent; an unread one too' {
        Reset-World -Power 'dreaming'
        (Invoke-Power stop).why | Should -Be 'desktop-power-unknown'
        Edit-FakeState { param($s) $s.vm.power_state = 'running'; $s.vm_read_throws = $true }
        (Invoke-Power stop).why | Should -Be 'desktop-power-unread'
        @(Get-Posts).Count | Should -Be 0
    }
}

Describe 'which machine: exactly one with the stamp''s tag' {
    BeforeEach { Reset-World }
    It '<do>: two machines with the tag are refused by name and neither is touched; no machine is refused by name' -ForEach @(@{ do = 'stop' }, @{ do = 'start' }) {
        $type = (Get-StampData 'connect').resource_types.virtual_machine
        Edit-FakeState { param($s) $vm = @($s.azure_resources | Where-Object { $_.type -eq $type })[0]; $two = $vm | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable; $two.id += '-b'; $s.azure_resources = @($s.azure_resources) + @($two) }
        (Invoke-Power $do).why | Should -Be 'desktop-ambiguous'
        Edit-FakeState { param($s) $s.azure_resources = @($s.azure_resources | Where-Object { $_.type -ne $type }) }
        (Invoke-Power $do).why | Should -Be 'desktop-missing'
        @(Get-Posts).Count | Should -Be 0
    }
    It 'nothing stamped: refused by name (<do>)' -ForEach @(@{ do = 'stop' }, @{ do = 'start' }) {
        $saved = $script:Current
        try { $script:Current = $null; (Invoke-Power $do).why | Should -Be 'nothing-stamped' } finally { $script:Current = $saved }
    }
    It 'a 403 names the role the stamp needs (<do>)' -ForEach @(@{ do = 'stop'; from = 'running' }, @{ do = 'start'; from = 'deallocated' }) {
        Reset-World -Power $from
        Edit-FakeState { param($s) $s.power_forbidden = $true }
        (Invoke-Power $do).why | Should -Be 'desktop-power-role'
        $Rules.refusals.role | Should -Match 'Contributor role on the stamp''s resource group'
        @((Get-StampData 'identity-permissions').azure_roles | ForEach-Object { [string] $_.name }) | Should -Contain 'Contributor' -Because 'the identity holds it already: no new role'
    }
}

Describe 'stamp start, and stamp connect on a desktop that is off' {
    BeforeEach { Reset-World -Power 'deallocated' -HostStatus 'Unavailable' }
    It 'connect as a verb: one start, waits until it runs and is ready, then opens it' {
        $r = Invoke-Stamp -Verb connect -Values $world.values
        $r.exit | Should -Be 0 -Because $r.output
        @(Get-Posts) | Should -Be @('POST vm start')
        @((Read-FakeState).launcher_calls).Count | Should -Be 1
        $card = (Get-LatestReadback $world).card
        @($card.rows | Where-Object { $_.id -eq 'power' })[0].value | Should -Be 'running' -Because 'the card is read after the start'
        $card.connect_ready.ready | Should -BeTrue
    }
    It 'start as a verb: the same start, and nothing is opened' {
        $r = Invoke-Stamp -Verb start -Values $world.values
        $r.exit | Should -Be 0 -Because $r.output
        @(Get-Posts) | Should -Be @('POST vm start')
        @((Read-FakeState).launcher_calls).Count | Should -Be 0
    }
    It 'a desktop that runs is never started again (<do>)' -ForEach @(@{ do = 'start' }, @{ do = 'connect' }) {
        Reset-World
        (Invoke-Power $do).why | Should -Be ''
        @(Get-Posts).Count | Should -Be 0
    }
    It 'stopped, starting, stopping and deallocating all end in a desktop that runs: <from>' -ForEach @(@{ from = 'stopped'; next = ''; posts = 1 }, @{ from = 'starting'; next = 'running'; posts = 0 }, @{ from = 'stopping'; next = 'stopped'; posts = 1 }, @{ from = 'deallocating'; next = 'deallocated'; posts = 1 }) {
        Reset-World -Power $from -HostStatus 'Unavailable'
        if ($next) { Edit-FakeState { param($s) $s.vm['next'] = $next; $s.vm['reads'] = 3 } }
        $r = Invoke-Power connect
        $r.why | Should -Be '' -Because $r.log
        $r.power | Should -Be 'running'
        @(Get-Posts).Count | Should -Be $posts
        @((Read-FakeState).launcher_calls).Count | Should -Be 1
    }
    It 'stop, then connect at once: "Available" from before the stop does not count; the heartbeat after the start does' {
        Reset-World
        (Invoke-Power stop).why | Should -Be ''
        $old = [string] (Read-FakeState).session_host.last_heartbeat
        (Read-FakeState).session_host.status | Should -Be 'Available'
        Edit-FakeState { param($s) $s.host_reads = 0 }
        $r = Invoke-Power connect
        $r.why | Should -Be ''; $r.log | Should -Match 'a new heartbeat'
        [string] (Read-FakeState).session_host.last_heartbeat | Should -Not -Be $old
    }
    It 'a heartbeat that stands still: "Available" counts after the minutes in data, not at once and not never' {
        Reset-World -Power 'deallocated'
        Edit-FakeState { param($s) $s.host_keeps_word = $true }
        $r = Invoke-Power connect
        $r.why | Should -Be ''; $r.log | Should -Match 'the heartbeat did not move'
        Get-Slept | Should -BeGreaterOrEqual (60 * $Rules.steady_minutes)
        Get-Slept | Should -BeLessThan (60 * $Rules.ready_minutes)
        $Rules.steady_minutes | Should -BeLessThan $Rules.ready_minutes
    }
    It 'a read that fails in between starts those minutes again; a word that is not ready ends the doubt' {
        $clients = New-FakeClients
        $words = [System.Collections.Generic.Queue[string]]::new()
        $clients.arm | Add-Member -Force ScriptMethod GetSessionHost { param($hostPoolId, $name) $null = $hostPoolId, $name; $w = $(if ($words.Count -gt 0) { $words.Dequeue() } else { 'Available' }); if ($w -eq 'fail') { throw 'fake: no answer' }; [ordered]@{ status = $w; last_heartbeat = 'old'; assigned_user = '' } }.GetNewClosure()
        $polls = [int] (60 * $Rules.steady_minutes / $Rules.poll_seconds)
        foreach ($i in 1..($polls - 1)) { $words.Enqueue('Available') }; $words.Enqueue('fail')
        Wait-DesktopReady -Clients $clients -HostPoolId 'x' -Before 'old' -SeenNotReady $false
        Get-Slept | Should -Be (2 * 60 * $Rules.steady_minutes)
        Reset-World
        foreach ($w in 'Available', 'Unavailable', 'Available') { $words.Enqueue($w) }
        Wait-DesktopReady -Clients $clients -HostPoolId 'x' -Before 'old' -SeenNotReady $false
        Get-Slept | Should -Be (2 * $Rules.poll_seconds)
    }
    It 'nothing could be read while the desktop was off: the first heartbeat after the start is only the mark, never the proof; twin: the next new one is' {
        $clients = New-FakeClients
        $beats = [System.Collections.Generic.Queue[string]]::new()
        $clients.arm | Add-Member -Force ScriptMethod GetSessionHost { param($hostPoolId, $name) $null = $hostPoolId, $name; [ordered]@{ status = 'Available'; last_heartbeat = $(if ($beats.Count -gt 0) { $beats.Dequeue() } else { 'new' }); assigned_user = '' } }.GetNewClosure()
        $beats.Enqueue('old'); $beats.Enqueue('old')
        Wait-DesktopReady -Clients $clients -HostPoolId 'x' -Before $null -SeenNotReady $false
        Get-Slept | Should -Be (2 * $Rules.poll_seconds)
    }
    It 'each wait is refused by its own name after its own time: it never runs; it runs and is never ready' {
        Edit-FakeState { param($s) $s.power_stuck = $true }
        $r = Invoke-Power start
        $r.why | Should -Be 'desktop-start-late'; $r.power | Should -Be 'starting'
        Get-Slept | Should -Be (60 * $Rules.start_minutes)
        Reset-World -Power 'deallocated' -HostStatus 'Unavailable'
        Edit-FakeState { param($s) $s.host_reads = 1000 }
        $r = Invoke-Power connect
        $r.why | Should -Be 'desktop-ready-late'; $r.power | Should -Be 'running'
        @((Read-FakeState).launcher_calls).Count | Should -Be 0
        # Twin and retry: the second try reads first and sends no second start.
        (Invoke-Power connect).why | Should -Be 'connect-not-ready' -Because 'it runs, and the service still says Unavailable'
        Edit-FakeState { param($s) $s.session_host.reads = 0 }
        (Invoke-Power connect).why | Should -Be ''
        @(Get-Posts) | Should -Be @('POST vm start')
    }
    It 'Azure takes the start and turns it off again: refused at once by name, not after the full wait' {
        Edit-FakeState { param($s) $s.start_falls_back = $true }
        (Invoke-Power start).why | Should -Be 'desktop-start-failed'
        Get-Slept | Should -BeLessThan 60
    }
    It 'the desktop belongs to someone else: connect refuses before it starts anything' {
        Edit-FakeState { param($s) $s.session_host.assigned_user = 'other@example.onmicrosoft.com' }
        (Invoke-Power connect).why | Should -Be 'connect-not-ready'
        @(Get-Posts).Count | Should -Be 0
    }
}

Describe 'the run lock: a stop or a start never overlaps a plan, an apply, an undo or the workstation step' {
    BeforeEach { Reset-World }
    It 'held by another run: <verb> is refused by name and Azure is asked nothing; twin: free again, it goes on' -ForEach @(@{ verb = 'stop'; from = 'running' }, @{ verb = 'start'; from = 'deallocated' }, @{ verb = 'connect'; from = 'deallocated' }, @{ verb = 'workstation'; from = 'running' }) {
        Reset-World -Power $from -HostStatus $(if ($from -eq 'running') { 'Available' } else { 'Unavailable' })
        $lock = Lock-StateAccount -Account ([string] $V.state_storage_account) -StateDir ([string] $V.state_dir)
        try {
            $r = Invoke-Stamp -Verb $verb -Values $world.values -Typed @($Yes)
            $r.exit | Should -Be 2 -Because $r.output
            (Get-LatestReadback $world).refusal | Should -Be 'state-run-in-progress'
            @(Get-Posts).Count | Should -Be 0
        } finally { $lock.Dispose() }
        (Invoke-Stamp -Verb $verb -Values $world.values -Typed @($Yes)).exit | Should -Be 0
    }
    It 'the other way round: while a stop waits for its answer, a plan is refused' {
        $script:Seen = ''
        Mock Confirm-TypedPhrase { $script:Seen = $(try { (Lock-StateAccount -Account ([string] $V.state_storage_account) -StateDir ([string] $V.state_dir)).Dispose(); 'free' } catch { [string] $_.Exception.Reason }); $true }
        (Invoke-Power stop).why | Should -Be ''
        $Seen | Should -Be 'state-run-in-progress' -Because "plan and apply take this same lock"
        { (Lock-StateAccount -Account ([string] $V.state_storage_account) -StateDir ([string] $V.state_dir)).Dispose() } | Should -Not -Throw
    }
    It 'another run takes the lock right after a build: the refusal says that the desktop is built' {
        $lock = Lock-StateAccount -Account ([string] $V.state_storage_account) -StateDir ([string] $V.state_dir)
        try {
            $e = { Invoke-WorkstationAfterApply -Clients (New-FakeClients) -V $V -Readback (New-Readback -Verb apply -RunId ('0' * 12) -Clients 'fake') -Account ([string] $V.state_storage_account) -StateDir ([string] $V.state_dir) } | Should -Throw -PassThru
            $e.Exception.Reason | Should -Be 'workstation-stopped'
        } finally { $lock.Dispose() }
        (Get-StampData 'ui').refusals.known['workstation-stopped'].message | Should -Match '^The desktop is built'
    }
    It 'connect to a desktop that runs needs no lock' {
        $lock = Lock-StateAccount -Account ([string] $V.state_storage_account) -StateDir ([string] $V.state_dir)
        try { (Invoke-Power connect).why | Should -Be '' } finally { $lock.Dispose() }
    }
}

Describe 'the live Arm client: the three calls' {
    BeforeAll {
        $script:Vm = '/subscriptions/44444444-4444-4444-4444-444444444444/resourceGroups/rg-stamp-example/providers/Microsoft.Compute/virtualMachines/stamp-sh-0'
        $script:Pool = '/subscriptions/44444444-4444-4444-4444-444444444444/resourceGroups/rg-stamp-example/providers/Microsoft.DesktopVirtualization/hostPools/stamp-hp'
        function New-Arm { param([scriptblock] $Answer)
            $script:Sent = [System.Collections.Generic.List[object]]::new()
            $tokens = [pscustomobject]@{}; $tokens | Add-Member ScriptMethod Get { param($Resource) "token-for-$Resource" }
            $sent = $script:Sent; $reply = $Answer
            $wire = { param($Request) $sent.Add([ordered]@{ method = $Request.method; url = $Request.url; body = $Request.body }); & $reply $Request }.GetNewClosure()
            New-LiveArmClient -Transport (New-LiveTransportClient -TokenProvider $tokens -Transport $wire -Sleeper { }) -Values @{ subscription_id = '44444444-4444-4444-4444-444444444444' }
        }
    }
    It 'stop and start are a POST with no body to the documented address, 200 and 202 alike; hibernate is never sent' {
        $arm = New-Arm { [ordered]@{ status = 202; headers = @{}; body = '' } }
        $arm.DeallocateVirtualMachine($Vm)
        $arm = New-Arm { [ordered]@{ status = 200; headers = @{}; body = '' } }
        $arm.StartVirtualMachine($Vm)
        "$($Sent[0].method) $($Sent[0].url)" | Should -Be "POST https://management.azure.com$Vm/start?api-version=2024-07-01"
        $Sent[0].body | Should -BeNullOrEmpty
        (New-ArmClientRequest -Name DeallocateVirtualMachine -Values @{ subscription_id = '44444444-4444-4444-4444-444444444444' } -Arguments @{ id = $Vm }).url | Should -Be "https://management.azure.com$Vm/deallocate?api-version=2024-07-01"
        { $arm.StartVirtualMachine($Pool) } | Should -Throw '*is not the id of one*'
    }
    It 'the sessions: the state words of every page, and nothing that names a person; a 403 is a refusal, never nobody' {
        $arm = New-Arm { param($Request)
            $row = { param($State) @{ name = 'x'; properties = @{ sessionState = $State; userPrincipalName = 'someone@example.org' } } }
            if ($Request.url -match 'page=2') { [ordered]@{ status = 200; headers = @{}; body = (@{ value = @((& $row 'Disconnected')) } | ConvertTo-Json -Depth 6) } }
            else { [ordered]@{ status = 200; headers = @{}; body = (@{ value = @((& $row 'Active')); nextLink = 'https://management.azure.com/next?page=2' } | ConvertTo-Json -Depth 6) } } }
        @($arm.ListUserSessionStates($Pool)) | Should -Be @('Active', 'Disconnected')
        $Sent[0].url | Should -Be "https://management.azure.com$Pool/userSessions?api-version=2024-04-03"
        { (New-Arm { [ordered]@{ status = 403; headers = @{}; body = '' } }).ListUserSessionStates($Pool) } | Should -Throw '*403*'
    }
    It 'each call names its Learn page; every wait and word is in data' {
        $calls = (Get-StampData 'live-clients').arm.calls
        foreach ($k in 'DeallocateVirtualMachine', 'StartVirtualMachine', 'ListUserSessions') { [string] $calls[$k].learn | Should -Match '^https://learn\.microsoft\.com/' }
        $words = (Get-StampData 'connect').card.power.texts
        foreach ($w in @($Rules.on) + @($Rules.off) + @($Rules.moving)) { $words.ContainsKey([string] $w) | Should -BeTrue -Because $w }
        $ui = Get-StampData 'ui'
        foreach ($w in @($Rules.on) + @($Rules.off) + @($Rules.moving)) { $ui.desktop.power.ContainsKey([string] $w) | Should -BeTrue -Because $w; $ui.states.ContainsKey([string] $ui.desktop.power[$w].state) | Should -BeTrue }
        foreach ($s in @($Rules.steps.Values)) { $ui.desktop.steps.ContainsKey([string] $s.id) | Should -BeTrue -Because $s.id }
        foreach ($p in @($Rules.sessions.phrases.Values)) { $ui.confirm.buttons.ContainsKey([string] $p) | Should -BeTrue -Because $p }
    }
}
