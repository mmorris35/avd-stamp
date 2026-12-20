# Check 3: profile and mode load from the values file; allowed values are data; recorded in the read-back; a mode switch is a planned diff.
BeforeDiscovery { . (Join-Path $PSScriptRoot 'Helpers.ps1') }
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1'); $script:profilesData = Get-StampData 'profiles' }

Describe 'Get-StampValues (unit)' {
    BeforeEach { $script:w = New-TestWorld }
    $profileCases = @((Get-StampData 'profiles').profiles.Keys | ForEach-Object { @{ p = $_ } })
    $modeCases = @((Get-StampData 'profiles').modes | ForEach-Object { @{ m = $_ } })
    It 'loads profile and mode from the values file' {
        $v = Get-StampValues -Path $w.values
        $v.profile | Should -Be 'personal-research'
        $v.mode | Should -Be 'CMMC'
    }
    It 'accepts every profile listed in data/profiles.json: <p>' -ForEach $profileCases {
        Set-TestValues $w @{ profile = $p }
        (Get-StampValues -Path $w.values).profile | Should -Be $p
    }
    It 'accepts every mode listed in data/profiles.json: <m>' -ForEach $modeCases {
        Set-TestValues $w @{ mode = $m }
        (Get-StampValues -Path $w.values).mode | Should -Be $m
    }
    It 'the allowed values come from data, not code: lib/Values.ps1 names no profile or mode literal' {
        $src = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'Values.ps1') -Raw
        foreach ($lit in @($profilesData.profiles.Keys) + @($profilesData.modes)) { $src | Should -Not -Match ([regex]::Escape("'$lit'")) }
    }
    It 'twin: a profile not in data refuses by name' {
        Set-TestValues $w @{ profile = 'osprey' }
        ({ Get-StampValues -Path $w.values } | Should -Throw -PassThru).Exception.Reason | Should -Be 'profile-not-allowed'
    }
    It 'twin: a mode not in data refuses by name (case matters: cmmc is not CMMC)' {
        Set-TestValues $w @{ mode = 'cmmc' }
        ({ Get-StampValues -Path $w.values } | Should -Throw -PassThru).Exception.Reason | Should -Be 'mode-not-allowed'
    }
    It 'twin: a values file without a profile refuses (section 15.3: the profile is required)' {
        $v = Get-Content $w.values -Raw | ConvertFrom-Json -AsHashtable; $v.Remove('profile'); $v | ConvertTo-Json | Set-Content $w.values
        ({ Get-StampValues -Path $w.values } | Should -Throw -PassThru).Exception.Reason | Should -Be 'values-missing-key'
    }
    It 'twin: a missing values file refuses by name' {
        ({ Get-StampValues -Path (Join-Path $w.root 'nope.json') } | Should -Throw -PassThru).Exception.Reason | Should -Be 'file-missing'
    }
    It 'data/profiles.json carries one allowed_signers row per profile (read by J3, not by J2)' {
        foreach ($p in $profilesData.profiles.Keys) { @($profilesData.profiles[$p].allowed_signers).Count | Should -BeGreaterThan 0 }
        $libSrc = (Get-ChildItem (Join-Path $RepoRoot 'lib') -Filter '*.ps1' | Get-Content -Raw) -join "`n"
        $libSrc + (Get-Content $StampScript -Raw) | Should -Not -Match 'allowed_signers'
    }
}

Describe 'profile and mode in the read-back, and the mode switch as a planned diff (end-to-end)' {
    BeforeEach { $script:w = New-TestWorld }
    It 'plan records the chosen profile and mode in the read-back' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $rb = Get-LatestReadback $w
        $rb.profile | Should -Be 'personal-research'
        $rb.mode | Should -Be 'CMMC'
        $rb.mode_change.from | Should -BeNullOrEmpty
        $rb.mode_change.to | Should -Be 'CMMC'
    }
    It 'after an apply in CMMC, a SECURE plan shows the diff and apply of the old plan is refused until re-planned' {
        Invoke-Stamp -Verb plan -Values $w.values | Out-Null
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.domain, $Typed.tenant)).exit | Should -Be 0
        (Get-LatestReadback $w).mode | Should -Be 'CMMC'

        Set-TestValues $w @{ mode = 'SECURE' }
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.domain, $Typed.tenant)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'never applied without a plan'
        (Get-LatestReadback $w).refusal | Should -Be 'plan-stale'

        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0
        $p.output | Should -Match 'planned diff: mode CMMC -> SECURE'
        $rb = Get-LatestReadback $w
        $rb.mode_change.from | Should -Be 'CMMC'
        $rb.mode_change.to | Should -Be 'SECURE'

        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.domain, $Typed.tenant)).exit | Should -Be 0
        $rb = Get-LatestReadback $w
        $rb.mode | Should -Be 'SECURE'
        $rb.mode_change.from | Should -Be 'CMMC'
    }
    It 'twin: switching profile on a stamped tenant is refused by name (section 15.3)' {
        Invoke-Stamp -Verb plan -Values $w.values | Out-Null
        Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.domain, $Typed.tenant) | Out-Null
        Set-TestValues $w @{ profile = 'customer-enclave' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'cannot change'
    }
}
