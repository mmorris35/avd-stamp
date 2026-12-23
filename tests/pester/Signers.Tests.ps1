# Check 3: the signer interface, two implementations, the ONE selection rule [X1], and the test-only key gate [J3-3].
BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    $script:ProfilesPath = Join-Path (Get-RepoRoot) 'data' 'profiles.json'
}

Describe 'interface (unit)' {
    It '<name> implements Name, GetSignerInfo and NewAssertion' -ForEach @(@{ name = 'software' }, @{ name = 'tpm' }) {
        $s = Get-Signer -Name $name
        $s.Name | Should -BeExactly $name
        $s.GetSignerInfo | Should -BeOfType [scriptblock]
        $s.NewAssertion | Should -BeOfType [scriptblock]
    }
    It 'refuses an unknown signer by name' {
        { Get-Signer -Name 'yubikey' } | Should -Throw "*signer-unknown*'yubikey'*"
        { Get-Signer -Name '../lib/identity/Assertion' } | Should -Throw '*signer-unknown*'
    }
    It 'exactly two implementations ship: software and tpm' {
        $files = @(Get-ChildItem (Join-Path (Get-RepoRoot) 'signers') -Filter '*.ps1' | Where-Object Name -ne 'Signer.ps1' | ForEach-Object BaseName | Sort-Object)
        $files | Should -Be @('software', 'tpm')
    }
}

Describe 'tpm stub (unit)' {
    It 'refuses Get-SignerInfo with the spike message' {
        { Get-SignerInfo -Signer (Get-Signer tpm) } | Should -Throw '*TPM signer not yet spiked (S2)*'
    }
    It 'refuses New-Assertion with the spike message' {
        $pair = New-TestSignerPair
        { New-Assertion -Signer (Get-Signer tpm) -SignerInfo $pair.Info -ClientId $script:TestClientId -Audience 'x' } | Should -Throw '*TPM signer not yet spiked (S2)*'
    }
}

