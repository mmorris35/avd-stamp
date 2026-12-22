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
    It '-Live with a typed tenant id that differs from the values file refuses by name (live-tenant-id-mismatch), and nothing ran' {
        $w = New-TestWorld
        $r = Invoke-LiveCycle -Arguments @('-Values', $w.values) -Typed @('example.onmicrosoft.com', '99999999-9999-9999-9999-999999999999', 'undo this stamp')
        $r.exit | Should -Be 2
        $r.output | Should -Match 'live-tenant-id-mismatch'
        $r.output | Should -Not -Match '\[cycle\] plan'
        Test-Path (Join-Path $w.state 'readback') | Should -BeFalse
    }
    It '-Live with an empty domain, or the wrong undo phrase, refuses by name' {
        $w = New-TestWorld
        (Invoke-LiveCycle -Arguments @('-Values', $w.values) -Typed @('', $Typed.tenant, 'undo this stamp')).output | Should -Match 'live-domain-empty'
        (Invoke-LiveCycle -Arguments @('-Values', $w.values) -Typed @('example.onmicrosoft.com', $Typed.tenant, 'nope')).output | Should -Match 'live-undo-phrase-mismatch'
    }
}
