# Check 3: the signer interface, two implementations, the ONE selection rule [X1], and the test-only key gate [J3-3].
# The TPM signer against a provider seam (the contract, the creation parameters, the unavailable twin, the data
# algorithm order and its fallback twin), and on Windows the live Platform Crypto Provider when the host has one.

# A twin key for design 18.3: an RSA that refuses one padding mode the way the operator's TPM refused RSA-PSS in S1
# ('Invalid flags specified'), delegating everything else to a real in-memory key.
class RefusingRsa : System.Security.Cryptography.RSA {
    [System.Security.Cryptography.RSA] $Inner
    [System.Security.Cryptography.RSASignaturePaddingMode] $Refuse
    RefusingRsa([System.Security.Cryptography.RSA] $inner, [System.Security.Cryptography.RSASignaturePaddingMode] $refuse) { $this.Inner = $inner; $this.Refuse = $refuse }
    [System.Security.Cryptography.RSAParameters] ExportParameters([bool] $includePrivate) { return $this.Inner.ExportParameters($includePrivate) }
    [void] ImportParameters([System.Security.Cryptography.RSAParameters] $p) { $this.Inner.ImportParameters($p) }
    [byte[]] SignData([byte[]] $data, [System.Security.Cryptography.HashAlgorithmName] $hash, [System.Security.Cryptography.RSASignaturePadding] $padding) {
        if ($padding.Mode -eq $this.Refuse) { throw [System.Security.Cryptography.CryptographicException]::new('Invalid flags specified') }
        return $this.Inner.SignData($data, $hash, $padding)
    }
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    $script:ProfilesPath = Join-Path (Get-RepoRoot) 'data' 'profiles.json'
    $script:TpmSettings = (Get-SignerSettings).tpm

