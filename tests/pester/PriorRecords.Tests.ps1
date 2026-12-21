# Check 5: write-once prior records (the local-directory helpers), the outside-the-repo rule for their directory [J2-2], and the wrapper's singleton record end to end (J6: in the state storage account).
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1') }

Describe 'Resolve-PriorRecordsDir [J2-2]' {
    BeforeEach { $script:w = New-TestWorld }
    It 'accepts a directory outside the repository' {
        Resolve-PriorRecordsDir -Dir $w.prior | Should -Be ([System.IO.Path]::GetFullPath($w.prior))
    }
    It 'twin: a directory inside the repo working tree refuses by name (absolute)' {
        $e = { Resolve-PriorRecordsDir -Dir (Join-Path $RepoRoot '.stamp' 'prior') } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'prior-dir-inside-repo'
    }
    It 'twin: a relative path that resolves into the repo refuses (resolved from the current directory)' {
        Push-Location $RepoRoot
        try { ({ Resolve-PriorRecordsDir -Dir 'prior' } | Should -Throw -PassThru).Exception.Reason | Should -Be 'prior-dir-inside-repo' } finally { Pop-Location }
    }
    It 'twin: the repo root itself refuses' {
        ({ Resolve-PriorRecordsDir -Dir $RepoRoot } | Should -Throw -PassThru).Exception.Reason | Should -Be 'prior-dir-inside-repo'
    }
    It 'twin: a path escaping with .. into the repo refuses' {
        ({ Resolve-PriorRecordsDir -Dir (Join-Path $RepoRoot 'lib' '..' 'data') } | Should -Throw -PassThru).Exception.Reason | Should -Be 'prior-dir-inside-repo'
    }
    It 'a sibling directory whose name merely starts with the repo name is allowed' {
        $sibling = $RepoRoot.TrimEnd('/', '\') + '-prior'
        Resolve-PriorRecordsDir -Dir $sibling | Should -Be ([System.IO.Path]::GetFullPath($sibling))
    }
    It 'property: 400 generated paths classify correctly (200 inside the repo refused, 200 outside allowed)' {
        $rng = [System.Random]::new(20261220)
        $segments = @('prior', 'state', 'a', 'b1', 'records.d', 'x y', 'lib', 'data', '.stamp', 'deep', 'er')
        $outsideRoot = Join-Path ([System.IO.Path]::GetTempPath()) 'stamp-prop'
        $refused = 0; $allowed = 0
        for ($i = 0; $i -lt 200; $i++) {
            # inside: the repo root plus 1-4 segments, with a '..' pair that stays inside half the time
            $parts = @(1..($rng.Next(1, 5)) | ForEach-Object { $segments[$rng.Next($segments.Count)] })
            if ($rng.Next(2) -eq 0) { $parts = @($parts[0], $segments[$rng.Next($segments.Count)], '..') + @($parts | Select-Object -Skip 1) }
            $inside = [System.IO.Path]::Combine([string[]] (@($RepoRoot) + $parts))
            $e = { Resolve-PriorRecordsDir -Dir $inside } | Should -Throw -PassThru -Because $inside
            $e.Exception.Reason | Should -Be 'prior-dir-inside-repo' -Because $inside
            $refused++
            # outside: a temp root plus the same kind of segments (no '..')
            $parts = @(1..($rng.Next(1, 5)) | ForEach-Object { $segments[$rng.Next($segments.Count)] })
            $outside = [System.IO.Path]::Combine([string[]] (@($outsideRoot) + $parts))
            Resolve-PriorRecordsDir -Dir $outside | Should -Be ([System.IO.Path]::GetFullPath($outside)) -Because $outside
            $allowed++
        }
        $refused | Should -Be 200
        $allowed | Should -Be 200
    }
    It 'end-to-end: a values file pointing prior_records_dir into the repo refuses by name' {
        Set-TestValues $w @{ prior_records_dir = (Join-Path $RepoRoot '.stamp' 'prior') }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'resolves inside the repository working tree'
    }
}

Describe 'Write-PriorRecord / Get-PriorRecord' {
    BeforeEach { $script:w = New-TestWorld }
    It 'writes once and reads back the value' {
        $p = Write-PriorRecord -Dir $w.prior -ObjectId 'securityDefaults' -Value @{ is_enabled = $true }
        Test-Path $p | Should -BeTrue
        (Get-PriorRecord -Dir $w.prior -ObjectId 'securityDefaults').prior_value.is_enabled | Should -BeTrue
    }
    It 'twin: a second write for the same id refuses by name and leaves the first record intact' {
        Write-PriorRecord -Dir $w.prior -ObjectId 'securityDefaults' -Value @{ is_enabled = $true } | Out-Null
        $e = { Write-PriorRecord -Dir $w.prior -ObjectId 'securityDefaults' -Value @{ is_enabled = $false } } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'prior-record-exists'
        (Get-PriorRecord -Dir $w.prior -ObjectId 'securityDefaults').prior_value.is_enabled | Should -BeTrue
    }
    It 'twin: undo path refuses an object with no prior record, by name' {
        $e = { Get-PriorRecord -Dir $w.prior -ObjectId 'tenantAppManagementPolicy' } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'prior-record-missing'
        $e.Exception.Message | Should -Match 'tenantAppManagementPolicy'
    }
    It 'twin: an object id with path characters refuses' {
        ({ Write-PriorRecord -Dir $w.prior -ObjectId '../escape' -Value 1 } | Should -Throw -PassThru).Exception.Reason | Should -Be 'prior-id-invalid'
    }
    It 'end-to-end: apply writes the record to the state storage account, re-apply leaves it alone, undo restores, and refuses when the record is gone' {
        # J6: the singleton record lives in the state storage account (data/singletons.json record), never under prior_records_dir.
        Invoke-Stamp -Verb plan -Values $w.values | Out-Null
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.domain, $Typed.tenant)).exit | Should -Be 0
        (Get-LatestReadback $w).counts.prior_records_written | Should -Be 1
        Test-Path (Join-Path $w.prior 'securityDefaults.json') | Should -BeFalse -Because 'the record is a blob in the state account, not a local file'
        $blobKey = "$((Get-StampData 'singletons').record.container)/securityDefaults.json"
        $before = (Read-FakeState).storage['ststampexample'].blobs[$blobKey]
        $before | Should -Not -BeNullOrEmpty
        Invoke-Stamp -Verb plan -Values $w.values | Out-Null
        $again = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.domain, $Typed.tenant)
        $again.exit | Should -Be 0
        $again.output | Should -Match 'left alone'
        (Read-FakeState).storage['ststampexample'].blobs[$blobKey] | Should -Be $before
        (Get-LatestReadback $w).counts.prior_records_written | Should -Be 0

        # J6: with the record present, undo restores the recorded value (PATCH, read back) before destroy and reports 'restored'.
        $phr0 = (Get-StampData 'confirmations').phrases.undo
        $ok = Invoke-Stamp -Verb undo -Values $w.values -Typed @($Typed.domain, $Typed.tenant, $phr0)
        $ok.exit | Should -Be 0
        $rbu = Get-LatestReadback $w
        @($rbu.objects | Where-Object { $_.id -eq 'securityDefaults' })[0].state | Should -Be 'restored'
        $rbu.counts.prior_records_verified | Should -Be 1
        Invoke-Stamp -Verb plan -Values $w.values | Out-Null
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.domain, $Typed.tenant)).exit | Should -Be 0

        Edit-FakeState { param($s) $s.storage['ststampexample'].blobs = [ordered]@{} }
        $destroysBefore = @((Read-FakeState).calls | Where-Object { $_ -eq 'destroy' }).Count
        $phr = (Get-StampData 'confirmations').phrases.undo
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed @($Typed.domain, $Typed.tenant, $phr)
        $u.exit | Should -Be 2
        $u.output | Should -Match 'no prior record for .securityDefaults'
        @((Read-FakeState).calls | Where-Object { $_ -eq 'destroy' }).Count | Should -Be $destroysBefore -Because 'a refused undo never reaches destroy'
    }
}
