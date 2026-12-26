# The Azure CLI start on every OS (L1 blocker 2026-12-22: J9 refused Windows outright, but the operator's machine is
# Windows). On Windows the CLI's own python entry point is started with an argument list, never az.cmd (cmd.exe would
# re-parse the arguments). These tests run the real resolution code against a laid-out CLI2 folder, on any OS.
BeforeAll {
    $repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    . (Join-Path $repo 'lib' 'Common.ps1')
    . (Join-Path $repo 'lib' 'clients' 'Http.ps1')   # Get-LiveClientRules
    . (Join-Path $repo 'lib' 'clients' 'AzCli.ps1')
    function New-Cli2 {
        # The MSI layout: CLI2\wbin\az.cmd and CLI2\python.exe; az.cmd's body as the installer writes it.
        param([string] $CmdBody, [switch] $NoPython)
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ("cli2-" + [guid]::NewGuid().ToString('N'))
        $wbin = Join-Path $root 'wbin'
        New-Item -ItemType Directory -Path $wbin -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $wbin 'az.cmd') -Value $CmdBody -NoNewline
        if (-not $NoPython) { Set-Content -LiteralPath (Join-Path $root 'python.exe') -Value 'stub' }
        return [pscustomobject]@{ root = $root; cmd = (Join-Path $wbin 'az.cmd'); python = [System.IO.Path]::GetFullPath((Join-Path $root 'python.exe')) }
    }
    $script:RealBody = "::`r`n@IF EXIST `"%~dp0\..\python.exe`" (`r`n  SET AZ_INSTALLER=MSI`r`n  `"%~dp0\..\python.exe`" -IBm azure.cli %*`r`n) ELSE (`r`n  echo Failed to load python executable.`r`n  exit /b 1`r`n)`r`n"
}