    function New-TestKeyProvider {
        # The provider seam for the TPM signer (signers/tpm.ps1 -Provider): records the creation parameters it is handed and
        # answers with an in-memory key and certificate; -Unavailable models a host without the Platform Crypto Provider;
        # -LateHours one whose certificates start that much later than asked.
        param([switch] $Unavailable, [int] $LateHours = 0)
        $p = [pscustomobject]@{ Kind = 'test-seam'; Available = (-not $Unavailable); Calls = [System.Collections.Generic.List[string]]::new(); CreateParameters = $null; Certificate = $null; LateHours = $LateHours }
        $p | Add-Member -MemberType ScriptMethod -Name IsAvailable -Value { $this.Calls.Add('IsAvailable'); return [bool] $this.Available }
        $p | Add-Member -MemberType ScriptMethod -Name Create -Value {
            param([hashtable] $Parameters)
            $this.Calls.Add('Create'); $this.CreateParameters = $Parameters
            $rsa = [System.Security.Cryptography.RSA]::Create([int] $Parameters.KeyLength)
            $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new([string] $Parameters.Subject, $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $this.Certificate = $request.CreateSelfSigned(([datetime] $Parameters.NotBefore).AddHours($this.LateHours), [datetime] $Parameters.NotAfter)
            return $this.Certificate
        }
        $p | Add-Member -MemberType ScriptMethod -Name Open -Value { param([string] $StorePath, [string] $Thumbprint) $this.Calls.Add("Open $StorePath $Thumbprint"); if ($this.Certificate -and $this.Certificate.Thumbprint -eq $Thumbprint) { return $this.Certificate }; return $null }
        $p | Add-Member -MemberType ScriptMethod -Name Remove -Value { param($Certificate) $this.Calls.Add("Remove $($Certificate.Thumbprint)"); $this.Certificate = $null }
        return $p
    }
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

Describe 'the TPM signer against a provider seam (unit, twins)' {
    It 'contract: the TPM signer''s info carries every property the software signer''s does, plus Algorithm, Provider and UiProtected' {
        $seam = New-TestKeyProvider
        $tpm = Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Create = $true; ClientId = $script:TestClientId; Provider = $seam }
        $soft = (New-TestSignerPair).Info
        $softNames = @($soft.PSObject.Properties.Name | Sort-Object)
        $tpmNames = @($tpm.PSObject.Properties.Name | Sort-Object)
        foreach ($n in $softNames) { $tpmNames | Should -Contain $n }
        $tpmNames | Should -Contain 'Provider'; $tpmNames | Should -Contain 'UiProtected'
        $tpm.Signer | Should -BeExactly 'tpm'
        $tpm.KeySource | Should -Be 'test-seam'
        $tpm.TestOnly | Should -BeTrue
        $tpm.Exportable | Should -BeFalse
        $tpm.Provider | Should -Be $TpmSettings.provider
        $tpm.UiProtected | Should -BeFalse -Because 'data/signers.json tpm.ui_protection.decision is deferred (W1)'
        $TpmSettings.ui_protection.decision | Should -Be 'deferred'
        $tpm.Certificate.HasPrivateKey | Should -BeTrue
        @($seam.Calls) | Should -Be @('IsAvailable', 'Create')
    }
    It 'creation parameters, asserted on the seam: export policy NonExportable, the data provider, RSA, the data length, SHA256, protection as data decides (None: deferred)' {
        $seam = New-TestKeyProvider
        $null = Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Create = $true; ClientId = $script:TestClientId; Provider = $seam }
        $p = $seam.CreateParameters
        $p.KeyExportPolicy | Should -BeExactly 'NonExportable'
        $p.Provider | Should -BeExactly 'Microsoft Platform Crypto Provider'
        $p.Provider | Should -BeExactly $TpmSettings.provider
        $p.KeyAlgorithm | Should -BeExactly 'RSA'
        $p.KeyLength | Should -Be ([int] $TpmSettings.key_length)
        $p.HashAlgorithm | Should -BeExactly 'SHA256'
        $p.KeyProtection | Should -BeExactly 'None'
        $p.KeyUsage | Should -BeExactly 'DigitalSignature'
        $p.CertStoreLocation | Should -Be "Cert:\$($TpmSettings.store_location)\$($TpmSettings.store_name)"
        $p.Subject | Should -Be "$($TpmSettings.subject_prefix) $($script:TestClientId)"
        ([datetime] $p.NotAfter - [datetime] $p.NotBefore).TotalDays | Should -BeGreaterThan ([int] $TpmSettings.certificate_lifetime_days - 1)
        # New-SelfSignedCertificate reads these as local wall time; a UTC value starts the certificate late by the PC's offset.
        ([datetime] $p.NotBefore).Kind | Should -Be 'Local'
        ([datetime] $p.NotAfter).Kind | Should -Be 'Local'
    }
    It 'twin: a new certificate that is not valid now is refused by name, removed again, and never returned' {
        $seam = New-TestKeyProvider -LateHours 8
        $e = { Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Create = $true; ClientId = $script:TestClientId; Provider = $seam } } | Should -Throw -PassThru
        $e.Exception.Message | Should -Match 'tpm-signer-cert-dates'
        $e.Exception.Message | Should -Match 'is not valid until'
        @($seam.Calls)[-1] | Should -Match '^Remove [0-9A-F]{40}$'
        $seam.Certificate | Should -BeNullOrEmpty
    }
    It 'twin: a host without the Platform Crypto Provider refuses by name (tpm-signer-unavailable) and never falls back to the software signer' {
        $seam = New-TestKeyProvider -Unavailable
        $e = { Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Create = $true; Provider = $seam } } | Should -Throw -PassThru
        $e.Exception.Message | Should -Match 'tpm-signer-unavailable'
        $e.Exception.Message | Should -Match 'never falls back to the software signer'
        @($seam.Calls) | Should -Be @('IsAvailable') -Because 'nothing is created'
        (Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'signers' 'tpm.ps1') -Raw) | Should -Not -Match "Get-Signer -Name 'software'|software\.ps1'" -Because 'no code path reaches the software signer'
    }
    It 'twin: without -Thumbprint or -Create the TPM signer refuses by name; an unknown thumbprint refuses by name' {
        $seam = New-TestKeyProvider
        { Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Provider = $seam } } | Should -Throw '*tpm-signer-cert-unspecified*'
        { Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Provider = $seam; Thumbprint = ('0' * 40) } } | Should -Throw '*tpm-signer-cert-missing*'
    }
    It 'signs a client assertion with the first algorithm of the data order the key accepts (RS256 first, S1) and the certificate verifies it; the header names it' {
        @($TpmSettings.algorithms) | Should -Be @('RS256', 'PS256')
        $seam = New-TestKeyProvider
        $signer = Get-Signer tpm
        $info = Get-SignerInfo -Signer $signer -Options @{ Create = $true; ClientId = $script:TestClientId; Provider = $seam }
        $info.Algorithm | Should -BeExactly 'RS256'
        $audience = Get-AssertionAudience $script:TestTenantId
        $jwt = New-Assertion -Signer $signer -SignerInfo $info -ClientId $script:TestClientId -Audience $audience
        $check = Test-ClientAssertion -Jwt $jwt -Certificate $info.Certificate -ClientId $script:TestClientId -Audience $audience
        $check.Valid | Should -BeTrue -Because ($check.Reasons -join '; ')
        $check.Header.alg | Should -BeExactly 'RS256'
        # The same key found again by thumbprint (a later run) carries the same algorithm.
        $again = Get-SignerInfo -Signer $signer -Options @{ Thumbprint = $info.Thumbprint; Provider = $seam }
        $again.Thumbprint | Should -Be $info.Thumbprint
        $again.Algorithm | Should -Be 'RS256'
    }
    It 'design 18.3 twin: a key that refuses RSA-PSS (as the operator''s TPM did) falls to RS256 under the software order, and one refusing PKCS#1 falls to PS256 under the TPM order; a key refusing both refuses by name' {
        $inner = [System.Security.Cryptography.RSA]::Create(2048)
        $noPss = [RefusingRsa]::new($inner, [System.Security.Cryptography.RSASignaturePaddingMode]::Pss)
        Select-SignerAlgorithm -Key $noPss -Order @((Get-SignerSettings).software.algorithms) | Should -BeExactly 'RS256'
        $noPkcs1 = [RefusingRsa]::new($inner, [System.Security.Cryptography.RSASignaturePaddingMode]::Pkcs1)
        Select-SignerAlgorithm -Key $noPkcs1 -Order @($TpmSettings.algorithms) | Should -BeExactly 'PS256'
        Select-SignerAlgorithm -Key $inner -Order @('PS256') | Should -BeExactly 'PS256'
        { Select-SignerAlgorithm -Key $noPss -Order @('PS256') } | Should -Throw '*signer-no-algorithm*'
        { Select-SignerAlgorithm -Key $inner -Order @('ES256') } | Should -Throw '*assertion-algorithm*'
    }
    It 'the software signer carries its algorithm too (PS256 first in its data order) and its assertion header names it' {
        $pair = New-TestSignerPair
        $pair.Info.Algorithm | Should -BeExactly 'PS256'
        $jwt = New-Assertion -Signer $pair.Signer -SignerInfo $pair.Info -ClientId $script:TestClientId -Audience (Get-AssertionAudience $script:TestTenantId)
        (ConvertFrom-Jwt -Jwt $jwt).Header.alg | Should -BeExactly 'PS256'
    }
    It 'the software signer signs as before: for the same input, header and claims are byte for byte what main''s New-ClientAssertion wrote (PS256, the same key order)' {
        $pair = New-TestSignerPair
        $audience = Get-AssertionAudience $script:TestTenantId
        $now = [datetime]::new(2026, 12, 24, 12, 0, 0, [DateTimeKind]::Utc)
        $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($pair.Info.Certificate)
        $sign = { param([byte[]] $Bytes) $key.SignData($Bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss) }.GetNewClosure()
        # what the software signer passes today: its info's algorithm
        $jwt = New-ClientAssertion -Certificate $pair.Info.Certificate -ClientId $script:TestClientId -Audience $audience -SignBytes $sign -Now $now -Algorithm ([string] $pair.Info.Algorithm)
        $parts = $jwt.Split('.')
        $header = [Text.Encoding]::UTF8.GetString((ConvertFrom-Base64Url $parts[0]))
        $claims = [Text.Encoding]::UTF8.GetString((ConvertFrom-Base64Url $parts[1]))
        # main at 07d8862 (lib/identity/Assertion.ps1): header alg, typ, x5t#S256; claims aud, exp, iss, jti, nbf, iat, sub; compact JSON.
        $x5t = ConvertTo-Base64Url ($pair.Info.Certificate.GetCertHash([System.Security.Cryptography.HashAlgorithmName]::SHA256))
        $iat = 1798113600
        $header | Should -BeExactly ('{"alg":"PS256","typ":"JWT","x5t#S256":"' + $x5t + '"}')
        ($claims -replace '"jti":"[0-9a-f-]{36}"', '"jti":"J"') | Should -BeExactly ('{"aud":"' + $audience + '","exp":' + ($iat + 300) + ',"iss":"' + $script:TestClientId + '","jti":"J","nbf":' + $iat + ',"iat":' + $iat + ',"sub":"' + $script:TestClientId + '"}')
        # without -Algorithm (any caller written before the parameter existed) the header is the same
        $plain = New-ClientAssertion -Certificate $pair.Info.Certificate -ClientId $script:TestClientId -Audience $audience -SignBytes $sign -Now $now
        [Text.Encoding]::UTF8.GetString((ConvertFrom-Base64Url $plain.Split('.')[0])) | Should -BeExactly $header
        # and the signer's own assertion verifies as PS256 with PSS bytes
        $own = New-Assertion -Signer $pair.Signer -SignerInfo $pair.Info -ClientId $script:TestClientId -Audience $audience
        (Test-ClientAssertion -Jwt $own -Certificate $pair.Info.Certificate -ClientId $script:TestClientId -Audience $audience).Valid | Should -BeTrue
        (ConvertFrom-Jwt -Jwt $own).Header.alg | Should -BeExactly 'PS256'
    }
    It '[J3-3] a provider seam outside the Pester harness is refused by name (end-to-end, child process)' {
        $entry = Join-Path (Get-RepoRoot) 'signers' 'Signer.ps1'
        $script = ". '$entry'; `$seam = [pscustomobject]@{}; `$seam | Add-Member -MemberType ScriptMethod -Name IsAvailable -Value { `$true }; try { Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Create = `$true; Provider = `$seam } | Out-Null; 'SELECTED' } catch { 'REFUSED: ' + `$_.Exception.Message }"
        $out = & pwsh -NoProfile -NonInteractive -Command $script 2>&1 | Out-String
        $out | Should -Match 'REFUSED: refused: tpm-signer-seam-outside-tests'
        $out | Should -Not -Match 'SELECTED'
    }
    It 'the TPM signer left data/live-seam.json known_unbuilt, carries no placeholder marker, and its header says what is proven and what is not' {
        $seam = Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'data' 'live-seam.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 8
        @($seam.known_unbuilt | Where-Object { $_.path -eq 'signers/tpm.ps1' }).Count | Should -Be 0
        $raw = Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'signers' 'tpm.ps1') -Raw
        @($seam.markers | Where-Object { $raw -match ('(?i)' + [regex]::Escape($_)) }).Count | Should -Be 0
        $raw | Should -Match '(?m)^# PROVEN: signing with RS256'
        $raw | Should -Match "(?m)^# NOT PROVEN: that the key can't be exported"
        [string] $seam.comment | Should -Match "NOT PROVEN is that the key can't be exported"
    }
    It 'the TPM certificate lives 360 days and the software one 30, both from data; a new TPM key is asked for with that lifetime' {
        [int] $TpmSettings.certificate_lifetime_days | Should -Be 360
        [int] (Get-SignerSettings).software.certificate_lifetime_days | Should -Be 30
        $seam = New-TestKeyProvider
        $info = Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Create = $true; Provider = $seam }
        $asked = ([datetime] $seam.CreateParameters.NotAfter - [datetime] $seam.CreateParameters.NotBefore)
        $asked.TotalDays | Should -BeGreaterThan 360
        $asked.TotalDays | Should -BeLessThan 360.01
        # Entra takes at most one year from the start (Learn: graph/api/resources/keycredential)
        $info.Certificate.NotAfter | Should -BeLessThan $info.Certificate.NotBefore.AddYears(1)
    }
    It 'twin: no TPM says how to choose the software signer where the profile allows it, and makes no software key' {
        $seam = New-TestKeyProvider -Unavailable
        $e = { Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Create = $true; Provider = $seam } } | Should -Throw -PassThru
        $e.Exception.Message | Should -Match '"signer": "software"'
        $e.Exception.Message | Should -Match 'Where the profile allows the software signer'
        $seam.Certificate | Should -BeNullOrEmpty
    }
}

