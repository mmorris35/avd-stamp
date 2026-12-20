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
    It 'refuses <verb> with "not built yet: <verb>" and a non-zero exit' -ForEach @(
        @{ verb = 'bootstrap' }, @{ verb = 'breakglass' }, @{ verb = 'enforce' }
    ) {
        $r = Invoke-Stamp -Verb $verb
        $r.exit | Should -Be 69
        $r.output | Should -Match "not built yet: $verb"
    }
    It 'never silently succeeds for a not-built verb even with a valid values file' {
        $w = New-TestWorld
        $r = Invoke-Stamp -Verb 'enforce' -Values $w.values
        $r.exit | Should -Be 69
        Get-LatestReadback $w | Should -BeNullOrEmpty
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
    It 'with no fake clients configured, a built verb refuses with "not built yet: live" rather than touching anything' {
        $w = New-TestWorld
        $saved = $env:STAMP_FAKE_CLIENTS
        try {
            $env:STAMP_FAKE_CLIENTS = $null
            $r = Invoke-Stamp -Verb 'plan' -Values $w.values
            $r.exit | Should -Be 2
            $r.output | Should -Match 'not built yet: live'
        } finally { $env:STAMP_FAKE_CLIENTS = $saved }
    }
}
