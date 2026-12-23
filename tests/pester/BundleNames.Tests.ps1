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