Describe 'the TPM signer finds the key an app already carries, and leaves no key it refused (unit, twins)' {
    It 'AnyOf opens the one that is on this machine and makes nothing; twin: none of them refuses by name' {
        $seam = New-TestKeyProvider
        $made = Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Create = $true; Provider = $seam }
        $seam.Calls.Clear()
        (Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ AnyOf = @('52ED9B5038A47B9E2E2190715CC238359D4F8F73', $made.Thumbprint); Provider = $seam }).Thumbprint | Should -Be $made.Thumbprint
        $seam.Calls | Should -Not -Contain 'Create'
        { Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ AnyOf = @('52ED9B5038A47B9E2E2190715CC238359D4F8F73'); Provider = $seam } } | Should -Throw '*tpm-signer-cert-missing*'
    }
    It 'a created key that fails its checks is removed; an opened one never is' {
        $seam = New-TestKeyProvider
        $good = Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Create = $true; Provider = $seam }
        $public = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($good.Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert))
        $seam | Add-Member -MemberType ScriptMethod -Name Create -Value { param([hashtable] $Parameters) $null = $Parameters; return $this.Certificate } -Force
        $seam.Certificate = $public; $seam.Calls.Clear()
        { Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Thumbprint = $public.Thumbprint; Provider = $seam } } | Should -Throw '*tpm-signer-no-private-key*'
        @($seam.Calls | Where-Object { $_ -like 'Remove*' }).Count | Should -Be 0
        { Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ Create = $true; Provider = $seam } } | Should -Throw '*tpm-signer-no-private-key*'
        $seam.Calls | Should -Contain "Remove $($public.Thumbprint)"
    }
}

