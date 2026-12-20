# Check 7: the read-back document and its schema (unit, plus the end-to-end documents every verb writes).
BeforeDiscovery { . (Join-Path $PSScriptRoot 'Helpers.ps1') }
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1'); $script:schema = Join-Path $RepoRoot 'readback.schema.json' }

Describe 'readback.schema.json' {
    It 'is valid JSON Schema (draft 2020-12 header, additionalProperties false at the top)' {
        $s = Get-Content $schema -Raw | ConvertFrom-Json -AsHashtable
        $s.'$schema' | Should -Match '2020-12'
        $s.additionalProperties | Should -BeFalse
    }
    It 'accepts a complete sample' {
        $rb = New-Readback -Verb apply -RunId 'abcdef012345' -Clients fake
        $rb.profile = 'personal-research'; $rb.mode = 'SECURE'; $rb.tenant_id = $Typed.tenant
        $rb.mode_change = [ordered]@{ from = 'CMMC'; to = 'SECURE' }
        $rb.objects = @([ordered]@{ id = 'securityDefaults'; type = 'singleton'; state = 'recorded' })
        $rb.finished_utc = (Get-Date).ToUniversalTime().ToString('o'); $rb.result = 'ok'
        Test-ReadbackDocument -Json ($rb | ConvertTo-Json -Depth 32) | Should -BeTrue
    }
    It 'twin: a document with an email field fails the schema' {
        $rb = New-Readback -Verb apply -RunId 'abcdef012345' -Clients fake
        $rb.finished_utc = (Get-Date).ToUniversalTime().ToString('o'); $rb.result = 'ok'
        $rb['operator_email'] = 'someone@example.com'
        $e = { Test-ReadbackDocument -Json ($rb | ConvertTo-Json -Depth 32) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'readback-schema'
    }
    It 'twin: an address-shaped value in an allowed string field is still refused (content scan)' {
        $rb = New-Readback -Verb apply -RunId 'abcdef012345' -Clients fake
        $rb.finished_utc = (Get-Date).ToUniversalTime().ToString('o'); $rb.result = 'ok'
        $rb.objects = @([ordered]@{ id = 'someone@example.com'; state = 'OK' })
        $e = { Test-ReadbackDocument -Json ($rb | ConvertTo-Json -Depth 32) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -BeIn @('readback-schema', 'readback-content')
    }
    It 'twin: a token-shaped value is refused' {
        $rb = New-Readback -Verb apply -RunId 'abcdef012345' -Clients fake
        $rb.finished_utc = (Get-Date).ToUniversalTime().ToString('o'); $rb.result = 'ok'
        $rb.objects = @([ordered]@{ id = 'eyJhbGciOiJQUzI1NiJ9.eyJzdWIiOiJ4In0.sig'; state = 'OK' })
        ({ Test-ReadbackDocument -Json ($rb | ConvertTo-Json -Depth 32) } | Should -Throw -PassThru).Exception.Reason | Should -BeIn @('readback-schema', 'readback-content')
    }
    It 'twin: a tenant id that is not a GUID fails' {
        $rb = New-Readback -Verb apply -RunId 'abcdef012345' -Clients fake
        $rb.finished_utc = (Get-Date).ToUniversalTime().ToString('o'); $rb.result = 'ok'; $rb.tenant_id = 'example.onmicrosoft.com'
        ({ Test-ReadbackDocument -Json ($rb | ConvertTo-Json -Depth 32) } | Should -Throw -PassThru).Exception.Reason | Should -Be 'readback-schema'
    }
    It 'twin: an unknown state value fails' {
        $rb = New-Readback -Verb apply -RunId 'abcdef012345' -Clients fake
        $rb.finished_utc = (Get-Date).ToUniversalTime().ToString('o'); $rb.result = 'ok'
        $rb.objects = @([ordered]@{ id = 'x'; state = 'sort-of-ok' })
        ({ Test-ReadbackDocument -Json ($rb | ConvertTo-Json -Depth 32) } | Should -Throw -PassThru).Exception.Reason | Should -Be 'readback-schema'
    }
}

Describe 'every verb that changes anything writes a validating read-back (end-to-end)' {
    BeforeAll { $script:w = New-TestWorld }
    $undoPhrase = (Get-StampData 'confirmations').phrases.undo
    $verbCases = @(
        @{ verb = 'plan'; typed = @() },
        @{ verb = 'apply'; typed = @('example.onmicrosoft.com', '11111111-2222-3333-4444-555555555555') },
        @{ verb = 'readback'; typed = @() },
        @{ verb = 'undo'; typed = @('example.onmicrosoft.com', '11111111-2222-3333-4444-555555555555', $undoPhrase) },
        @{ verb = 'verify-clean'; typed = @() }
    )
    It '<verb> writes a read-back that validates and names the verb' -ForEach $verbCases {
        $r = Invoke-Stamp -Verb $verb -Values $w.values -Typed $typed
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        $rb.verb | Should -Be $verb
        $rb.result | Should -Be 'ok'
        $rb.clients | Should -Be 'fake'
        Test-ReadbackDocument -Json (Get-Content (Join-Path $w.state 'readback' 'readback-latest.json') -Raw) | Should -BeTrue
    }
    It 'verify-clean exits non-zero and lists counts when stamp objects remain' {
        Edit-FakeState { param($s) $s.stamp_objects = @(@{ id = '22222222-2222-3333-4444-555555555555'; type = 'conditionalAccessPolicy' }) }
        $r = Invoke-Stamp -Verb verify-clean -Values $w.values
        $r.exit | Should -Be 2
        $rb = Get-LatestReadback $w
        $rb.counts.objects_left | Should -Be 1
        $rb.objects[0].state | Should -Be 'left'
    }
    It 'the read-back files hold no @ and no tenant domain' {
        $all = (Get-ChildItem (Join-Path $w.state 'readback') -Filter '*.json' | Get-Content -Raw) -join "`n"
        $all | Should -Not -Match '@'
        $all | Should -Not -Match 'onmicrosoft'
    }
}
