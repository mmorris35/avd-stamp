#!/usr/bin/env pwsh
<#
.SYNOPSIS
  The ONE script that tests the MSI. The CI job "installer" calls it as a step of its own.
.DESCRIPTION
  Windows only (anywhere else it says so and ends well). It
  1. lays the folder out from this clone (build/New-StampFolder.ps1) into a new folder outside every profile;
  2. makes the MSI around it (build/New-StampInstaller.ps1: WiX 3 fetched and checked, the check compiled here) and
     prints what candle.exe and light.exe said;
  3. makes a Windows user who is no administrator, with a folder of their own;
  4. runs tests/installer/Installer.Tests.ps1: the MSI's tables; an administrative install held against the plan; small
     MSIs from the same function for update, downgrade, the same version twice, a failed update and the check for a
     running Stamp; the whole MSI installed for the whole PC, used by that user, and removed;
  5. takes everything away again: what is still installed, the user, the folders.
  -Keep <a folder that is not there, or is empty>: for a release (build/New-StampRelease.ps1). When every test has
  passed, the MSI that was tested and the list of contents of its folder are copied there before the rest is taken away.
  A test that is skipped, inconclusive or not run is a fault here, not only one that fails.
  While it runs, Windows Installer is allowed for a user who is no administrator (the policy DisableMSI, which a Windows
  Server has at "managed programs only" and a Windows 11 PC has not); it is put back at the end.
  No tenant, no sign-in. Nothing of the MSI or the folder leaves this machine.
  Exit codes: 0 all good, 1 a fault (named in the output).