Describe 'Resolve-AzCliStart' {
    It 'Windows: starts the CLI''s python with -IBm azure.cli, resolved from az.cmd''s own folder, never az.cmd' {
        $c = New-Cli2 -CmdBody $RealBody
        $s = Resolve-AzCliStart -AzCmdPath $c.cmd -OnWindows $true
        $s.file | Should -Be $c.python
        @($s.prefix) | Should -Be @('-IBm', 'azure.cli')
        $s.env['AZ_INSTALLER'] | Should -Be 'MSI'
        $s.file | Should -Not -Match '\.cmd$'
    }
    It 'Linux and macOS: starts az directly with no prefix' {
        $s = Resolve-AzCliStart -OnWindows $false
        $s.file | Should -Be 'az'
        @($s.prefix).Count | Should -Be 0
    }
    It 'twin: an az.cmd that does not start ..\python.exe -IBm azure.cli refuses by name (no guessing)' {
        $c = New-Cli2 -CmdBody "@echo off`r`npython -m azure.cli %*`r`n"
        ({ Resolve-AzCliStart -AzCmdPath $c.cmd -OnWindows $true } | Should -Throw -PassThru).Exception.Reason | Should -Be 'az-cli-layout'
    }
    It 'twin: a missing python.exe next to az.cmd refuses by name' {
        $c = New-Cli2 -CmdBody $RealBody -NoPython
        ({ Resolve-AzCliStart -AzCmdPath $c.cmd -OnWindows $true } | Should -Throw -PassThru).Exception.Reason | Should -Be 'az-cli-layout'
    }
    It 'twin: no Windows refusal is left in the CLI helpers (re-adding one fails this)' {
        $text = Get-Content -LiteralPath (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib' 'clients' 'AzCli.ps1') -Raw
        $text | Should -Not -Match 'az-cli-platform'
        $text | Should -Not -Match 'if \(\$IsWindows\) \{ throw'
    }
}

Describe 'New-AzProcessStartInfo: every az process carries the data environment' {
    BeforeEach { $script:SavedFolder = $env:AZURE_CONFIG_DIR }
    AfterEach { $env:AZURE_CONFIG_DIR = $SavedFolder }
    It 'the browser sign-in setting is on every call, beside what az.cmd sets, with the arguments as a list' {
        foreach ($call in @('login', '--tenant', 'x y'), @('account', 'show'), @('account', 'get-access-token', '--resource-type', 'ms-graph')) {
            $start = [pscustomobject]@{ file = 'python-for-test'; prefix = @('-IBm', 'azure.cli'); env = @{ AZ_INSTALLER = 'MSI' } }
            $psi = New-AzProcessStartInfo -Start $start -Arguments $call
            $psi.Environment['AZURE_CORE_ENABLE_BROKER_ON_WINDOWS'] | Should -Be 'false' -Because ($call -join ' ')
            $psi.Environment['AZURE_CORE_COLLECT_TELEMETRY'] | Should -Be 'false' -Because 'C5: the CLI''s usage data is off for every az call the stamp makes'
            $psi.Environment['AZ_INSTALLER'] | Should -Be 'MSI'
            @($psi.ArgumentList) | Should -Be (@('-IBm', 'azure.cli') + $call)
            $psi.UseShellExecute | Should -BeFalse
        }
    }
    It 'the stamp''s own process is not changed' {
        $before = [Environment]::GetEnvironmentVariable('AZURE_CORE_ENABLE_BROKER_ON_WINDOWS')
        $null = New-AzProcessStartInfo -Start ([pscustomobject]@{ file = 'az'; prefix = @(); env = @{} }) -Arguments @('version')
        [Environment]::GetEnvironmentVariable('AZURE_CORE_ENABLE_BROKER_ON_WINDOWS') | Should -Be $before
    }
    It 'every az call goes to the stamp''s own folder, never to the one the operator''s other work uses' {
        $env:AZURE_CONFIG_DIR = $null
        $own = Join-Path ([Environment]::GetFolderPath('LocalApplicationData', 'DoNotVerify')) 'avd-stamp' 'azure'
        foreach ($call in @('login', '--tenant', 'x'), @('account', 'set'), @('account', 'show'), @('account', 'get-access-token')) {
            $psi = New-AzProcessStartInfo -Start ([pscustomobject]@{ file = 'az'; prefix = @(); env = @{} }) -Arguments $call
            $psi.Environment['AZURE_CONFIG_DIR'] | Should -Be $own -Because ($call -join ' ')
        }
        $own | Should -Not -Match '[\\/]\.azure'
        (Get-StampAzureFolder).own | Should -BeTrue
        [Environment]::GetEnvironmentVariable('AZURE_CONFIG_DIR') | Should -BeNullOrEmpty -Because 'the stamp''s own process is not changed'
    }
    It 'a folder the caller named stands, and is not called the stamp''s own' {
        $env:AZURE_CONFIG_DIR = Join-Path ([System.IO.Path]::GetTempPath()) 'chosen'
        (New-AzProcessStartInfo -Start ([pscustomobject]@{ file = 'az'; prefix = @(); env = @{} }) -Arguments @('account', 'show')).Environment['AZURE_CONFIG_DIR'] | Should -Be $env:AZURE_CONFIG_DIR
        (Get-StampAzureFolder).own | Should -BeFalse
    }
    It 'not signed in: the text sends the person to stamp signin first and says that az login does not reach it' {
        $err = $null
        try { Invoke-AzAccountShow -AzInvoker { [pscustomobject]@{ exit = 1; stdout = ''; stderr = "ERROR: Please run 'az login' to setup account." } } } catch { $err = $_.Exception }
        $err.Reason | Should -Be 'operator-not-signed-in'
        $err.Message | Should -Match '^refused: the stamp is not signed in\. Run stamp signin .*a plain az login does not reach it'
    }
    It 'the setting names its Learn page' {
        [string] (Get-LiveClientRules).operator.az_environment.learn | Should -Match '^https://learn\.microsoft\.com/'
    }
    It 'no other place in lib starts a process for az' {
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $text = Get-Content -LiteralPath (Join-Path $root 'lib' 'clients' 'AzCli.ps1') -Raw
        ([regex]::Matches($text, 'ProcessStartInfo\]::new')).Count | Should -Be 1
    }
}
