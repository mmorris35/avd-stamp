# Check 6: the per-run state firewall rule, its cleanup, the leftover twin (killed process) and the egress re-check.
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1'); $script:fw = Get-StampData 'state-firewall' }

Describe 'Invoke-WithStateFirewall (unit against the fake storage; rules are {value} with no name, as in Azure)' {
    BeforeEach {
        $script:w = New-TestWorld; $script:c = New-FakeClients; $script:rb = New-Readback -Verb plan -RunId 'abcdef012345' -Clients fake
        $script:sd = $w.state
        $script:recDir = Join-Path $sd 'firewall'
    }
    It 'adds the operator egress rule for the body and removes it after, restoring Disabled, with no record left' {
        $box = @{ seen = $null; rec = $null }
        Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body {
            $s = Read-FakeState; $box.seen = @($s.storage.ststampexample.rules)
            $box.rec = Get-Content -LiteralPath (Join-Path $recDir 'abcdef012345.json') -Raw | ConvertFrom-Json -AsHashtable
            $s.storage.ststampexample.public_network_access
        } | Should -Be $fw.public_network_access_during_run
        @($box.seen).Count | Should -Be 1
        $box.seen[0].value | Should -Be '203.0.113.10'
        $box.rec.ip | Should -Be '203.0.113.10'
        $box.rec.preexisting | Should -BeFalse
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
        (Read-FakeState).storage.ststampexample.public_network_access | Should -Be $fw.public_network_access_between_runs
        @(Get-ChildItem -LiteralPath $recDir -Filter *.json).Count | Should -Be 0
        $rb.state_network.stamp_rules_remaining | Should -Be 0
        $rb.state_network.public_network_access | Should -Be 'Disabled'
    }
    It 'removes the rule even when the body throws (finally)' {
        { Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body { throw 'boom' } } | Should -Throw 'boom'
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
        (Read-FakeState).storage.ststampexample.public_network_access | Should -Be 'Disabled'
    }
    It 'twin [B3]: AddIpRule throws, and the account still ends Disabled' {
        Edit-FakeState { param($s) $s.add_ip_rule_throws = $true }
        { Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body { 1 } } | Should -Throw '*AddIpRule failed*'
        (Read-FakeState).storage.ststampexample.public_network_access | Should -Be $fw.public_network_access_between_runs
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
    }
    It 'removes the address named in a leftover run record first, and counts it' {
        New-Item -ItemType Directory -Path $recDir -Force | Out-Null
        @{ run_id = 'deadbeef0000'; account = 'ststampexample'; ip = '198.51.100.7'; preexisting = $false } | ConvertTo-Json | Set-Content (Join-Path $recDir 'deadbeef0000.json')
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @(@{ value = '198.51.100.7'; action = 'Allow' }) }
        Start-StampLogCapture
        Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body { 1 } | Out-Null
        $rb.state_network.leftover_rules_removed | Should -Be 1
        (Get-StampLogLines) -join "`n" | Should -Match 'removed leftover rule for 198\.51\.100\.7 \(run deadbeef0000'
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
        Test-Path (Join-Path $recDir 'deadbeef0000.json') | Should -BeFalse
    }
    It 'twin [J2-1/B2]: an address in no run record survives both the cleanup and a normal run' {
        New-Item -ItemType Directory -Path $recDir -Force | Out-Null
        @{ run_id = 'deadbeef0000'; account = 'ststampexample'; ip = '198.51.100.7'; preexisting = $false } | ConvertTo-Json | Set-Content (Join-Path $recDir 'deadbeef0000.json')
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @(@{ value = '198.51.100.9'; action = 'Allow' }, @{ value = '198.51.100.7'; action = 'Allow' }) }
        Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body { 1 } | Out-Null
        $rules = @((Read-FakeState).storage.ststampexample.rules)
        $rules.Count | Should -Be 1
        $rules[0].value | Should -Be '198.51.100.9'
        $rb.state_network.leftover_rules_removed | Should -Be 1
    }
    It 'twin [B2]: an operator rule that equals the egress address is preexisting: nothing added, nothing removed' {
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @(@{ value = '203.0.113.10'; action = 'Allow' }) }
        Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body { @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 1 } | Out-Null
        $rules = @((Read-FakeState).storage.ststampexample.rules)
        $rules.Count | Should -Be 1
        $rules[0].value | Should -Be '203.0.113.10'
        $rb.state_network.stamp_rules_remaining | Should -Be 0
    }
    It 'twin [B2]: a leftover record marked preexisting never removes its address' {
        New-Item -ItemType Directory -Path $recDir -Force | Out-Null
        @{ run_id = 'deadbeef0000'; account = 'ststampexample'; ip = '198.51.100.7'; preexisting = $true } | ConvertTo-Json | Set-Content (Join-Path $recDir 'deadbeef0000.json')
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @(@{ value = '198.51.100.7'; action = 'Allow' }) }
        @(Remove-LeftoverStampRules -Storage $c.storage -Account ststampexample -StateDir $sd).Count | Should -Be 0
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 1
    }
    It 'a leftover record for another account is left alone' {
        New-Item -ItemType Directory -Path $recDir -Force | Out-Null
        @{ run_id = 'deadbeef0000'; account = 'otheraccount'; ip = '198.51.100.7'; preexisting = $false } | ConvertTo-Json | Set-Content (Join-Path $recDir 'deadbeef0000.json')
        @(Remove-LeftoverStampRules -Storage $c.storage -Account ststampexample -StateDir $sd).Count | Should -Be 0
        Test-Path (Join-Path $recDir 'deadbeef0000.json') | Should -BeTrue
    }
    It 'the fake models Azure: rules carry no name' {
        Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body {
            (Read-FakeState).storage.ststampexample.rules[0].ContainsKey('name') | Should -BeFalse
        } | Out-Null
    }
    It 'twin: an egress change mid-run names the 403 cause (v1k 3.4 [K])' {
        Edit-FakeState { param($s) $s.egress_after_body = '198.51.100.200' }
        $e = { Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body { $c.terraform.Apply('x', $null, $null, @()) } } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'egress-changed'
        $e.Exception.Message | Should -Match '403'
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
    }
    It 'ConvertTo-NamedStorageError names the egress change for a 403, and RBAC when the address is unchanged' {
        (ConvertTo-NamedStorageError -Status 403 -ExpectedEgress 203.0.113.10 -CurrentEgress 198.51.100.200).Message | Should -Match 'egress address changed from 203.0.113.10 to 198.51.100.200'
        (ConvertTo-NamedStorageError -Status 403 -ExpectedEgress 203.0.113.10 -CurrentEgress 203.0.113.10).Reason | Should -Be 'state-forbidden'
    }
    It 'twin [R1]: while another run holds the account lock, a second run refuses and the first run''s rule and record survive' {
        # The first run is mid-apply: its record and rule exist and it holds the lock.
        New-Item -ItemType Directory -Path $recDir -Force | Out-Null
        @{ run_id = 'first0000000'; account = 'ststampexample'; ip = '198.51.100.7'; preexisting = $false } | ConvertTo-Json | Set-Content (Join-Path $recDir 'first0000000.json')
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @(@{ value = '198.51.100.7'; action = 'Allow' }); $s.storage.ststampexample.public_network_access = 'Enabled' }
        $held = Lock-StateAccount -Account ststampexample -StateDir $sd
        try {
            $e = { Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body { 1 } } | Should -Throw -PassThru
            $e.Exception.Reason | Should -Be 'state-run-in-progress'
        } finally { $held.Dispose() }
        @((Read-FakeState).storage.ststampexample.rules)[0].value | Should -Be '198.51.100.7'
        (Read-FakeState).storage.ststampexample.public_network_access | Should -Be 'Enabled' -Because 'the second run never touched the account'
        Test-Path (Join-Path $recDir 'first0000000.json') | Should -BeTrue
    }
    It '[R1] the lock is released after a run, so the next run proceeds' {
        Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body { 1 } | Out-Null
        $l = Lock-StateAccount -Account ststampexample -StateDir $sd; $l.Dispose()
    }
    It 'waits while the rule or a new data role reaches the data plane: a 403 is asked again, then the body runs' {
        Edit-FakeState { param($s) $s.probe_lag = 3 }
        Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock $c.clock -Body { 'ran' } | Should -Be 'ran'
        @((Read-FakeState).calls | Where-Object { $_ -eq "sleep $((Get-StampData 'state-firewall').probe.wait_seconds)" }).Count | Should -Be 3
    }
    It 'twin: a 403 that never clears refuses by name after the data attempts, and the rule is removed' {
        Edit-FakeState { param($s) $s.probe_lag = 9999 }
        ({ Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock $c.clock -Body { 1 } } | Should -Throw -PassThru).Exception.Reason | Should -Be 'state-probe-failed'
        @((Read-FakeState).calls | Where-Object { $_ -like 'sleep *' }).Count | Should -Be ([int] (Get-StampData 'state-firewall').probe.attempts - 1)
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
        (Read-FakeState).storage.ststampexample.public_network_access | Should -Be 'Disabled'
    }
    It 'refuses when the egress address cannot be read' {
        Edit-FakeState { param($s) $s.egress = '' }
        ({ Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -StateDir $sd -Readback $rb -Clock (New-FakeClients).clock -Body { 1 } } | Should -Throw -PassThru).Exception.Reason | Should -Be 'egress-unreadable'
    }
}