Describe '[X1] signer selection reads allowed_signers in data/profiles.json and nothing else (unit, twins)' {
    It 'personal-research may use <name>' -ForEach @(@{ name = 'software' }, @{ name = 'tpm' }) {
        (Select-Signer -ProfileName 'personal-research' -Name $name).Name | Should -Be $name
    }
    It 'customer-enclave may use tpm' { (Select-Signer -ProfileName 'customer-enclave' -Name 'tpm').Name | Should -Be 'tpm' }
    It 'customer-enclave plus the software signer refuses by name' {
        { Select-Signer -ProfileName 'customer-enclave' -Name 'software' } | Should -Throw "*signer-not-allowed*'customer-enclave'*'software'*"
    }
    It 'an unknown profile refuses by name' {
        { Select-Signer -ProfileName 'Personal-Research' -Name 'software' } | Should -Throw "*profile-not-allowed*'Personal-Research'*"
    }
    It 'a profile without the rule refuses rather than defaulting' {
        $p = Join-Path ([System.IO.Path]::GetTempPath()) ("profiles-" + [guid]::NewGuid().ToString('N') + '.json')
        '{"profiles":{"personal-research":{}}}' | Set-Content -LiteralPath $p
        { Select-Signer -ProfileName 'personal-research' -Name 'software' -ProfilesPath $p } | Should -Throw '*signer-rule-missing*'
    }
    It 'the rule is read from the data file: an edited copy changes the answer' {
        $p = Join-Path ([System.IO.Path]::GetTempPath()) ("profiles-" + [guid]::NewGuid().ToString('N') + '.json')
        '{"profiles":{"customer-enclave":{"allowed_signers":["software"]}}}' | Set-Content -LiteralPath $p
        (Select-Signer -ProfileName 'customer-enclave' -Name 'software' -ProfilesPath $p).Name | Should -Be 'software'
    }
    It 'the data file says what the design says: personal-research software+tpm, customer-enclave tpm' {
        $d = Get-Content -LiteralPath $script:ProfilesPath -Raw | ConvertFrom-Json
        @($d.profiles.'personal-research'.allowed_signers) | Should -Be @('software', 'tpm')
        @($d.profiles.'customer-enclave'.allowed_signers) | Should -Be @('tpm')
    }
    It 'signers/Signer.ps1 is the only code that names allowed_signers' {
        $root = Get-RepoRoot
        $readers = @(Get-ChildItem -Path (Join-Path $root 'lib'), (Join-Path $root 'signers') -Recurse -Filter '*.ps1' | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match 'allowed_signers' } | ForEach-Object { $_.FullName.Substring($root.Length + 1).Replace('\', '/') })
        $readers | Should -Be @('signers/Signer.ps1')
        $stamp = Join-Path $root 'stamp.ps1'
        if (Test-Path $stamp) { (Get-Content -LiteralPath $stamp -Raw) | Should -Not -Match 'allowed_signers' }
    }
}

Describe 'software signer, test-only in-memory key (unit)' {
    It 'is available under the Pester harness and marks itself TestOnly' {
        $pair = New-TestSignerPair
        $pair.Info.Signer | Should -Be 'software'
        $pair.Info.KeySource | Should -Be 'test-in-memory'
        $pair.Info.TestOnly | Should -BeTrue
        $pair.Info.Certificate.HasPrivateKey | Should -BeTrue
    }
    It 'certificate lifetime comes from data (default 30 days)' {
        $days = (Get-SignerSettings).software.certificate_lifetime_days
        $days | Should -Be 30
        $pair = New-TestSignerPair
        ($pair.Info.NotAfter - [datetime]::UtcNow).TotalDays | Should -BeGreaterThan ($days - 1)
        ($pair.Info.NotAfter - [datetime]::UtcNow).TotalDays | Should -BeLessThan ($days + 1)
        $short = Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'test-in-memory'; LifetimeDays = 3 }
        ($short.NotAfter - [datetime]::UtcNow).TotalDays | Should -BeLessThan 4
    }
    It 'a new certificate''s dates are local times: the cmdlet reads them as wall time' {
        $d = Get-SignerCertificateDates -LifetimeDays 30
        $d.NotBefore.Kind | Should -Be 'Local'
        $d.NotAfter.Kind | Should -Be 'Local'
        ([datetime]::UtcNow - $d.NotBefore.ToUniversalTime()).TotalMinutes | Should -BeGreaterThan 4.9
        ([datetime]::UtcNow - $d.NotBefore.ToUniversalTime()).TotalMinutes | Should -BeLessThan 6
        ($d.NotAfter - $d.NotBefore).TotalMinutes | Should -BeGreaterThan (30 * 1440)
    }
    It 'a certificate that is not valid yet, or no longer, is named with both times; a valid one is not' {
        $c = (New-TestSignerPair).Info.Certificate
        Get-SignerCertificateDateProblem -Certificate $c | Should -BeNullOrEmpty
        $early = Get-SignerCertificateDateProblem -Certificate $c -Now ([datetime]::UtcNow.AddHours(-8))
        $early | Should -Match "not valid until $($c.NotBefore.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss'))Z"
        $early | Should -Not -Match 'expired'
        Get-SignerCertificateDateProblem -Certificate $c -Now ([datetime]::UtcNow.AddDays(31)) | Should -Match 'expired at'
    }
    It 'refuses an unknown key source by name' {
        { Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'usb' } } | Should -Throw "*software-signer-key-source*'usb'*"
    }
    It '[J3-3] selecting the test-only key outside the harness refuses by name (end-to-end, child process)' {
        $entry = Join-Path (Get-RepoRoot) 'signers' 'Signer.ps1'
        $script = ". '$entry'; try { Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'test-in-memory' } | Out-Null; 'SELECTED' } catch { 'REFUSED: ' + `$_.Exception.Message }"
        $out = & pwsh -NoProfile -NonInteractive -Command $script 2>&1 | Out-String
        $out | Should -Match 'REFUSED: refused: test-only-key-outside-tests'
        $out | Should -Not -Match 'SELECTED'
    }
    It '[J3-3] the gate is Pester on the call stack, not an environment variable' {
        $raw = Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'signers' 'software.ps1') -Raw
        $raw | Should -Match 'Test-StampTestHarness'
        $raw | Should -Not -Match '\$env:'
        (Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'signers' 'Signer.ps1') -Raw) | Should -Not -Match '\$env:'
    }
}

