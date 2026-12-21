# J7 check 9: cycle.ps1 runs the whole offline cycle as a process; its exit code and bundle are asserted, never its text.
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1') }

Describe 'cycle.ps1 -Offline (end-to-end)' {
    It 'exits 0 with every step at its expected exit code, including ONE refused enforce (exit 2), a passing one, and a plain re-apply after it (review B1)' {
        $bundle = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-cycle-bundle-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $pwsh = (Get-Process -Id $PID).Path
        $out = & $pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 'cycle.ps1') -Offline -BundleDir $bundle 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
        $code | Should -Be 0 -Because ($out -join "`n")
        $steps = (Get-Content (Join-Path $bundle 'steps.json') -Raw | ConvertFrom-Json -AsHashtable)
        $steps.failed | Should -Be 0
        @($steps.steps).Count | Should -Be 14
        @($steps.steps | Where-Object { $_.verb -eq 'enforce' -and $_.exit -eq 2 }).Count | Should -Be 1
        @($steps.steps | Where-Object { $_.verb -eq 'enforce' -and $_.exit -eq 0 }).Count | Should -Be 1
        @($steps.steps | Where-Object { $_.verb -eq 'verify-clean' -and $_.exit -eq 0 }).Count | Should -Be 2
        # Review B1: the plain apply after enforce is in the cycle and passed (the cycle's own assertion on the fake tenant is in $failed).
        @($steps.steps | Where-Object { $_.step -eq 're-apply (enforced)' -and $_.exit -eq 0 }).Count | Should -Be 1
        @(Get-ChildItem (Join-Path $bundle 'runs') -Directory).Count | Should -Be 14
        Test-RunBundle -Dir $bundle | Should -Be 0
    }
    It 'refuses without -Offline (no live cycle is built)' {
        $pwsh = (Get-Process -Id $PID).Path
        & $pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 'cycle.ps1') 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 2
    }
}
