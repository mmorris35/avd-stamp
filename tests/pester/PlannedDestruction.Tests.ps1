# stamp apply and what it may delete or replace (lib/TerraformArgs.ps1 Assert-DestructionPlanned, data/terraform.json summary):
# listed and it is the desktop: its own typed phrase first; not listed: refused before that stage. End-to-end on the fakes.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Vm = 'module.avd.azurerm_windows_virtual_machine.session_host'
    $script:Phrases = (Get-StampData 'confirmations').phrases
    function Get-CallsSince { param([int] $Index) @((Read-FakeState).calls | Select-Object -Skip $Index) }
}

Describe 'a delete or replace happens only when the plan on record lists it' {
    BeforeEach {
        $script:w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
    }
    It 'a desktop that would be replaced after the plan was made: refused by name before the stage, and a new plan shows it' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.tf_replace = @('module.avd.azurerm_windows_virtual_machine.session_host') }
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $a.exit | Should -Be 2 -Because $a.output
        (Get-LatestReadback $w).refusal | Should -Be 'plan-changed'
        $a.output | Should -Match ([regex]::Escape("this would now replace $Vm"))
        $a.output | Should -Match "Nothing of the step 'all' was done"
        @((Read-FakeState).tf_replace).Count | Should -Be 1 -Because 'the stage did not run'
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.output | Should -Match ([regex]::Escape("$Vm`: replace"))
    }
    It 'a listed replace of the desktop asks for its own phrase first, then the usual word; then it goes on' {
        Edit-FakeState { param($s) $s.tf_replace = @('module.avd.azurerm_windows_virtual_machine.session_host') }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Get-Content -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $w.state 'plans') -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc, Name | Select-Object -Last 1).FullName -Raw | ConvertFrom-Json).desktop_lost | Should -BeTrue
        $n = @((Read-FakeState).calls).Count
        $no = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $no.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-phrase-mismatch' -Because 'yes alone is not enough for a plan that replaces the desktop'
        $no.output | Should -Match 'Everything saved on the desktop is lost'
        @(Get-CallsSince $n | Where-Object { $_ -like 'apply:*' }).Count | Should -Be 0
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed @([string] $Phrases.replace_desktop, $Typed.apply)
        $a.exit | Should -Be 0 -Because $a.output
        @((Read-FakeState).tf_replace).Count | Should -Be 0
    }
    It 'a plan that touches nothing of the desktop asks for no extra phrase, also with another item replaced' {
        Edit-FakeState { param($s) $s.tf_replace = @('module.avd.azurerm_virtual_machine_extension.entra_join[0]') }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $a.exit | Should -Be 0 -Because $a.output
        $a.output | Should -Not -Match 'Everything saved on the desktop is lost'
    }
    It 'both desktop addresses in data are resources of the module' {
        $tf = Get-Content -LiteralPath (Join-Path $RepoRoot 'modules' 'avd' 'main.tf') -Raw
        foreach ($a in @((Get-StampData 'terraform').summary.desktop_addresses)) { $p = ([string] $a) -split '\.'; $tf | Should -Match "(?m)^resource `"$($p[2])`" `"$($p[3])`"" }
    }
}
