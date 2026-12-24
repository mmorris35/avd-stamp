# The desktop's agent is set up once per virtual machine (lib/AgentRegistration.ps1, data/avd.json agent.registration). The
# module's part (the run command does not follow a new token; a rebuilt machine runs it again) is in tests/avd.tftest.hcl.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Rules = (Get-StampData 'avd').agent.registration
    $script:Var = "plan tfvar TF_VAR_$($script:Rules.terraform_variable)"
    function Get-CallsSince { param([int] $Index) @((Read-FakeState).calls | Select-Object -Skip $Index) }
    function Get-PlanRecordPath { param($World) (Get-ChildItem -LiteralPath (Join-Path $World.state 'plans') -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc, Name | Select-Object -Last 1).FullName }
    function Get-PlanRecord { param($World) Get-Content -LiteralPath (Get-PlanRecordPath $World) -Raw | ConvertFrom-Json -AsHashtable }
    function New-BuiltWorld {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        return $w
    }
}

Describe 'the agent is set up once per virtual machine' {
    It 'a first build makes the token and runs the setup, in one plan' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $made = @((Get-PlanRecord $w).changes | ForEach-Object { "$($_.address) $($_.action)" })
        $made | Should -Contain "$($Rules.token_address) create"
        $made | Should -Contain "$($Rules.run_command_address) create"
        @((Read-FakeState).calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 1
    }
    It 'while the token is still valid a second plan shows 0 changes, in one plan' {
        $w = New-BuiltWorld
        $n = @((Read-FakeState).calls).Count
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        @((Get-PlanRecord $w).changes).Count | Should -Be 0
        @(Get-CallsSince $n | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 1
    }
    It 'a day later the token has run out: still 0 changes, no new token, no agent run, and apply passes the same value' {
        $w = New-BuiltWorld
        Edit-FakeState { param($s) $s.agent_token_expired = $true }
        $n = @((Read-FakeState).calls).Count
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $p.output | Should -Match ([regex]::Escape($Rules.plan_again_line))
        @((Get-PlanRecord $w).changes).Count | Should -Be 0
        (Get-PlanRecord $w)[$Rules.plan_record_key] | Should -BeFalse
        @(Get-CallsSince $n | Where-Object { $_.StartsWith($Var) }) | Should -Be @("$Var=true", "$Var=false")
        $n = @((Read-FakeState).calls).Count
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $a.exit | Should -Be 0 -Because $a.output
        Get-CallsSince $n | Should -Contain "tfvar TF_VAR_$($Rules.terraform_variable)=false"
        (Get-LatestReadback $w).counts.resources_changed | Should -Be 0
        (Get-LatestReadback $w).counts.changes_not_in_plan | Should -Be 0
    }
    It 'a setup that failed the first time, a day later: the plan keeps the new token and runs the setup' {
        $w = New-BuiltWorld
        Edit-FakeState { param($s) $s.agent_token_expired = $true; $s.tf_state = @($s.tf_state | Where-Object { $_ -ne 'module.avd.azurerm_virtual_machine_run_command.register_session_host' }) }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $made = @((Get-PlanRecord $w).changes | ForEach-Object { "$($_.address) $($_.action)" })
        $made | Should -Be @("$($Rules.run_command_address) create", "$($Rules.token_address) create")
        (Get-PlanRecord $w)[$Rules.plan_record_key] | Should -BeTrue
    }
    It 'a plan record from before this value refuses: plan-stale' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $path = Get-PlanRecordPath $w
        $r = Get-PlanRecord $w; $r.Remove([string] $Rules.plan_record_key); $r | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'plan-stale'
    }
    It 'both addresses in data are resources of the module' {
        $tf = Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'modules' 'avd' 'main.tf') -Raw
        foreach ($a in $Rules.token_address, $Rules.run_command_address) { $p = (([string] $a) -replace '\[0\]$', '') -split '\.'; $tf | Should -Match "(?m)^resource `"$($p[2])`" `"$($p[3])`"" }
    }
}
