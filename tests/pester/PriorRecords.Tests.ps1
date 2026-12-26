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