Describe 'twin: a run killed mid-way leaves a rule; the next run removes it and logs that (end-to-end)' {
    It 'kills apply during the fake terraform apply, then runs plan' {
        $w = New-TestWorld
        Invoke-Stamp -Verb plan -Values $w.values | Out-Null
        Edit-FakeState { param($s) $s.apply_delay_seconds = 60 }
        $pwsh = (Get-Process -Id $PID).Path
        $typedFile = Join-Path $w.root 'typed.txt'
        Set-Content -LiteralPath $typedFile -Value "$($Typed.apply)`n"
        $proc = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $StampScript, 'apply', '-Values', $w.values) -RedirectStandardInput $typedFile -RedirectStandardOutput (Join-Path $w.root 'out.txt') -RedirectStandardError (Join-Path $w.root 'err.txt') -PassThru -WorkingDirectory $RepoRoot
        try {
            $deadline = (Get-Date).AddSeconds(45)
            do {
                Start-Sleep -Milliseconds 300
                $rules = @((Read-FakeState).storage.ststampexample.rules)
            } until ($rules.Count -gt 0 -or (Get-Date) -gt $deadline -or $proc.HasExited)
            $rules.Count | Should -Be 1 -Because "the run should have added its rule before being killed (stderr: $((Get-Content (Join-Path $w.root 'err.txt') -Raw -ErrorAction SilentlyContinue) -replace '\x1b\[[0-9;]*m', ''))"
            $proc.HasExited | Should -BeFalse
        } finally {
            if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force; $proc.WaitForExit(10000) | Out-Null }
        }
        $left = @((Read-FakeState).storage.ststampexample.rules)
        $left.Count | Should -Be 1 -Because 'a killed process never reaches its finally'
        $left[0].value | Should -Be '203.0.113.10'
        @(Get-ChildItem -LiteralPath (Join-Path $w.state 'firewall') -Filter *.json).Count | Should -Be 1 -Because 'the run record was written before the add'

        Edit-FakeState { param($s) $s.apply_delay_seconds = 0 }
        $next = Invoke-Stamp -Verb plan -Values $w.values
        $next.exit | Should -Be 0
        $next.output | Should -Match 'removed leftover rule for 203\.0\.113\.10'
        @(Get-ChildItem -LiteralPath (Join-Path $w.state 'firewall') -Filter *.json).Count | Should -Be 0
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
        (Read-FakeState).storage.ststampexample.public_network_access | Should -Be 'Disabled'
        $rb = Get-LatestReadback $w
        $rb.state_network.leftover_rules_removed | Should -Be 1
        $rb.state_network.stamp_rules_remaining | Should -Be 0
        $rb.state_network.public_network_access | Should -Be 'Disabled'
    }
}
