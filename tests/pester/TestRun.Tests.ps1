# The harness itself (tests/pester/TestRun.ps1): a run in which something did not run is never a good run. A real Pester run
# of made-up files in a child process, with the module this run uses.
BeforeAll {
    $script:Pester = (Get-Module -Name Pester | Select-Object -First 1).Path
    $script:Rules = Join-Path $PSScriptRoot 'TestRun.ps1'
    function Get-FaultsOf {
        # Writes the files, runs them, returns the fault lines.
        param([hashtable] $TestFiles, [int] $Expected = $TestFiles.Count, [switch] $NothingSkipped)
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-testrun-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            foreach ($k in $TestFiles.Keys) { Set-Content -LiteralPath (Join-Path $dir "$k.Tests.ps1") -Value $TestFiles[$k] }
            Set-Content -LiteralPath (Join-Path $dir 'run.ps1') -Value @"
Import-Module '$script:Pester'
. '$script:Rules'
`$c = New-PesterConfiguration
`$c.Run.Path = '$dir'; `$c.Run.PassThru = `$true; `$c.Output.Verbosity = 'None'
@(Get-TestRunFaults -Result (Invoke-Pester -Configuration `$c) -Files $Expected -NothingSkipped:`$$([bool] $NothingSkipped)) | ForEach-Object { "FAULT `$_" }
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
}
