# The run bundle's scan and the resources' own names. A plan names every resource it changes by its Terraform address, and
# one address holds the word the scan forbids (live run, 2026-12-23: the plan was refused on module.avd.random_password.admin).
# The scan leaves out only the complete, data-listed lines that name it; anything more on the line is still a hit.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    function Get-Hits {
        param([string[]] $Lines)
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('bundle-names-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        try { [System.IO.File]::WriteAllText((Join-Path $dir 'log.txt'), (($Lines -join "`n") + "`n")); return (Test-RunBundle -Dir $dir) } finally { Remove-Item -LiteralPath $dir -Recurse -Force }
    }
    $script:Named = 'module.avd.random_password.admin'
}

Describe 'the bundle scan and resource names' {
    It 'EVERY resource in modules/, named on every kind of line the stamp logs, passes the scan (the fakes hold only some of them)' {
        $found = @(foreach ($f in @(Get-ChildItem -Path (Join-Path (Get-RepoRoot) 'modules') -Recurse -Filter '*.tf')) {
                $module = $f.Directory.Name -replace '-', '_'
                foreach ($m in [regex]::Matches((Get-Content -LiteralPath $f.FullName -Raw), '(?m)^resource "([a-z0-9_]+)" "([a-z0-9_]+)"')) { "module.$module.$($m.Groups[1].Value).$($m.Groups[2].Value)" }
            })
        $found.Count | Should -BeGreaterThan 20
        $found | Should -Contain $Named
        foreach ($address in $found) {
            foreach ($action in 'create', 'update', 'delete', 'replace') {
                $row = [ordered]@{ stage = 'all'; address = $address; action = $action }
                $line = "[stamp 01:02:03Z] $(@(Get-TerraformChangeLines -Changes @($row))[0])"
                $notInPlan = "[stamp 01:02:03Z] $(([string] (Get-StampData 'terraform').summary.not_in_plan_line).Replace('{address}', $address).Replace('{action}', $action).Replace('{stage}', 'all'))"
                Get-Hits @($line, ($line -replace 'Z\] ', 'Z] plan summary (run 0123456789ab): '), $notInPlan) | Should -Be 0 -Because "$address $action"
            }
        }
    }
    It 'twin: the same name with anything added is still a hit' {
        foreach ($line in "plan (all): $($Named): create result=hunter2", "plan (all): $Named.result: create", "plan (all): $($Named): hunter2", "x plan (all): $($Named): create", "changed but not in the plan: $Named (create, stage all) hunter2", "$Named = hunter2", 'plan (all): module.other.random_password.admin: create') {
            Get-Hits @($line) | Should -BeGreaterThan 0 -Because $line
        }
    }
    It 'twin: an allowed line does not hide the next one' {
        Get-Hits @("plan (all): $($Named): create", 'the password is here', "plan (all): $($Named): create") | Should -Be 1
    }
    It 'end to end: plan and apply name the resource, exit 0 and keep their bundles' {
        $w = New-TestWorld
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $p.output | Should -Match ([regex]::Escape("$($Named): create"))
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $a.exit | Should -Be 0 -Because $a.output
        @(Get-ChildItem -LiteralPath (Join-Path $w.state 'bundles') -Directory).Count | Should -Be 2
    }
}

