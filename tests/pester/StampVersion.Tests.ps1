# Which copy of Stamp made a plan, and which one built the desktop (stamp_commit).
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:A = 'a' * 40; $script:B = 'b' * 40
    function New-GitDir {
        param([hashtable] $Files)
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $root | Out-Null
        foreach ($name in $Files.Keys) {
            $path = Join-Path $root $name
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
            [System.IO.File]::WriteAllText($path, $Files[$name])
        }
        return $root
    }
}

Describe 'Get-StampCommit' {
    It '<case>' -ForEach @(
        @{ case = 'a branch with its own file'; files = @{ '.git/HEAD' = "ref: refs/heads/main`n"; '.git/refs/heads/main' = "$('a' * 40)`n"; '.git/packed-refs' = "$('b' * 40) refs/heads/main`n" }; is = 'a' * 12 }
        @{ case = 'a packed branch, not its longer namesake'; files = @{ '.git/HEAD' = "ref: refs/heads/main`n"; '.git/packed-refs' = "# pack-refs`n$('b' * 40) refs/heads/main-2`n$('a' * 40) refs/heads/main`n" }; is = 'a' * 12 }
        @{ case = 'a commit by itself'; files = @{ '.git/HEAD' = "$('a' * 40)`n" }; is = 'a' * 12 }
        @{ case = 'no .git'; files = @{ 'x' = '' }; is = '' }
        @{ case = 'a branch without a commit'; files = @{ '.git/HEAD' = "ref: refs/heads/main`n" }; is = '' }
        @{ case = 'something else in HEAD'; files = @{ '.git/HEAD' = "hello`n" }; is = '' }
    ) { Get-StampCommit -Root (New-GitDir $files) | Should -BeExactly $is }
}

Describe 'the version in a run' {
    It 'plan and build keep it, and the next plan names the version that built the desktop' {
        $w = New-TestWorld
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        ($p.output -replace '\s+', ' ') | Should -Match 'the desktop was last built with a version that is not on record'
        $record = Get-ChildItem (Join-Path $w.state 'plans') -Filter 'plan-*.json' | Get-Content -Raw | ConvertFrom-Json -AsHashtable
        $record.stamp_commit | Should -BeExactly (Get-StampCommit)
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        $file = Join-Path $w.state 'current.json'
        $current = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
        $current.stamp_commit | Should -BeExactly (Get-StampCommit)
        $current.stamp_commit = 'abcdef012345'
        $current | ConvertTo-Json -Depth 9 | Set-Content -LiteralPath $file
        ((Invoke-Stamp -Verb plan -Values $w.values).output -replace '\s+', ' ') | Should -Match 'the desktop was last built with abcdef012345'
    }
    It 'a plan that turns encryption at host on names that attribute, in the log, in the record and again before the build' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        Edit-FakeState { param($s) $s.vm.encryption_at_host = $false }
        $line = 'what changes in module.avd.azurerm_windows_virtual_machine.session_host: encryption_at_host_enabled'
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.output | Should -Match ([regex]::Escape($line))
        $newest = Get-ChildItem (Join-Path $w.state 'plans') -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc | Select-Object -Last 1 | Get-Content -Raw | ConvertFrom-Json
        @($newest.changes | Where-Object action -eq 'update')[0].attributes | Should -Be @('encryption_at_host_enabled')
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $a.output | Should -Match ('plan summary \(run [0-9a-f]{12}\): plan \(plan\): ' + [regex]::Escape($line))
    }
}
