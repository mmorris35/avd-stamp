# J4 check 10: the CA and strength modules apply as their own stage at parallelism 1 (unit on the argument list, then
# end-to-end: the fake Terraform records what the wrapper passed).
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1') }

Describe 'Get-TerraformApplyStages (unit)' {
    It 'returns the ca stage first with -parallelism=1 and both module targets, from data, then the full apply' {
        $stages = @(Get-TerraformApplyStages)
        $stages.Count | Should -Be 2
        $stages[0].name | Should -Be 'ca'
        $stages[0].arguments | Should -Contain '-parallelism=1'
        $stages[0].arguments | Should -Contain '-target=module.ca'
        $stages[0].arguments | Should -Contain '-target=module.authstrength'
        $stages[0].arguments[0] | Should -Be 'apply'
        $stages[1].name | Should -Be 'all'
        @($stages[1].arguments | Where-Object { $_ -like '-parallelism=*' -or $_ -like '-target=*' }).Count | Should -Be 0
    }
    It 'reads the parallelism and targets from data/ca-templates.json, not from code' {
        $apply = (Get-StampData 'ca-templates').apply
        [int] $apply.parallelism | Should -Be 1
        @($apply.targets) | Should -Be @('module.authstrength', 'module.ca')
        $apply.reason | Should -Match 'rate limit'
    }
}

Describe 'stamp apply passes the staged argument lists (end-to-end on the fakes)' {
    It 'the fake Terraform records the ca stage with -parallelism=1 before the full apply' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb 'plan' -Values $w.values).exit | Should -Be 0
        $r = Invoke-Stamp -Verb 'apply' -Values $w.values -Typed @($Typed.domain, $Typed.tenant)
        $r.exit | Should -Be 0
        $calls = @((Read-FakeState).calls)
        $ca = @($calls | Where-Object { $_ -like 'terraform ca:*' })
        $all = @($calls | Where-Object { $_ -like 'terraform all:*' })
        $ca.Count | Should -Be 1
        $all.Count | Should -Be 1
        $ca[0] | Should -Match '-parallelism=1'
        $ca[0] | Should -Match '-target=module\.ca'
        $ca[0] | Should -Match '-target=module\.authstrength'
        [array]::IndexOf($calls, $ca[0]) | Should -BeLessThan ([array]::IndexOf($calls, $all[0]))
    }
}
