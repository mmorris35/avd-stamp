# Check 4: the freshness record gate (unit twins plus one end-to-end refusal).
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1'); $script:cfg = Get-StampData 'freshness' }

Describe 'Test-FreshnessRecord' {
    BeforeEach { $script:w = New-TestWorld }
    It 'accepts a record dated today whose sha matches the committed catalog' {
        (Test-FreshnessRecord -RecordPath $w.freshness).catalog_sha256 | Should -Be (Get-CommittedCatalogSha)
    }
    It 'accepts a record exactly at the limit (N days from data, not a literal)' {
        $cfg.max_age_days | Should -BeGreaterThan 0
        $r = Get-Content $w.freshness -Raw | ConvertFrom-Json -AsHashtable
        $r.reviewed_on = (Get-Date).ToUniversalTime().AddDays(-$cfg.max_age_days).AddHours(1).ToString('o')
        $r | ConvertTo-Json | Set-Content $w.freshness
        { Test-FreshnessRecord -RecordPath $w.freshness } | Should -Not -Throw
    }
    It 'twin: missing record refuses by name' {
        $e = { Test-FreshnessRecord -RecordPath (Join-Path $w.root 'absent.json') } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'freshness-missing'
        $e.Exception.Message | Should -Match "within $($cfg.max_age_days) days"
    }
    It 'twin [B1]: a record dated in the future (beyond the skew in data) refuses by name' {
        $cfg.max_future_skew_days | Should -BeGreaterOrEqual 0
        $r = Get-Content $w.freshness -Raw | ConvertFrom-Json -AsHashtable
        $r.reviewed_on = (Get-Date).ToUniversalTime().AddDays($cfg.max_future_skew_days + 1).ToString('o')
        $r | ConvertTo-Json | Set-Content $w.freshness
        ($e = { Test-FreshnessRecord -RecordPath $w.freshness } | Should -Throw -PassThru).Exception.Reason | Should -Be 'freshness-future'
        $e.Exception.Message | Should -Match 'future'
    }
    It 'twin [B1]: a far-future typo (year 2062) refuses' {
        $r = Get-Content $w.freshness -Raw | ConvertFrom-Json -AsHashtable
        $r.reviewed_on = '2062-01-01'
        $r | ConvertTo-Json | Set-Content $w.freshness
        ({ Test-FreshnessRecord -RecordPath $w.freshness } | Should -Throw -PassThru).Exception.Reason | Should -Be 'freshness-future'
    }
    It 'twin: an empty path (values file has no freshness_record) refuses by name' {
        ({ Test-FreshnessRecord -RecordPath '' } | Should -Throw -PassThru).Exception.Reason | Should -Be 'freshness-missing'
    }
    It 'twin: stale record (one day past N) refuses by name' {
        $r = Get-Content $w.freshness -Raw | ConvertFrom-Json -AsHashtable
        $r.reviewed_on = (Get-Date).ToUniversalTime().AddDays(-($cfg.max_age_days + 1)).ToString('yyyy-MM-dd')
        $r | ConvertTo-Json | Set-Content $w.freshness
        $e = { Test-FreshnessRecord -RecordPath $w.freshness } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'freshness-stale'
        $e.Exception.Message | Should -Match 'stale'
    }
    It 'twin: wrong catalog sha refuses by name' {
        $r = Get-Content $w.freshness -Raw | ConvertFrom-Json -AsHashtable
        $r.catalog_sha256 = ('0' * 64)
        $r | ConvertTo-Json | Set-Content $w.freshness
        $e = { Test-FreshnessRecord -RecordPath $w.freshness } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'freshness-wrong-sha'
    }
    It 'twin: a record without catalog_sha256 refuses by name' {
        $r = Get-Content $w.freshness -Raw | ConvertFrom-Json -AsHashtable; $r.Remove('catalog_sha256'); $r | ConvertTo-Json | Set-Content $w.freshness
        ({ Test-FreshnessRecord -RecordPath $w.freshness } | Should -Throw -PassThru).Exception.Reason | Should -Be 'freshness-invalid'
    }
    It 'end-to-end: apply with a stale record refuses, and plan does not need the record' {
        Set-TestValues $w @{ freshness_record = (Join-Path $w.root 'absent.json') }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.domain, $Typed.tenant)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'no freshness record'
        (Get-LatestReadback $w).refusal | Should -Be 'freshness-missing'
    }
}
