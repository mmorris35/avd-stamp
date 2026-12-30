# The harness itself (tests/pester/TestRun.ps1): a run in which something did not run is never a good run. A real Pester run
# of made-up files in a child process, with the module this run uses.
BeforeAll {
    $script:Pester = (Get-Module -Name Pester | Select-Object -First 1).Path
    $script:Rules = Join-Path $PSScriptRoot 'TestRun.ps1'
    function Get-FaultsOf {
        # Writes the files, runs them, returns the fault lines.
        param([hashtable] $TestFiles, [int] $Expected = $TestFiles.Count, [switch] $NothingSkipped, [int] $Skipped = -1)
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-testrun-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            foreach ($k in $TestFiles.Keys) { Set-Content -LiteralPath (Join-Path $dir "$k.Tests.ps1") -Value $TestFiles[$k] }
            Set-Content -LiteralPath (Join-Path $dir 'run.ps1') -Value @"
Import-Module '$script:Pester'
. '$script:Rules'
`$c = New-PesterConfiguration
`$c.Run.Path = '$dir'; `$c.Run.PassThru = `$true; `$c.Output.Verbosity = 'None'
@(Get-TestRunFaults -Result (Invoke-Pester -Configuration `$c) -Files $Expected -NothingSkipped:`$$([bool] $NothingSkipped) -Skipped $Skipped) | ForEach-Object { "FAULT `$_" }
"@
            $out = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $dir 'run.ps1') 2>&1 | ForEach-Object { "$_" })
            return @($out | Where-Object { $_ -like 'FAULT *' })
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $script:Good = "Describe 'a' { It 'passes' { 1 | Should -Be 1 } }"
}

Describe 'a run in which something did not run is a bad run' {
    It 'two good files: no fault' { @(Get-FaultsOf @{ a = $Good; b = $Good }).Count | Should -Be 0 }
    It 'a file with a syntax error beside a good one is a fault, and it is named (FailedCount alone is 0)' {
        (Get-FaultsOf @{ a = $Good; broken = "Describe 'b' { It 'x' { 1 | Should -Be 1 }" }) -join ' | ' | Should -Match 'a test file did not run: broken\.Tests\.ps1'
    }
    It 'a BeforeAll that fails is a fault' { @(Get-FaultsOf @{ a = "Describe 'c' { BeforeAll { throw 'x' }; It 'y' { 1 | Should -Be 1 } }" }).Count | Should -BeGreaterThan 0 }
    It 'a file the run did not find is a fault' { (Get-FaultsOf @{ a = $Good } 2) -join ' | ' | Should -Match '1 of 2 test files' }
    It 'a skipped test is a fault only where none may be skipped; twin: elsewhere it is not' {
        $skips = "Describe 'd' { It 'waits' -Skip { 1 | Should -Be 1 }; It 'passes' { 1 | Should -Be 1 } }"
        (Get-FaultsOf @{ a = $skips } -NothingSkipped) -join ' | ' | Should -Match '1 skipped test'
        @(Get-FaultsOf @{ a = $skips }).Count | Should -Be 0
        @(Get-FaultsOf @{ a = $Good } -NothingSkipped).Count | Should -Be 0
    }
    It 'where none may be skipped, an inconclusive test is a fault too; twin: elsewhere it is not' {
        $unsure = "Describe 'e' { It 'does not know' { Set-ItResult -Inconclusive -Because 'nobody can say' }; It 'passes' { 1 | Should -Be 1 } }"
        (Get-FaultsOf @{ a = $unsure } -NothingSkipped) -join ' | ' | Should -Match '1 (inconclusive|skipped) test'
        @(Get-FaultsOf @{ a = $unsure }).Count | Should -Be 0
    }
    It 'where a number of tests is skipped by design, that number is no fault and any other number is one' {
        $skips = "Describe 'd' { It 'waits' -Skip { 1 | Should -Be 1 }; It 'waits too' -Skip { 1 | Should -Be 1 }; It 'passes' { 1 | Should -Be 1 } }"
        @(Get-FaultsOf @{ a = $skips } -Skipped 2).Count | Should -Be 0
        (Get-FaultsOf @{ a = $skips } -Skipped 1) -join ' | ' | Should -Match '2 skipped test\(s\), and exactly 1 are skipped by design'
        (Get-FaultsOf @{ a = $skips } -Skipped 3) -join ' | ' | Should -Match 'exactly 3'
        (Get-FaultsOf @{ a = $Good } -Skipped 1) -join ' | ' | Should -Match '0 skipped test\(s\), and exactly 1'
    }
}

