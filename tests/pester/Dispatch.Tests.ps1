# Check 1: command dispatch (end-to-end: stamp.ps1 runs as a process).
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1') }

Describe 'stamp.ps1 dispatch' {
    It 'refuses an unknown verb, naming it, with a non-zero exit' {
        $r = Invoke-Stamp -Verb 'frobnicate'
        $r.exit | Should -Be 64
        $r.output | Should -Match 'unknown verb: frobnicate'
    }
    It 'refuses a missing verb with a non-zero exit' {
        $r = Invoke-Stamp -Verb ''
        $r.exit | Should -Not -Be 0
        $r.output | Should -Match 'no verb given'
    }
    It 'J10: no verb is a placeholder; bootstrap dispatches and a missing values file is the named refusal (exit 2), never exit 69 or "not built"' {
        $r = Invoke-Stamp -Verb 'bootstrap'   # the default values path (.stamp/values.json) does not exist in the repository
        $r.exit | Should -Be 2
        $r.output | Should -Match 'file not found'
        $r.output | Should -Not -Match '(?i)not built'
        (Get-Content -LiteralPath $StampScript -Raw) | Should -Not -Match 'exit\s+69'
    }
    It 'accepts every built verb at dispatch (plan runs end to end on the fakes)' {
        $w = New-TestWorld
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values
        $r.exit | Should -Be 0
        $r.output | Should -Match 'read-back'
    }
    It 'twin [S1]: STAMP_FAKE_CLIENTS outside tests/pester/fakes refuses before loading anything' {
        $w = New-TestWorld
        $stray = Join-Path $w.root 'Clients.ps1'
        Copy-Item -LiteralPath $FakeClients -Destination $stray
        $saved = $env:STAMP_FAKE_CLIENTS
        try {
            $env:STAMP_FAKE_CLIENTS = $stray
            $r = Invoke-Stamp -Verb 'plan' -Values $w.values
            $r.exit | Should -Be 2
            $r.output | Should -Match 'STAMP_FAKE_CLIENTS must be a file under'
        } finally { $env:STAMP_FAKE_CLIENTS = $saved }
    }
    It '[S1] the first log line says clients = fake when fakes are loaded' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb 'plan' -Values $w.values).lines[0] | Should -Match 'clients = fake'
    }
    It 'with no fake clients configured, a built verb runs the LIVE seam and refuses by name at sign-in (the values file lacks client_id), touching nothing' {
        # J8a: the live clients are built; with a values file that has no stamp identity the first live call refuses by name
        # before any request. The not-built refusal is gone for Graph, OperatorGraph, Storage, Network and Arm (J8b: Terraform).
        $w = New-TestWorld
        Set-TestValues -World $w -Changes @{ client_id = $null }   # J10: the test world now carries the fake identity's client_id; this test is about a values file without one
        $saved = $env:STAMP_FAKE_CLIENTS
        try {
            $env:STAMP_FAKE_CLIENTS = $null
            $r = Invoke-Stamp -Verb 'plan' -Values $w.values
            $r.exit | Should -Be 2
            $r.output | Should -Match 'clients live'
            $r.output | Should -Match "refused: the values file has no 'client_id'"
            $r.output | Should -Not -Match 'not built yet: live'
        } finally { $env:STAMP_FAKE_CLIENTS = $saved }
    }
}