Describe 'a bundle keeps its safe lines: only the matching text is left out, and the run is still refused' {
    BeforeAll {
        # Built, not written: the tree's own secret scan (Hygiene.Tests) must not match this file.
        $script:Begin = '-----BEGIN PRIV' + 'ATE KEY-----'; $script:End = '-----END PRIV' + 'ATE KEY-----'
        $script:Marker = { param($Name) "(left out of this bundle: $Name)" }
        function Write-TestBundle {
            param([string[]] $Lines, [string] $Json)
            $root = Join-Path ([System.IO.Path]::GetTempPath()) ('bundle-keep-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root | Out-Null
            $rb = $null
            if ($Json) { $rb = Join-Path $root 'readback-x.json'; [System.IO.File]::WriteAllText($rb, $Json) }
            Start-StampLogCapture
            foreach ($l in $Lines) { $null = $script:StampLogSink.Add($l) }
            $reason = $null; $message = $null
            try { $null = Write-RunBundle -StateDir $root -RunId 'eeeeeeeeeeee' -ReadbackPath $rb } catch { $reason = $_.Exception.Reason; $message = $_.Exception.Message }
            $dir = Join-Path $root 'bundles' 'eeeeeeeeeeee'
            $kept = Test-Path -LiteralPath $dir
            $r = [ordered]@{ reason = $reason; message = $message; kept = $kept; log = $(if ($kept) { @((Get-Content -LiteralPath (Join-Path $dir 'log.txt') -Raw).TrimEnd("`n") -split "`n") }); json = $(if ($kept -and $rb) { [System.IO.File]::ReadAllText((Join-Path $dir 'readback-x.json')) }) }
            Remove-Item -LiteralPath $root -Recurse -Force
            return $r
        }
    }
    It 'every forbidden pattern has a name, and no name and no marker matches a pattern' {
        $b = (Get-StampData 'gates').bundle
        @($b.forbidden_names).Count | Should -Be @($b.forbidden_patterns).Count
        foreach ($n in @($b.forbidden_names)) { Get-BundleRuleHit -Text (& $Marker $n) | Should -Be -1 -Because $n }
    }
    It 'Terraform error text that names a secret attribute: that line is left out, the rest of the failed run is kept' {
        $r = Write-TestBundle -Lines @('  terraform: Error: creating Virtual Machine', '  terraform:   180:   admin_password = random_password.admin.result', '  terraform: SkuNotAvailable')
        $r.reason | Should -Be 'bundle-secret'
        $r.log | Should -Be @('  terraform: Error: creating Virtual Machine', (& $Marker 'secret-word'), '  terraform: SkuNotAvailable')
        $r.message | Should -Match 'secret-word 1'
        $r.message | Should -Not -Match 'admin_password'
    }
    It 'each pattern: the text is nowhere in the bundle, and its neighbours are' {
        foreach ($case in @{ name = 'secret-word'; text = 'password: hunter2' }, @{ name = 'auth-header'; text = 'Authorization: Bea' + 'rer hunter2' }, @{ name = 'signed-token'; text = 'eyJhbGciOiJQUzI1NiJ9.hunter2' }, @{ name = 'app-secret'; text = 'client_sec' + 'ret=hunter2' }) {
            $r = Write-TestBundle -Lines @('before', $case.text, 'after')
            $r.log | Should -Be @('before', (& $Marker $case.name), 'after') -Because $case.name
            $r.reason | Should -Be 'bundle-secret'
        }
    }
    It 'a key block is ONE marker from its first line to its last, also inside one log entry, and also with no last line' {
        $block = & $Marker 'key-or-certificate'
        (Write-TestBundle -Lines @('before', $Begin, 'MIIhunter2', 'hunter3', $End, 'after')).log | Should -Be @('before', $block, 'after')
        (Write-TestBundle -Lines @('before', "x $Begin`r`nMIIhunter2`r`n$End y", 'after')).log | Should -Be @('before', $block, 'after')
        (Write-TestBundle -Lines @('before', "$Begin MIIhunter2 $End", 'after')).log | Should -Be @('before', $block, 'after')
        (Write-TestBundle -Lines @('before', $Begin, 'MIIhunter2', 'after')).log | Should -Be @('before', $block)
        # Another rule matches first on the line that opens the block: the block is still left out.
        (Write-TestBundle -Lines @('before', "password $Begin", 'MIIhunter2', $End, 'after')).log | Should -Be @('before', (& $Marker 'secret-word'), 'after')
    }
    It 'the read-back: a matching value is replaced, it is still JSON, and the rest is as it was' {
        $r = Write-TestBundle -Lines @('x') -Json '{"a": "the \"password\" is hunter2", "b": ["ok", "client_secret=1"], "n": 3}'
        $r.json | Should -Be ('{"a": "' + (& $Marker 'secret-word') + '", "b": ["ok", "' + (& $Marker 'app-secret') + '"], "n": 3}')
        ($r.json | ConvertFrom-Json).n | Should -Be 3
        $r.message | Should -Match '^refused: 2 place\(s\)'
    }
    It 'twin: a property NAME that matches is not repaired: the bundle is deleted and the run refused' {
        $r = Write-TestBundle -Lines @('x') -Json '{"password": "hunter2"}'
        $r.reason | Should -Be 'bundle-secret'
        $r.kept | Should -BeFalse
    }
    It 'nothing matches: no refusal, and both files are byte for byte what they were' {
        $json = "{`r`n  `"a`": `"2026-12-23T01:02:03.0000000Z`"`r`n}"
        $r = Write-TestBundle -Lines @('one', 'two') -Json $json
        $r.reason | Should -BeNullOrEmpty
        $r.log | Should -Be @('one', 'two')
        $r.json | Should -BeExactly $json
    }
}
