# Check 2: typed confirmations (unit, with a scripted reader; twins by name). Phrases come from data/confirmations.json.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:phrases = (Get-StampData 'confirmations').phrases
    function New-Reader { param([string[]] $Lines) $q = [System.Collections.Queue]::new($Lines); return { param($prompt) Write-Debug "prompt: $prompt"; if ($q.Count) { $q.Dequeue() } else { '' } }.GetNewClosure() }
}

Describe 'Confirm-TypedTenant (apply): domain AND tenant id must match Graph' {
    BeforeEach { $script:w = New-TestWorld; $script:clients = New-FakeClients }
    It 'accepts the exact domain and tenant id the fake Graph returns' {
        $r = Confirm-TypedTenant -Graph $clients.graph -Reader (New-Reader @($Typed.domain, $Typed.tenant))
        $r.tenant_id | Should -Be $Typed.tenant
    }
    It 'tolerates surrounding whitespace only' {
        { Confirm-TypedTenant -Graph $clients.graph -Reader (New-Reader @(" $($Typed.domain) ", "$($Typed.tenant)`t")) } | Should -Not -Throw
    }
    It 'twin: wrong domain refuses by name' {
        $e = { Confirm-TypedTenant -Graph $clients.graph -Reader (New-Reader @('other.onmicrosoft.com', $Typed.tenant)) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'confirm-domain-mismatch'
        $e.Exception.Message | Should -Match 'typed domain does not match'
    }
    It 'twin: wrong tenant id refuses by name' {
        $e = { Confirm-TypedTenant -Graph $clients.graph -Reader (New-Reader @($Typed.domain, '99999999-2222-3333-4444-555555555555')) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'confirm-tenant-id-mismatch'
    }
    It 'twin: empty domain refuses by name' {
        $e = { Confirm-TypedTenant -Graph $clients.graph -Reader (New-Reader @('', $Typed.tenant)) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'confirm-domain-empty'
    }
    It 'twin: empty tenant id refuses by name' {
        $e = { Confirm-TypedTenant -Graph $clients.graph -Reader (New-Reader @($Typed.domain, '   ')) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'confirm-tenant-id-empty'
    }
    It 'twin: the domain alone is not enough (the id is asked second, so a wrong id still refuses)' {
        $e = { Confirm-TypedTenant -Graph $clients.graph -Reader (New-Reader @($Typed.domain)) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'confirm-tenant-id-empty'
    }
    It 'refuses when Graph returns no usable organization' {
        Edit-FakeState { param($s) $s.organization.tenant_id = 'not-a-guid' }
        $e = { Confirm-TypedTenant -Graph $clients.graph -Reader (New-Reader @($Typed.domain, 'not-a-guid')) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'graph-organization-invalid'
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
        $e = { Confirm-TypedPhrase -Name $name -Reader (New-Reader @('yes')) } | Should -Throw -PassThru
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
    It 'twin: a wrong domain on stdin refuses apply and writes a refused read-back' {
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed @('wrong.example', $Typed.tenant)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'typed domain does not match'
        (Get-LatestReadback $w).result | Should -Be 'refused'
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-domain-mismatch'
    }
    It 'both values right lets apply proceed' {
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.domain, $Typed.tenant)
        $r.exit | Should -Be 0
        (Get-LatestReadback $w).tenant_id | Should -Be $Typed.tenant
    }
    It 'undo needs the tenant pair, the undo phrase from data, and (for customer-enclave) the extra phrase' {
        Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.domain, $Typed.tenant) | Out-Null
        $bad = Invoke-Stamp -Verb undo -Values $w.values -Typed @($Typed.domain, $Typed.tenant, 'please')
        $bad.exit | Should -Be 2
        $bad.output | Should -Match 'does not match the undo phrase'
        $ok = Invoke-Stamp -Verb undo -Values $w.values -Typed @($Typed.domain, $Typed.tenant, $phrases.undo)
        $ok.exit | Should -Be 0
    }
}