Describe 'the parts of the test run (Invoke-Tests.ps1 -Part k/n) are all test files together' {
    BeforeAll {
        . $Rules
        $script:Times = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'parts.json') -Raw | ConvertFrom-Json -AsHashtable
        $script:All = @(Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -Filter '*.Tests.ps1' | ForEach-Object FullName)
        $script:Workflow = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' '..' '.github' 'workflows' 'ci.yml') -Raw
    }
    It 'every file is in exactly one of <n> parts, also one without a row in parts.json, and in whatever order the files come' -ForEach @(@{ n = 1 }, @{ n = 2 }, @{ n = 3 }, @{ n = 5 }) {
        $files = @($All) + '/x/NobodyMeasuredThis.Tests.ps1'
        $parts = @(foreach ($k in 1..$n) { , @(Get-TestPart -Files $files -Part "$k/$n" -Times $Times) })
        @($parts | ForEach-Object { $_ } | Sort-Object) | Should -Be @($files | Sort-Object)
        $turned = @($files); [array]::Reverse($turned)
        foreach ($k in 1..$n) { @(Get-TestPart -Files $turned -Part "$k/$n" -Times $Times) | Should -Be $parts[$k - 1] }
    }
    It 'a part that is not k/n is refused: <part>' -ForEach @(@{ part = '0/3' }, @{ part = '4/3' }, @{ part = '3' }, @{ part = '1/3/5' }, @{ part = '' }) {
        { Get-TestPart -Files $All -Part $part -Times $Times } | Should -Throw
    }
    It 'CI runs every part, on both systems; twin: a list without one of them is found' {
        $complete = {
            param([string] $Text)
            $found = [regex]::Match($Text, "(?m)^\s+part: \[([^\]]+)\]")
            $list = @($found.Groups[1].Value -split ',' | ForEach-Object { $_.Trim().Trim("'") })
            ($list -join ' ') -ceq (@(1..$list.Count | ForEach-Object { "$_/$($list.Count)" }) -join ' ')
        }
        & $complete $Workflow | Should -BeTrue
        & $complete ($Workflow.Replace("'2/3', ", '')) | Should -BeFalse
        $Workflow | Should -Match '(?m)^\s+os: \[ubuntu-latest, windows-latest\]'
        $Workflow | Should -Not -Match '(?m)^\s+(exclude|include):' -Because 'an exclude would drop a part without a word'
        [regex]::Matches($Workflow, 'Invoke-Tests\.ps1 -Part \$\{\{ matrix\.part \}\}').Count | Should -Be 1
        [regex]::Matches($Workflow, "matrix\.part, '1/'").Count | Should -Be 5 -Because 'the steps that run once run with the first part'
    }
}

Describe 'A test module that the gallery does not hand out at once' {
    BeforeAll { . (Join-Path $PSScriptRoot 'TestRun.ps1') }
    BeforeEach {
        $script:World = @{ asked = 0; waits = @(); fail = 0 }
        $w = $World
        $script:Fetch = { param($From, $To) $null = $From; $w.asked++; if ($w.asked -le $w.fail) { Set-Content -LiteralPath $To -Value 'half'; throw 'Service unavailable' }; Set-Content -LiteralPath $To -Value 'whole' }.GetNewClosure()
        $script:Sleeper = { param($Seconds) $w.waits += @($Seconds) }.GetNewClosure()
        $script:File = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).nupkg"
    }
    It 'two refusals, then the file: asked three times, with the first two pauses' {
        $World.fail = 2
        Save-TestModule -Url 'https://example.invalid/x' -Path $File -Waits 1, 2, 3 -Fetch $Fetch -Sleeper $Sleeper 6>$null
        Get-Content -LiteralPath $File | Should -Be 'whole'
        $World.asked | Should -Be 3; $World.waits | Should -Be @(1, 2)
    }
    It 'twin: refused every time fails with the gallery''s words after the last pause, and leaves no file' {
        $World.fail = 99
        { Save-TestModule -Url 'https://example.invalid/x' -Path $File -Waits 1, 2, 3 -Fetch $Fetch -Sleeper $Sleeper 6>$null } | Should -Throw 'Service unavailable'
        $World.asked | Should -Be 4
        Test-Path -LiteralPath $File | Should -BeFalse; Test-Path -LiteralPath "$File.part" | Should -BeFalse
    }
    It 'the SHA-512 is compared once, outside the tries: a wrong file is deleted and never fetched again' {
        $code = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Invoke-Tests.ps1') -Raw
        $code | Should -Match '(?s)Save-TestModule.*Get-FileHash.*Remove-Item -LiteralPath \$nupkg -Force.*throw'
        (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'TestRun.ps1') -Raw) | Should -Not -Match 'Get-FileHash'
    }
}
