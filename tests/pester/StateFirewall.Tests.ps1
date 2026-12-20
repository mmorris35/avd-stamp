# Check 6: the per-run state firewall rule, its cleanup, the leftover twin (killed process) and the egress re-check.
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1'); $script:fw = Get-StampData 'state-firewall' }

Describe 'Invoke-WithStateFirewall (unit against the fake storage)' {
    BeforeEach { $script:w = New-TestWorld; $script:c = New-FakeClients; $script:rb = New-Readback -Verb plan -RunId 'abcdef012345' -Clients fake }
    It 'adds the operator egress rule for the body and removes it after, restoring Disabled' {
        $box = @{ seen = $null }
        Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -Readback $rb -Body {
            $s = Read-FakeState; $box.seen = @($s.storage.ststampexample.rules); $s.storage.ststampexample.public_network_access
        } | Should -Be $fw.public_network_access_during_run
        @($box.seen).Count | Should -Be 1
        $box.seen[0].name | Should -Be "$($fw.rule_name_prefix)abcdef012345"
        $box.seen[0].address | Should -Be '203.0.113.10'
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
        (Read-FakeState).storage.ststampexample.public_network_access | Should -Be $fw.public_network_access_between_runs
        $rb.state_network.stamp_rules_remaining | Should -Be 0
        $rb.state_network.public_network_access | Should -Be 'Disabled'
    }
    It 'removes the rule even when the body throws (finally)' {
        { Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -Readback $rb -Body { throw 'boom' } } | Should -Throw 'boom'
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
        (Read-FakeState).storage.ststampexample.public_network_access | Should -Be 'Disabled'
    }
    It 'removes leftover stamp rules first and counts them' {
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @(@{ name = "$($fw.rule_name_prefix)deadbeef0000"; address = '198.51.100.7' }) }
        Start-StampLogCapture
        Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -Readback $rb -Body { 1 } | Out-Null
        $rb.state_network.leftover_rules_removed | Should -Be 1
        (Get-StampLogLines) -join "`n" | Should -Match "removed leftover rule $($fw.rule_name_prefix)deadbeef0000"
    }
    It 'twin [J2-1]: a non-stamp rule on the same account survives the cleanup' {
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @(@{ name = 'office-vpn'; address = '198.51.100.9' }, @{ name = "$($fw.rule_name_prefix)deadbeef0000"; address = '198.51.100.7' }) }
        Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -Readback $rb -Body { 1 } | Out-Null
        $rules = @((Read-FakeState).storage.ststampexample.rules)
        $rules.Count | Should -Be 1
        $rules[0].name | Should -Be 'office-vpn'
        $rb.state_network.leftover_rules_removed | Should -Be 1
    }
    It 'property: over 300 generated rule names, exactly the prefixed ones are removed and every other one survives' {
        $rng = [System.Random]::new(20261220)
        $alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789-'
        $names = @(for ($i = 0; $i -lt 300; $i++) {
            $tail = -join (1..($rng.Next(1, 16)) | ForEach-Object { $alphabet[$rng.Next($alphabet.Length)] })
            switch ($rng.Next(4)) {
                0 { "$($fw.rule_name_prefix)$tail" }                       # ours
                1 { $tail }                                                # unrelated
                2 { "$($fw.rule_name_prefix.ToUpperInvariant())$tail" }    # case differs: not ours (ordinal match)
                3 { "x$($fw.rule_name_prefix)$tail" }                      # prefix not at the start: not ours
            }
        })
        $names = @($names | Sort-Object -Unique)
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @($names | ForEach-Object { @{ name = $_; address = '198.51.100.7' } }) }
        $removed = @(Remove-LeftoverStampRules -Storage $c.storage -Account ststampexample)
        $expectedRemoved = @($names | Where-Object { $_.StartsWith($fw.rule_name_prefix, [System.StringComparison]::Ordinal) })
        $removed.Count | Should -Be $expectedRemoved.Count
        $survivors = @((Read-FakeState).storage.ststampexample.rules | ForEach-Object { $_.name })
        $survivors.Count | Should -Be ($names.Count - $expectedRemoved.Count)
        foreach ($n in $survivors) { $n.StartsWith($fw.rule_name_prefix, [System.StringComparison]::Ordinal) | Should -BeFalse -Because $n }
        $expectedRemoved.Count | Should -BeGreaterThan 50
    }
    It 'the prefix is read from data, not a literal in lib/StateFirewall.ps1' {
        (Get-Content (Join-Path $RepoRoot 'lib' 'StateFirewall.ps1') -Raw) | Should -Not -Match ([regex]::Escape("'$($fw.rule_name_prefix)"))
    }
    It 'twin: an egress change mid-run names the 403 cause (v1k 3.4 [K])' {
        Edit-FakeState { param($s) $s.egress_after_body = '198.51.100.200' }
        $e = { Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -Readback $rb -Body { $c.terraform.Apply('x') } } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'egress-changed'
        $e.Exception.Message | Should -Match '403'
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
    }
    It 'ConvertTo-NamedStorageError names the egress change for a 403, and RBAC when the address is unchanged' {
        (ConvertTo-NamedStorageError -Status 403 -ExpectedEgress 203.0.113.10 -CurrentEgress 198.51.100.200).Message | Should -Match 'egress address changed from 203.0.113.10 to 198.51.100.200'
        (ConvertTo-NamedStorageError -Status 403 -ExpectedEgress 203.0.113.10 -CurrentEgress 203.0.113.10).Reason | Should -Be 'state-forbidden'
    }
    It 'refuses when the egress address cannot be read' {
        Edit-FakeState { param($s) $s.egress = '' }
        ({ Invoke-WithStateFirewall -Storage $c.storage -Network $c.network -Account ststampexample -RunId abcdef012345 -Readback $rb -Body { 1 } } | Should -Throw -PassThru).Exception.Reason | Should -Be 'egress-unreadable'
    }
}

Describe 'twin: a run killed mid-way leaves a rule; the next run removes it and logs that (end-to-end)' {
    It 'kills apply during the fake terraform apply, then runs plan' {
        $w = New-TestWorld
        Invoke-Stamp -Verb plan -Values $w.values | Out-Null
        Edit-FakeState { param($s) $s.apply_delay_seconds = 60 }
        $pwsh = (Get-Process -Id $PID).Path
        $typedFile = Join-Path $w.root 'typed.txt'
        Set-Content -LiteralPath $typedFile -Value "$($Typed.domain)`n$($Typed.tenant)`n"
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
        $left[0].name | Should -Match "^$([regex]::Escape($fw.rule_name_prefix))"

        Edit-FakeState { param($s) $s.apply_delay_seconds = 0 }
        $next = Invoke-Stamp -Verb plan -Values $w.values
        $next.exit | Should -Be 0
        $next.output | Should -Match "removed leftover rule $([regex]::Escape($left[0].name))"
        @((Read-FakeState).storage.ststampexample.rules).Count | Should -Be 0
        (Read-FakeState).storage.ststampexample.public_network_access | Should -Be 'Disabled'
        $rb = Get-LatestReadback $w
        $rb.state_network.leftover_rules_removed | Should -Be 1
        $rb.state_network.stamp_rules_remaining | Should -Be 0
        $rb.state_network.public_network_access | Should -Be 'Disabled'
    }
}
