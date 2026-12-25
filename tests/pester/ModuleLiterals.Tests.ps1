# Settings belong in data. A fixed value in a .tf file is either on the list in data/module-literals.json, with the reason
# why it may stay there, or it fails here.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')

    function Get-TfFiles {
        # Every .tf file the build uses, by looking and not by name: a new file is read from its first day.
        param([Parameter(Mandatory)][string] $Root)
        return @(Get-ChildItem -LiteralPath $Root -Filter '*.tf' -File) + @(Get-ChildItem -LiteralPath (Join-Path $Root 'modules') -Filter '*.tf' -File -Recurse)
    }
    function Get-ModuleLiterals {
        # Every attribute whose whole value is fixed (a text without a reference, a number, true, false, null, an empty or
        # fixed list), as "file | block | attribute | value". Outputs, descriptions and module sources hold no setting.
        param([Parameter(Mandatory)][string] $Root)
        $pattern = '^\s*"?([\w-]+)"?\s*=\s*("(?:[^"$]|\$(?!\{))*"|true|false|null|-?\d+(?:\.\d+)?|\[\s*\]|\{\s*\}|\[(?:\s*(?:"[^"$]*"|\d+)\s*,?)+\])\s*(?:#.*)?$'
        $files = @(Get-TfFiles -Root $Root | Where-Object { $_.Name -ne 'outputs.tf' })
        foreach ($file in $files) {
            $name = [System.IO.Path]::GetRelativePath($Root, $file.FullName).Replace('\', '/')
            $block = ''
            foreach ($line in Get-Content -LiteralPath $file.FullName) {
                if ($line -match '^\w') { $block = ($line -split '\{')[0].Trim().Replace('"', '') }
                if ($block -match '^terraform' -or $line -notmatch $pattern) { continue }
                if ($Matches[1] -in 'description', 'error_message', 'source') { continue }
                "$name | $block | $($Matches[1]) | $($Matches[2])"
            }
        }
    }
    function New-ModuleCopy {
        # The .tf files of this repo in a folder of their own, with one line changed.
        param([string] $File, [string] $Old, [string] $New)
        $copy = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        foreach ($f in Get-TfFiles -Root $RepoRoot) {
            $to = Join-Path $copy ([System.IO.Path]::GetRelativePath($RepoRoot, $f.FullName))
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to) | Out-Null
            Copy-Item -LiteralPath $f.FullName -Destination $to
        }
        $path = Join-Path $copy $File
        $text = Get-Content -LiteralPath $path -Raw
        $text.Contains($Old) | Should -BeTrue
        Set-Content -LiteralPath $path -Value $text.Replace($Old, $New) -NoNewline
        return $copy
    }
    $script:Listed = @((Get-Content -LiteralPath (Join-Path $RepoRoot 'data' 'module-literals.json') -Raw | ConvertFrom-Json -AsHashtable).allowed)
    $script:Allowed = @($Listed | ForEach-Object { $_.literals })
}

Describe 'fixed values in the modules' {
    It 'every one is on the list, and the list holds nothing that is gone' {
        $found = @(Get-ModuleLiterals -Root $RepoRoot)
        $found.Count | Should -BeGreaterThan 60
        @($found | Where-Object { $_ -cnotin $Allowed }) | Should -BeNullOrEmpty
        @($Allowed | Where-Object { $_ -cnotin $found }) | Should -BeNullOrEmpty
        @($Allowed | Select-Object -Unique).Count | Should -Be $Allowed.Count
    }
    It 'every group on the list says why' {
        foreach ($g in $Listed) { ([string] $g.why).Length | Should -BeGreaterThan 20 }
    }
    It 'a setting written into the module again is found: <new>' -ForEach @(
        @{ file = 'modules/avd/main.tf'; old = 'local.built.vm.secure_boot'; new = 'false' }
        @{ file = 'modules/avd/main.tf'; old = 'local.built.logs.retention_days'; new = '7' }
        @{ file = 'modules/avd/main.tf'; old = 'local.built.network.address_space'; new = '["192.0.2.0/24"]' }
        @{ file = 'modules/ca/variables.tf'; old = 'default     = "stamp"'; new = 'default     = "other"' }
    ) {
        $copy = New-ModuleCopy -File $file -Old $old -New $new
        @(Get-ModuleLiterals -Root $copy | Where-Object { $_ -cnotin $Allowed }).Count | Should -Be 1
    }
    It 'a fixed value in a new .tf file is found: <file>' -ForEach @(@{ file = 'extra.tf' }, @{ file = 'modules/avd/extra.tf' }, @{ file = 'modules/new/main.tf' }) {
        $copy = New-ModuleCopy -File 'main.tf' -Old 'module "avd"' -New 'module "avd"'
        $path = Join-Path $copy $file
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
        Set-Content -LiteralPath $path -Value "resource `"azurerm_storage_account`" `"x`" {`n  shared_access_key_enabled = true`n}"
        @(Get-ModuleLiterals -Root $copy | Where-Object { $_ -cnotin $Allowed }) | Should -Be @("$file | resource azurerm_storage_account x | shared_access_key_enabled | true")
    }
}