Describe 'S2''s export attempts (Windows only): each works on an exportable key, so a refusal means the key refused' -Skip:(-not $IsWindows) {
    BeforeAll { . (Join-Path (Get-RepoRoot) 's2-spike' 'KeyExport.ps1') }
    It 'the exportable control key comes out by every attempt' {
        $c = New-ExportableControlCertificate -KeyLength 2048
        try { $rows = @(Get-KeyExportAttempts -Certificate $c) } finally { $c.Dispose() }
        $rows.Count | Should -Be 3
        @($rows | Where-Object { -not $_.exported } | ForEach-Object { "$($_.name): $($_.error)" }) | Should -Be @()
    }
    It 'twin: a non-exportable software key is refused by every attempt' {
        $info = Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'store'; Create = $true; LifetimeDays = 1 }
        try { @(Get-KeyExportAttempts -Certificate $info.Certificate | Where-Object { $_.exported } | ForEach-Object { $_.name }) | Should -Be @() }
        finally { Get-ChildItem Cert:\CurrentUser\My | Where-Object Thumbprint -eq $info.Thumbprint | Remove-Item -Force }
    }
}

Describe 'the TPM signer on the live Platform Crypto Provider (Windows only; either outcome asserted)' -Skip:(-not $IsWindows) {
    It 'with a TPM key storage provider: a non-exportable key is created, asserted, signs, verifies and is removed; without one: refuses by name' {
        $signer = Get-Signer tpm
        $provider = New-PlatformKeyProvider -Settings $TpmSettings
        if (-not $provider.IsAvailable()) {
            $e = { Get-SignerInfo -Signer $signer -Options @{ Create = $true; ClientId = $script:TestClientId; LifetimeDays = 1 } } | Should -Throw -PassThru
            $e.Exception.Message | Should -Match 'tpm-signer-unavailable'
            Write-Host 'skipped: no TPM (no Platform Crypto Provider on this host: the unavailable refusal is what ran; the create path runs on the operator PC through S2)'
            return
        }
        $info = Get-SignerInfo -Signer $signer -Options @{ Create = $true; ClientId = $script:TestClientId; LifetimeDays = 1 }
        try {
            $info.Exportable | Should -BeFalse
            $info.KeySource | Should -Be 'platform'
            $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($info.Certificate)
            $key | Should -BeOfType [System.Security.Cryptography.RSACng]
            $key.Key.ExportPolicy | Should -Be ([System.Security.Cryptography.CngExportPolicies]::None)
            $key.Key.Provider.Provider | Should -Be $TpmSettings.provider
            { $info.Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx) } | Should -Throw
            $audience = Get-AssertionAudience $script:TestTenantId
            $jwt = New-Assertion -Signer $signer -SignerInfo $info -ClientId $script:TestClientId -Audience $audience
            (Test-ClientAssertion -Jwt $jwt -Certificate $info.Certificate -ClientId $script:TestClientId -Audience $audience).Valid | Should -BeTrue
        }
        finally { $provider.Remove($info.Certificate) }
    }
}

