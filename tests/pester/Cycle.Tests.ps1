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
        @($steps.steps).Count | Should -Be 15   # 14 before C5: the refused re-plan (the leftover Entra device) is one more step
        @($steps.steps | Where-Object { $_.step -eq 're-plan (refused)' -and $_.verb -eq 'plan' -and $_.exit -eq 2 }).Count | Should -Be 1
        # D3 (owner's check): the cycle itself asserts changes_not_in_plan = 0 after each of its three applies (counted in $failed);
        # here the same number is read from every apply read-back in the bundle.
        $applies = @(Get-ChildItem (Join-Path $bundle 'runs') -Recurse -Filter 'readback-apply-*.json' | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json -AsHashtable })
        $applies.Count | Should -Be 3
        foreach ($a in $applies) { $a.counts.changes_not_in_plan | Should -Be 0 }
        @($out | Where-Object { $_ -match 'changes_not_in_plan = 0 \(must be 0' }).Count | Should -Be 3
        @($steps.steps | Where-Object { $_.verb -eq 'enforce' -and $_.exit -eq 2 }).Count | Should -Be 1
        @($steps.steps | Where-Object { $_.verb -eq 'enforce' -and $_.exit -eq 0 }).Count | Should -Be 1
        @($steps.steps | Where-Object { $_.verb -eq 'verify-clean' -and $_.exit -eq 0 }).Count | Should -Be 2
        # Review B1: the plain apply after enforce is in the cycle and passed (the cycle's own assertion on the fake tenant is in $failed).
        @($steps.steps | Where-Object { $_.step -eq 're-apply (enforced)' -and $_.exit -eq 0 }).Count | Should -Be 1
        @(Get-ChildItem (Join-Path $bundle 'runs') -Directory).Count | Should -Be 15
        Test-RunBundle -Dir $bundle | Should -Be 0
    }
    It 'refuses without -Offline, and has no way to a real tenant: it ends with undo' {
        $pwsh = (Get-Process -Id $PID).Path
        & $pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 'cycle.ps1') 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 2
        @((Get-Command (Join-Path $RepoRoot 'cycle.ps1')).Parameters.Keys | Where-Object { $_ -in 'Live', 'Values' }).Count | Should -Be 0
    }
}
