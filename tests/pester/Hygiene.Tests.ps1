# Check 9 (part) and the fleet's PowerShell gotchas: one-item arrays unroll, and @($null).Count is 1.
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1') }

Describe 'PowerShell array gotchas the wrapper guards against' {
    BeforeEach { $script:w = New-TestWorld; $script:c = New-FakeClients }
    It 'Remove-LeftoverStampRules returns a real array for zero, one and two removals' {
        $recDir = Join-Path $w.state 'firewall'
        New-Item -ItemType Directory -Path $recDir -Force | Out-Null
        function Add-Leftover([string] $run, [string] $ip) {
            @{ run_id = $run; account = 'ststampexample'; ip = $ip; preexisting = $false } | ConvertTo-Json | Set-Content (Join-Path $recDir "$run.json")
        }
        @(Remove-LeftoverStampRules -Storage $c.storage -Account ststampexample -StateDir $w.state).Count | Should -Be 0
        Add-Leftover 'a00000000000' '198.51.100.7'
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @(@{ value = '198.51.100.7'; action = 'Allow' }) }
        $one = @(Remove-LeftoverStampRules -Storage $c.storage -Account ststampexample -StateDir $w.state)
        $one.Count | Should -Be 1
        Add-Leftover 'b00000000000' '198.51.100.7'; Add-Leftover 'c00000000000' '198.51.100.8'
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @(@{ value = '198.51.100.7'; action = 'Allow' }, @{ value = '198.51.100.8'; action = 'Allow' }) }
        @(Remove-LeftoverStampRules -Storage $c.storage -Account ststampexample -StateDir $w.state).Count | Should -Be 2
    }
    It 'a fake storage with exactly one rule lists one rule, not a bare object' {
        Edit-FakeState { param($s) $s.storage.ststampexample.rules = @(@{ value = '198.51.100.9'; action = 'Allow' }) }
        @($c.storage.ListIpRules('ststampexample')).Count | Should -Be 1
    }
    It '@($null).Count is 1, so verify-clean filters nulls out of the object list' {
        @($null).Count | Should -Be 1
        Edit-FakeState { param($s) $s.stamp_objects = @() }
        @($c.graph.ListStampObjects()).Count | Should -Be 0
    }
    It 'a one-line log unrolls to a bare string (the gotcha), so every caller wraps the call in @()' {
        Start-StampLogCapture
        Write-StampLog 'one'
        (Get-StampLogLines) -is [string] | Should -BeTrue
        @(Get-StampLogLines).Count | Should -Be 1
        Write-StampLog 'two'
        @(Get-StampLogLines).Count | Should -Be 2
        $callers = (Get-ChildItem (Join-Path $RepoRoot 'lib'), $StampScript -Recurse -Filter '*.ps1' | Get-Content) -match 'Remove-LeftoverStampRules|Get-StampLogLines' -notmatch '^\s*function|^\s*#'
        foreach ($line in $callers) { $line | Should -Match '@\((Remove-LeftoverStampRules|Get-StampLogLines)' }
    }
}

Describe 'no tenant values or secrets in the tree' {
    It 'data/ and tests/ use documentation ranges and example names only' {
        $text = (Get-ChildItem (Join-Path $RepoRoot 'data'), (Join-Path $RepoRoot 'tests' 'pester') -Recurse -File | Get-Content -Raw) -join "`n"
        $text | Should -Not -Match '(?i)bearer [a-z0-9]'
        $text | Should -Not -Match 'BEGIN [A-Z ]*PRIVATE KEY'
        # Line by line, so the two exceptions stay narrow: the all-zeros bind-any address is allowed ONLY on the bind-refusal
        # list line of AssertionEndpoint.Tests.ps1, where it is a refused bind address, and a public egress service's own
        # address ONLY as the host of that service's url in data/live-clients.json. Anywhere else they fail.
        foreach ($file in Get-ChildItem (Join-Path $RepoRoot 'data'), (Join-Path $RepoRoot 'tests' 'pester') -Recurse -File) {
            $n = 0
            foreach ($line in Get-Content -LiteralPath $file.FullName) {
                $n++
                foreach ($ip in ([regex]::Matches($line, '\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b') | ForEach-Object Value)) {
                    $anyAddr = (@('0') * 4) -join '.'   # built, not written, so this file passes its own scan
                    $bindRefusal = ($ip -eq $anyAddr) -and ($file.Name -ceq 'AssertionEndpoint.Tests.ps1') -and ($line -match '^\s*foreach \(\$addr in ')
                    $egressHost = ($file.Name -ceq 'live-clients.json') -and ($line -match '"owner": "[^"]+", "url": "https://([0-9.]+)/') -and ($ip -eq $Matches[1])
                    if ($bindRefusal -or $egressHost) { continue }
                    $ip | Should -Match '^(203\.0\.113\.|198\.51\.100\.|192\.0\.2\.|127\.0\.0\.)' -Because "$ip at $($file.Name):$n must be a documentation or loopback address"
                }
            }
        }
    }
    It 'the values file is never committed: .gitignore covers .stamp/ and *.tfvars.json' {
        $gi = Get-Content (Join-Path $RepoRoot '.gitignore') -Raw
        $gi | Should -Match '(?m)^\.stamp/'
        $gi | Should -Match '(?m)^\*\.tfvars\.json'
    }
}

Describe 'J11 check 6: data/** is LF on every OS, and the S2 proof script touches no tenant' {
    It '.gitattributes pins data/** to LF and git resolves the attribute for data/catalog.json' {
        (Get-Content (Join-Path $RepoRoot '.gitattributes') -Raw) | Should -Match '(?m)^data/\*\* text eol=lf'
        $attr = & git -C $RepoRoot check-attr eol -- data/catalog.json
        $attr | Should -Match 'eol: lf$'
    }
    It 'no file under data/ carries a CR byte after checkout (the freshness hash is over the working-tree bytes), on this OS' {
        foreach ($f in Get-ChildItem (Join-Path $RepoRoot 'data') -Recurse -File) {
            ([System.IO.File]::ReadAllBytes($f.FullName) -contains 13) | Should -BeFalse -Because "$($f.Name) must be LF-only"
        }
    }
    It 's2-spike/Test-S2TpmKey.ps1 parses, dot-sources only the signer, and makes no network or CLI call (read-only to any tenant)' {
        $path = Join-Path $RepoRoot 's2-spike' 'Test-S2TpmKey.ps1'
        $tokens = $null; $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref] $tokens, [ref] $errors)
        @($errors).Count | Should -Be 0
        $raw = Get-Content -LiteralPath $path -Raw
        $raw | Should -Not -Match '(?i)Invoke-WebRequest|Invoke-RestMethod|HttpClient|login\.microsoftonline|graph\.microsoft\.com|\baz\b|Start-Process|New-StampClients|Get-StampSignerPair'
        $raw | Should -Match 'Select-SignerAlgorithm|Test-ClientAssertion'
        $raw | Should -Match "Get-Signer -Name 'tpm'"
    }
}