Describe 'software signer, certificate store (Windows only)' -Skip:(-not $IsWindows) {
    It 'creates a non-exportable software KSP key, refuses export, and is removed afterwards' {
        $signer = Get-Signer software
        $info = Get-SignerInfo -Signer $signer -Options @{ KeySource = 'store'; ClientId = $script:TestClientId; Create = $true; LifetimeDays = 1 }
        try {
            $info.Exportable | Should -BeFalse
            $info.TestOnly | Should -BeFalse
            $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($info.Certificate)
            $key | Should -BeOfType [System.Security.Cryptography.RSACng]
            $key.Key.ExportPolicy | Should -Be ([System.Security.Cryptography.CngExportPolicies]::None)
            $key.Key.Provider.Provider | Should -Be (Get-SignerSettings).software.provider
            { $info.Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx) } | Should -Throw
            $again = Get-SignerInfo -Signer $signer -Options @{ KeySource = 'store'; Thumbprint = $info.Thumbprint }
            $again.Thumbprint | Should -Be $info.Thumbprint
            $jwt = New-Assertion -Signer $signer -SignerInfo $info -ClientId $script:TestClientId -Audience (Get-AssertionAudience $script:TestTenantId)
            (Test-ClientAssertion -Jwt $jwt -Certificate $info.Certificate -ClientId $script:TestClientId -Audience (Get-AssertionAudience $script:TestTenantId)).Valid | Should -BeTrue
        }
        finally {
            Get-ChildItem Cert:\CurrentUser\My | Where-Object Thumbprint -eq $info.Thumbprint | Remove-Item -Force
        }
    }
    It 'a new certificate is valid now on a PC that is not on UTC (CI only: the runner''s time zone is changed for a child process and put back)' -Skip:(-not $env:CI) {
        # The first live sign-in (2026-12-22, Pacific time): the certificate started 8 hours in the future, and Entra called it expired.
        $before = (& tzutil /g | Out-String).Trim()
        try {
            & tzutil /s 'Pacific Standard Time'
            $entry = Join-Path (Get-RepoRoot) 'signers' 'Signer.ps1'
            $script = ". '$entry'; `$i = Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'store'; Create = `$true; LifetimeDays = 1 }; `$c = `$i.Certificate; `$n = [datetime]::UtcNow; 'zone ' + [TimeZoneInfo]::Local.BaseUtcOffset.TotalHours; 'start ' + [math]::Round((`$c.NotBefore.ToUniversalTime() - `$n).TotalMinutes); 'end ' + [math]::Round((`$c.NotAfter.ToUniversalTime() - `$n).TotalMinutes); Get-ChildItem Cert:\CurrentUser\My | Where-Object Thumbprint -eq `$c.Thumbprint | Remove-Item -Force"
            $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $script 2>&1 | Out-String
        }
        finally { & tzutil /s $before }
        $out | Should -Match 'zone -8' -Because 'otherwise this proves nothing'
        $out | Should -Match '(?m)^start -[4-6]\r?$' -Because $out
        $out | Should -Match '(?m)^end (1439|1440)\r?$' -Because $out
    }
    It 'refuses a thumbprint that is not in the store' {
        { Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'store'; Thumbprint = ('0' * 40) } } | Should -Throw '*software-signer-cert-missing*'
    }
}

Describe 'software signer, certificate store (non-Windows)' -Skip:$IsWindows {
    It 'refuses the store key source by name on this OS' {
        { Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'store'; Create = $true } } | Should -Throw '*software-signer-needs-windows*'
    }
    It 'the default key source is the store, so a bare call refuses too (nothing falls back to the test key)' {
        { Get-SignerInfo -Signer (Get-Signer software) -Options @{ Create = $true } } | Should -Throw '*software-signer-needs-windows*'
    }
}