#>
[CmdletBinding()]
param([string] $Keep)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { Write-Host 'installer: these tests need Windows (WiX, a C compiler, Windows Installer); nothing was run here'; exit 0 }
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
. (Join-Path $repo 'lib' 'Common.ps1')
. (Join-Path $repo 'lib' 'clients' 'Tools.ps1')
. (Join-Path $repo 'build' 'Folder.ps1')
. (Join-Path $repo 'build' 'Installer.ps1')
. (Join-Path $repo 'build' 'Release.ps1')
$pwsh = (Get-Process -Id $PID).Path
$id = [guid]::NewGuid().ToString('N').Substring(0, 8)
$root = Join-Path ([string] $env:SystemDrive + '\') "stamp-msi-$id"
$out = Join-Path $root 'Stamp'; $userHome = Join-Path $root 'home'
$user = "stamp-$id"
$word = 'Aa1!' + [guid]::NewGuid().ToString('N').Substring(0, 10)   # this run's only; the user is deleted below
$faults = [System.Collections.Generic.List[string]]::new()
$userMade = $false
$policyKey = 'HKLM:\Software\Policies\Microsoft\Windows\Installer'
$policyWas = $null; $policySet = $false
try {
    foreach ($d in $root, $userHome) { $null = New-Item -ItemType Directory -Path $d }
    Write-Host "installer: laying the folder out into $out"
    $lines = @(& $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'build' 'New-StampFolder.ps1') -Out $out -Work (Join-Path $root 'work') -Cache (Join-Path $root 'cache') 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { $lines | ForEach-Object { Write-Host "  $_" }; throw 'the folder was not laid out' }
    $layout = Join-Path $root 'layout.json'
    Set-Content -LiteralPath $layout -Value $lines[-1]
    $info = $lines[-1] | ConvertFrom-Json -AsHashtable
    Write-Host "installer: laid out, version $($info.version), commit $($info.commit)"

    $started = [datetime]::UtcNow
    $lines = @(& $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'build' 'New-StampInstaller.ps1') -Layout $layout -Out (Join-Path $root 'msi') -Work (Join-Path $root 'msi-work') -Cache (Join-Path $root 'cache') 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
    Write-Host "installer: build/New-StampInstaller.ps1 ended with $code after $([int] ([datetime]::UtcNow - $started).TotalSeconds) s and said:"
    $lines | ForEach-Object { Write-Host "  $_" }
    if ($code -ne 0) { throw 'the MSI was not made' }
    $made = $lines[-1] | ConvertFrom-Json -AsHashtable
    Write-Host "installer: $(Split-Path -Leaf ([string] $made.msi)), $((Get-Item -LiteralPath ([string] $made.msi)).Length) bytes"

    $null = & net.exe user $user $word /add /y 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'the Windows user could not be made' }
    $userMade = $true
    $null = & icacls.exe $userHome /grant "${user}:(OI)(CI)M" /Q 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'the user''s folder could not be given to the user' }
    # Everybody may read the laid-out folder and the MSIs: the user starts Stamp from the one and tries to install the others.
    $null = & icacls.exe $root /grant '*S-1-1-0:(OI)(CI)RX' /Q 2>&1

    # https://learn.microsoft.com/windows/win32/msi/disablemsi : 1 lets a user who is no administrator install managed
    # programs only, and that is what a Windows Server has. A Windows 11 PC, where Stamp is installed, has 0.
    $policy = Get-ItemProperty -LiteralPath $policyKey -Name 'DisableMSI' -ErrorAction SilentlyContinue
    if ($null -ne $policy) { $policyWas = [int] $policy.DisableMSI }
    if (-not (Test-Path -LiteralPath $policyKey)) { $null = New-Item -Path $policyKey -Force }
    Set-ItemProperty -LiteralPath $policyKey -Name 'DisableMSI' -Value 0 -Type DWord
    $policySet = $true
    Write-Host "installer: the policy DisableMSI was $(if ($null -eq $policyWas) { 'not set' } else { $policyWas }); it is 0 while these tests run"

    foreach ($k in 'msi', 'library', 'product_code') { $info[$k] = [string] $made[$k] }
    $info['user'] = $user; $info['home'] = $userHome; $info['root'] = $root
    $info['wix'] = Save-StampInstallerWix -Cache (Join-Path $root 'cache')
    $infoFile = Join-Path $root 'info.json'
    $info | ConvertTo-Json | Set-Content -LiteralPath $infoFile
    $env:STAMP_INSTALLER_INFO = $infoFile
    $env:STAMP_INSTALLER_KEY = $word
    & $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'tests' 'pester' 'Invoke-Tests.ps1') -SkipAnalyzer -ToolsDir (Join-Path $root 'psmodules') -NothingSkipped -Path (Join-Path $PSScriptRoot 'Installer.Tests.ps1')
    if ($LASTEXITCODE -ne 0) { $faults.Add('the installer''s tests (tests/installer/Installer.Tests.ps1)') }
    # A release keeps the MSI these tests have just used, and the list of contents of the folder it was made from; after a
    # fault nothing is kept.
    if ($Keep -and $faults.Count -eq 0) {
        Save-StampReleaseFiles -Msi ([string] $made.msi) -Folder $out -Version ([string] $info.version) -To $Keep
        Write-Host "installer: kept for the release in ${Keep}: $(@(Get-ChildItem -LiteralPath $Keep -File | ForEach-Object Name) -join ', ')"
    }
} catch {
    $faults.Add([string] $_.Exception.Message)
} finally {
    Remove-Item -LiteralPath 'Env:STAMP_INSTALLER_KEY' -ErrorAction SilentlyContinue
    # Whatever a failed test left installed for this account or for the whole PC goes.
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        foreach ($product in @($installer.RelatedProducts([string] (Get-StampData 'folder').upgrade_code))) {
            Write-Host "installer: still installed at the end, removed now: $product"
            $p = Start-Process -FilePath (Join-Path ([string] $env:SystemRoot) 'System32' 'msiexec.exe') -ArgumentList "/x $product /qn /norestart" -Wait -PassThru
            if ($p.ExitCode -ne 0) { $faults.Add("$product could not be removed at the end (msiexec $($p.ExitCode))") }
        }
    } catch { Write-Host "installer: what is still installed could not be listed: $($_.Exception.Message)" }
    if ($policySet) {
        if ($null -eq $policyWas) { Remove-ItemProperty -LiteralPath $policyKey -Name 'DisableMSI' -ErrorAction SilentlyContinue } else { Set-ItemProperty -LiteralPath $policyKey -Name 'DisableMSI' -Value $policyWas -Type DWord }
    }
    if ($userMade) {
        try { Get-CimInstance -ClassName Win32_UserProfile | Where-Object { [string] $_.LocalPath -like "*\$user" } | Remove-CimInstance -ErrorAction Stop } catch { Write-Host 'installer: the user''s profile could not be removed whole' }
        $null = & net.exe user $user /delete 2>&1
        if ($LASTEXITCODE -ne 0) { $faults.Add('the Windows user could not be deleted') }
    }
    if (Test-Path -LiteralPath $root) {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $root) { Write-Host "installer: $root could not be deleted whole (a program still holds a file)" }
    }
}
# The release's own tests (tests/release) are a step of their own in the CI job "installer" when the workflow has it;
# until then they run from here, by the same one script.
if (-not (Get-Content -LiteralPath (Join-Path $repo '.github' 'workflows' 'ci.yml') -Raw).Contains('tests/release/Invoke-ReleaseTests.ps1')) {
    Write-Host 'installer: the workflow has no step for tests/release yet; the release''s tests run from here'
    & $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'tests' 'release' 'Invoke-ReleaseTests.ps1')
    if ($LASTEXITCODE -ne 0) { $faults.Add('the release''s tests (tests/release/Invoke-ReleaseTests.ps1)') }
}
foreach ($f in $faults) { Write-Host "installer: FAULT: $f" }
if ($faults.Count -gt 0) { exit 1 }
Write-Host 'installer: all good'
exit 0