Describe '[X1] signer selection reads allowed_signers in data/profiles.json and nothing else (unit, twins)' {
    It 'personal-research may use <name>' -ForEach @(@{ name = 'software' }, @{ name = 'tpm' }) {
        (Select-Signer -ProfileName 'personal-research' -Name $name).Name | Should -Be $name
    }
    It 'customer-enclave stays closed: its own signer (tpm) is refused by name as profile-blocked, with the reason from data' {
        $reason = [string] (Get-Content -LiteralPath $ProfilesPath -Raw | ConvertFrom-Json).profiles.'customer-enclave'.blocked_reason
        $reason | Should -Match 'location fence'
        $e = { Select-Signer -ProfileName 'customer-enclave' -Name 'tpm' } | Should -Throw -PassThru
        $e.Exception.Message | Should -BeLike "refused: profile-blocked: profile 'customer-enclave'*"
        $e.Exception.Message | Should -Match ([regex]::Escape($reason))
    }
    It 'twin: the same row without blocked_reason would hand out the TPM signer (so the reason is what keeps the profile closed)' {
        $d = Get-Content -LiteralPath $ProfilesPath -Raw | ConvertFrom-Json
        $d.profiles.'customer-enclave'.PSObject.Properties.Remove('blocked_reason')
        $p = Join-Path $TestDrive 'profiles-open.json'
        $d | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $p
        (Select-Signer -ProfileName 'customer-enclave' -Name 'tpm' -ProfilesPath $p).Name | Should -Be 'tpm'
        # and an empty reason is no reason
        $d.profiles.'customer-enclave' | Add-Member -NotePropertyName blocked_reason -NotePropertyValue '  '
        $d | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $p
        (Select-Signer -ProfileName 'customer-enclave' -Name 'tpm' -ProfilesPath $p).Name | Should -Be 'tpm'
    }
    It 'personal-research carries no blocked_reason and takes both signers; a blocked_reason there would close it too' {
        $d = Get-Content -LiteralPath $ProfilesPath -Raw | ConvertFrom-Json
        $d.profiles.'personal-research'.PSObject.Properties['blocked_reason'] | Should -BeNullOrEmpty
        foreach ($n in 'software', 'tpm') { (Select-Signer -ProfileName 'personal-research' -Name $n).Name | Should -Be $n }
        $d.profiles.'personal-research' | Add-Member -NotePropertyName blocked_reason -NotePropertyValue 'closed for the test'
        $p = Join-Path $TestDrive 'profiles-closed.json'
        $d | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $p
        { Select-Signer -ProfileName 'personal-research' -Name 'software' -ProfilesPath $p } | Should -Throw '*profile-blocked*closed for the test*'
    }
    It 'signers/Signer.ps1 is the only code that names blocked_reason' {
        $root = Get-RepoRoot
        $readers = @(Get-ChildItem -Path (Join-Path $root 'lib'), (Join-Path $root 'signers'), (Join-Path $root 'ops') -Recurse -Filter '*.ps1' | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match 'blocked_reason' } | ForEach-Object { $_.FullName.Substring($root.Length + 1).Replace('\', '/') })
        $readers | Should -Be @('signers/Signer.ps1')
        foreach ($f in 'stamp.ps1', 'cycle.ps1', 'ui.ps1') { (Get-Content -LiteralPath (Join-Path $root $f) -Raw) | Should -Not -Match 'blocked_reason' }
    }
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
