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

Describe 'a copy without .git reads the build file; with .git there, .git wins (data/folder.json build)' {
    BeforeAll {
        $script:BuildName = [string] (Get-StampData 'folder').build.file
        function Get-BuildText { param([string] $Version = '7.8.9', [string] $Commit = ('e' * 40)) return (@{ schema_version = 1; version = $Version; commit = $Commit } | ConvertTo-Json) }
    }
    It 'the commit: <case>' -ForEach @(
        @{ case = 'no .git and a build file: the build file''s'; files = @{ 'build.json' = 'good' }; is = 'e' * 12 }
        @{ case = 'a clone with a build file somebody forgot in it: .git''s, never the file''s'; files = @{ 'build.json' = 'good'; '.git/HEAD' = "$('a' * 40)`n" }; is = 'a' * 12 }
        @{ case = 'a clone whose .git names no commit, with a build file: nothing, never the file''s'; files = @{ 'build.json' = 'good'; '.git/HEAD' = "hello`n" }; is = '' }
        @{ case = 'no .git and a build file that is no JSON'; files = @{ 'build.json' = '{' }; is = '' }
        @{ case = 'no .git and a build file with half a commit'; files = @{ 'build.json' = 'short' }; is = '' }
        @{ case = 'no .git and a build file without a version'; files = @{ 'build.json' = 'noversion' }; is = '' }
    ) {
        $texts = @{ good = (Get-BuildText); short = (Get-BuildText -Commit ('e' * 12)); noversion = (@{ commit = ('e' * 40) } | ConvertTo-Json) }
        $made = @{}
        foreach ($k in $files.Keys) { $made[$(if ($k -ceq 'build.json') { $BuildName } else { $k })] = $(if ($texts.ContainsKey([string] $files[$k])) { $texts[[string] $files[$k]] } else { $files[$k] }) }
        Get-StampCommit -Root (New-GitDir $made) | Should -BeExactly $is
    }
    It 'the version: the build file''s without .git; data/version.json''s in a clone, and where the build file is missing or broken' {
        $own = '{"version":"1.2.3"}'
        Get-StampVersion -Root (New-GitDir @{ 'data/version.json' = $own; $BuildName = (Get-BuildText) }) | Should -BeExactly '7.8.9'
        Get-StampVersion -Root (New-GitDir @{ 'data/version.json' = $own; $BuildName = (Get-BuildText); '.git/HEAD' = "$('a' * 40)`n" }) | Should -BeExactly '1.2.3' -Because 'twin: with .git there the file never speaks'
        Get-StampVersion -Root (New-GitDir @{ 'data/version.json' = $own }) | Should -BeExactly '1.2.3'
        Get-StampVersion -Root (New-GitDir @{ 'data/version.json' = $own; $BuildName = (Get-BuildText -Version 'v2') }) | Should -BeExactly '1.2.3'
        Get-StampVersion | Should -BeExactly ([string] (Get-StampData 'version').version) -Because 'this clone has a .git'
    }
    It 'nothing else reads data/version.json or the build file: the page, the look for a newer version and every read-back ask the one function' {
        $code = @(Get-ChildItem -Path (Join-Path $RepoRoot 'lib'), (Join-Path $RepoRoot 'signers') -Recurse -Filter '*.ps1') + @(Get-Item (Join-Path $RepoRoot 'stamp.ps1'), (Join-Path $RepoRoot 'ui.ps1'))
        $readers = @($code | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match "Get-StampData 'version'|'version\.json'|build\.file" } | ForEach-Object Name)
        $readers | Should -Be @('Common.ps1')
        (New-Readback -Verb 'plan' -RunId ('0' * 12)).stamp_version | Should -BeExactly (Get-StampVersion)
        (New-Readback -Verb 'plan' -RunId ('0' * 12)).stamp_commit | Should -BeExactly (Get-StampCommit)
    }
    It 'a copy without .git (as an installed one): plan and build name the build file''s commit, and the read-backs its version (twin: without the file, not on record)' {
        foreach ($kind in 'built', 'twin') {
            $copy = New-StampCopy -To (Join-Path $TestDrive "copy-$kind")
            Test-Path -LiteralPath (Join-Path $copy '.git') | Should -BeFalse
            if ($kind -ceq 'built') { Set-Content -LiteralPath (Join-Path $copy $BuildName) -Value (Get-BuildText -Version '7.8.9') -NoNewline }
            $w = New-TestWorld
            $env:STAMP_FAKE_CLIENTS = Join-Path $copy 'tests' 'pester' 'fakes' 'Clients.ps1'
            try {
                $p = Invoke-Stamp -Verb plan -Values $w.values -Script (Join-Path $copy 'stamp.ps1')
                $p.exit | Should -Be 0 -Because $p.output
                $record = Get-ChildItem (Join-Path $w.state 'plans') -Filter 'plan-*.json' | Get-Content -Raw | ConvertFrom-Json -AsHashtable
                $a = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply) -Script (Join-Path $copy 'stamp.ps1')
                $a.exit | Should -Be 0 -Because $a.output
                $current = Get-Content -LiteralPath (Join-Path $w.state 'current.json') -Raw | ConvertFrom-Json -AsHashtable
                $read = Get-ChildItem (Join-Path $w.state 'readback') -Filter 'readback-apply-*.json' | Select-Object -First 1 | Get-Content -Raw | ConvertFrom-Json -AsHashtable
                if ($kind -ceq 'built') {
                    $record.stamp_commit | Should -BeExactly ('e' * 12)
                    $current.stamp_commit | Should -BeExactly ('e' * 12)
                    ($p.output -replace '\s+', ' ') | Should -Match ('e' * 12)
                    ($a.output -replace '\s+', ' ') | Should -Match ('e' * 12)
                    $read.stamp_version | Should -BeExactly '7.8.9'
                    $read.stamp_commit | Should -BeExactly ('e' * 12)
                } else {
                    $record.stamp_commit | Should -BeExactly ''
                    $current.stamp_commit | Should -BeExactly ''
                    $read.stamp_version | Should -BeExactly ([string] (Get-StampData 'version').version)
                    $read.stamp_commit | Should -BeExactly ''
                }
            } finally { $env:STAMP_FAKE_CLIENTS = $script:FakeClients }
        }
    }
    It 'a clone with a wrong build file in it: plan names .git''s commit and data''s version' {
        $copy = New-StampCopy -To (Join-Path $TestDrive 'copy-clone')
        $null = New-Item -ItemType Directory -Path (Join-Path $copy '.git')
        Set-Content -LiteralPath (Join-Path $copy '.git' 'HEAD') -Value ('a' * 40)
        Set-Content -LiteralPath (Join-Path $copy $BuildName) -Value (Get-BuildText -Version '7.8.9') -NoNewline
        $w = New-TestWorld
        $env:STAMP_FAKE_CLIENTS = Join-Path $copy 'tests' 'pester' 'fakes' 'Clients.ps1'
        try {
            $p = Invoke-Stamp -Verb plan -Values $w.values -Script (Join-Path $copy 'stamp.ps1')
            $p.exit | Should -Be 0 -Because $p.output
            (Get-ChildItem (Join-Path $w.state 'plans') -Filter 'plan-*.json' | Get-Content -Raw | ConvertFrom-Json -AsHashtable).stamp_commit | Should -BeExactly ('a' * 12)
            $read = Get-ChildItem (Join-Path $w.state 'readback') -Filter 'readback-plan-*.json' | Select-Object -First 1 | Get-Content -Raw | ConvertFrom-Json -AsHashtable
            $read.stamp_commit | Should -BeExactly ('a' * 12)
            $read.stamp_version | Should -BeExactly ([string] (Get-StampData 'version').version)
        } finally { $env:STAMP_FAKE_CLIENTS = $script:FakeClients }
    }
    It 'the page''s foot says which copy this is, in data''s words' {
        . (Join-Path $RepoRoot 'lib' 'ui' 'Server.ps1')
        $f = (Get-StampData 'ui').footer
        Get-UiVersionLine | Should -BeExactly $(if (Get-StampCommit) { ([string] $f.line).Replace('{version}', (Get-StampVersion)).Replace('{commit}', (Get-StampCommit)) } else { ([string] $f.line_no_commit).Replace('{version}', (Get-StampVersion)) })
        Get-UiVersionLine | Should -Match ([regex]::Escape((Get-StampVersion)))
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' 'ui.js') -Raw) | Should -Match "\`$\('version'\)\.textContent = S\.version"
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' 'index.html') -Raw) | Should -Match '<footer id="version"'
    }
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
