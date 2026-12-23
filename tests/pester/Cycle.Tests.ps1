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
    It 'refuses with neither mode, and with both' {
        $pwsh = (Get-Process -Id $PID).Path
        & $pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 'cycle.ps1') 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 2
        & $pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 'cycle.ps1') -Offline -Live 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 2
    }
}

Describe 'cycle.ps1 -Live refuses by name before any step (J8b check 4; the live cycle itself is the operator''s L1 session and is NOT run here)' {
    BeforeAll {
        $script:pwsh = (Get-Process -Id $PID).Path
        function Invoke-LiveCycle {
            param([string[]] $Arguments, [string[]] $Typed = @(), [switch] $FakesSet)
            $saved = $env:STAMP_FAKE_CLIENTS
            try {
                if (-not $FakesSet) { $env:STAMP_FAKE_CLIENTS = $null }
                $out = (($Typed -join "`n") + "`n") | & $script:pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 'cycle.ps1') -Live @Arguments 2>&1 | ForEach-Object { "$_" }
                return [ordered]@{ exit = $LASTEXITCODE; output = ($out -join "`n") }
            } finally { $env:STAMP_FAKE_CLIENTS = $saved }
        }
    }
    It '-Live without a values file refuses by name (live-values-missing), exit 2' {
        $r = Invoke-LiveCycle -Arguments @()
        $r.exit | Should -Be 2
        $r.output | Should -Match 'live-values-missing'
    }
    It '-Live with STAMP_FAKE_CLIENTS set refuses by name (live-with-fakes): a live cycle never runs on the fakes' {
        $w = New-TestWorld
        $r = Invoke-LiveCycle -Arguments @('-Values', $w.values) -FakesSet
        $r.exit | Should -Be 2
        $r.output | Should -Match 'live-with-fakes'
    }
    It '-Live with a values file that is not valid refuses by name (live-values-invalid)' {
        $w = New-TestWorld
        $bad = Join-Path $w.root 'bad-values.json'
        '{ "profile": "personal-research" }' | Set-Content -LiteralPath $bad -Encoding utf8
        $r = Invoke-LiveCycle -Arguments @('-Values', $bad)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'live-values-invalid'
    }
    It '-Live asks for the undo phrase only; the wrong one refuses by name (live-undo-phrase-mismatch), and nothing ran' {
        $w = New-TestWorld
        $r = Invoke-LiveCycle -Arguments @('-Values', $w.values) -Typed @('nope')
        $r.exit | Should -Be 2
        $r.output | Should -Match 'live-undo-phrase-mismatch'
        $r.output | Should -Match '(?m)^    undo this stamp$' -Because 'the exact words stand alone on their own line'
        $r.output | Should -Match '15 minutes or more'
        foreach ($step in 'plan', 'apply', 'readback', 'undo', 'verify-clean') { $r.output | Should -Match "\d\. $step " }
        $r.output | Should -Not -Match "Type the tenant"
        $r.output | Should -Not -Match '\[cycle\] plan'
        Test-Path (Join-Path $w.state 'readback') | Should -BeFalse
    }
}
