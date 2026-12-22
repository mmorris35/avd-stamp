# Check 2: typed confirmations (unit, with a scripted reader; twins by name). Phrases come from data/confirmations.json.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:phrases = (Get-StampData 'confirmations').phrases
    function New-Reader { param([string[]] $Lines) $q = [System.Collections.Queue]::new($Lines); return { param($prompt) Write-Debug "prompt: $prompt"; if ($q.Count) { $q.Dequeue() } else { '' } }.GetNewClosure() }
}

Describe 'Assert-ValuesTenant: the tenant id comes from the values file and is compared with Graph; nobody types it' {
    BeforeEach { $script:w = New-TestWorld; $script:clients = New-FakeClients }
    It 'accepts the values file''s tenant and returns its id' {
        (Assert-ValuesTenant -Graph $clients.graph -TenantId $Typed.tenant).tenant_id | Should -Be $Typed.tenant
    }
    It 'twin: a values file naming another tenant refuses by name, naming both ids and the domain' {
        $e = { Assert-ValuesTenant -Graph $clients.graph -TenantId '99999999-2222-3333-4444-555555555555' } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'tenant-mismatch'
        $e.Exception.Message | Should -Match "example\.onmicrosoft\.com \($($Typed.tenant)\).*99999999-2222"
    }
    It 'twin: a values file with no tenant id refuses by name' {
        ({ Assert-ValuesTenant -Graph $clients.graph -TenantId '' } | Should -Throw -PassThru).Exception.Reason | Should -Be 'tenant-mismatch'
    }
    It 'refuses when Graph returns no usable organization' {
        Edit-FakeState { param($s) $s.organization.tenant_id = 'not-a-guid' }
        ({ Assert-ValuesTenant -Graph $clients.graph -TenantId 'not-a-guid' } | Should -Throw -PassThru).Exception.Reason | Should -Be 'graph-organization-invalid'
    }
    It 'no code asks for a tenant domain or id: the prompts in data are the phrases'' only' {
        $c = Get-StampData 'confirmations'
        @($c.prompts.Keys | Sort-Object) | Should -Be @(@($c.phrases.Keys) + @('cycle', 'entry', 'instruction') | Sort-Object)
        ($c.prompts.Values | ForEach-Object { $_ }) -join ' ' | Should -Not -Match '(?i)type the (tenant|domain)'
    }
    It 'the request for <name> says what happens, then shows the exact words alone on their own line' -ForEach @(@{ name = 'undo' }, @{ name = 'enforce' }, @{ name = 'apply' }) {
        $lines = @(Show-PhraseRequest -Name $name -Data (Get-StampData 'confirmations') 6>&1 | ForEach-Object { "$_" })
        $at = [array]::IndexOf($lines, "    $($phrases[$name])")
        $at | Should -BeGreaterThan 0
        $lines[$at - 2] | Should -Be 'To go on, type exactly this and press Enter:'
        $lines[1] | Should -Match '^This '
    }
}

Describe 'Confirm-TypedPhrase (undo, enforce): phrases are data' {
    It 'data/confirmations.json defines a distinct phrase for undo and for enforce' {
        $phrases.undo | Should -Not -BeNullOrEmpty
        $phrases.enforce | Should -Not -BeNullOrEmpty
        $phrases.undo | Should -Not -Be $phrases.enforce
    }
    It 'accepts the <name> phrase from data' -ForEach @(@{ name = 'undo' }, @{ name = 'enforce' }) {
        Confirm-TypedPhrase -Name $name -Reader (New-Reader @($phrases[$name])) | Should -BeTrue
    }
    It 'twin: wrong phrase for <name> refuses by name' -ForEach @(@{ name = 'undo' }, @{ name = 'enforce' }) {
        $e = { Confirm-TypedPhrase -Name $name -Reader (New-Reader @('no')) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'confirm-phrase-mismatch'
        $e.Exception.Message | Should -Match $name
    }
    It 'twin: the undo phrase does not satisfy enforce, nor the other way round' {
        ({ Confirm-TypedPhrase -Name 'enforce' -Reader (New-Reader @($phrases.undo)) } | Should -Throw -PassThru).Exception.Reason | Should -Be 'confirm-phrase-mismatch'
        ({ Confirm-TypedPhrase -Name 'undo' -Reader (New-Reader @($phrases.enforce)) } | Should -Throw -PassThru).Exception.Reason | Should -Be 'confirm-phrase-mismatch'
    }
    It 'twin: empty input for <name> refuses by name' -ForEach @(@{ name = 'undo' }, @{ name = 'enforce' }) {
        $e = { Confirm-TypedPhrase -Name $name -Reader (New-Reader @('')) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'confirm-phrase-empty'
    }
    It 'twin: a phrase name not in data refuses by name' {
        ({ Confirm-TypedPhrase -Name 'nuke' -Reader (New-Reader @('nuke')) } | Should -Throw -PassThru).Exception.Reason | Should -Be 'phrase-undefined'
    }
    It 'the phrases are not literals in code: lib/ holds none of them, and stamp.ps1 reads no typed input itself' {
        $libFiles = @(Get-ChildItem (Join-Path $RepoRoot 'lib') -Filter '*.ps1' | ForEach-Object FullName)
        foreach ($p in $phrases.Values) {
            foreach ($f in $libFiles) { (Get-Content -LiteralPath $f -Raw) | Should -Not -Match ([regex]::Escape("'$p'")) -Because "$f must not hold the phrase '$p'" }
        }
        $stamp = Get-Content -LiteralPath $StampScript -Raw
        foreach ($p in ($phrases.Values | Where-Object { $_ -match ' ' })) { $stamp | Should -Not -Match ([regex]::Escape($p)) }
        $stamp | Should -Not -Match 'Read-Host|ReadLine'
    }
}

Describe 'apply through stamp.ps1 reads the typed lines from stdin (end-to-end)' {
    BeforeEach { $script:w = New-TestWorld; Invoke-Stamp -Verb plan -Values $w.values | Out-Null }
    It 'twin: no yes on stdin refuses apply and writes a refused read-back; the tenant was printed before the question' {
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed @('no')
        $r.exit | Should -Be 2
        $r.output | Should -Match 'tenant: example\.onmicrosoft\.com \(11111111-2222-3333-4444-555555555555\)'
        (Get-LatestReadback $w).result | Should -Be 'refused'
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-phrase-mismatch'
        (Get-LatestReadback $w).counts.resources_changed | Should -Be 0
    }
    It 'yes lets apply proceed' {
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $r.exit | Should -Be 0
        (Get-LatestReadback $w).tenant_id | Should -Be $Typed.tenant
    }
    It 'twin: Graph answering for another tenant than the values file refuses apply by name before the question' {
        Edit-FakeState { param($s) $s.organization.tenant_id = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'tenant-mismatch'
    }
    It 'undo needs the undo phrase from data and (for customer-enclave) the extra phrase' {
        Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply) | Out-Null
        $bad = Invoke-Stamp -Verb undo -Values $w.values -Typed @('please')
        $bad.exit | Should -Be 2
        $bad.output | Should -Match 'does not match the undo phrase'
        $ok = Invoke-Stamp -Verb undo -Values $w.values -Typed @($phrases.undo)
        $ok.exit | Should -Be 0
    }
}
