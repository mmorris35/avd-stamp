#!/usr/bin/env pwsh
<#
.SYNOPSIS
  The ONE script that tests the folder the installer holds. The CI job "installer" calls it, and after it the MSI's one
  test script (tests/installer), as a step of its own.
.DESCRIPTION
  Windows only (anywhere else it says so and ends well; the list, the plan and the comparison are tested on every system
  by tests/pester/Folder.Tests.ps1). It
  1. clones this clone's commit as Git for Windows does (lines end in CR LF), puts files into it that git does not know
     (a class under app/, a Directory.Build.props), and lays the folder out with that clone's build/New-StampFolder.ps1
     into a new folder outside every profile;
  2. makes a Windows user who is no administrator, with a folder of their own;
  3. runs tests/folder/Folder.Tests.ps1: the folder against its list, both ways; then, with the folder read-only for
     everybody, Stamp from the folder as that user: practice mode with a whole build, plan as far as its refusal without
     a sign-in, bootstrap, breakglass and tools; and the running mark held by another Windows user;
  4. runs the app from the folder (tests/pester/AppShell.Tests.ps1 with STAMP_APP_FOLDER): as that user where its window
     comes up, else under this account; the output says which;
  5. holds the folder against what it was before any of this: byte for byte the same;
  6. takes the user and the folders away again, whatever happened.
  A release is made from what these tests say (build/New-StampRelease.ps1), so in tests/folder/Folder.Tests.ps1 a test
  that is skipped, inconclusive or not run is a fault, not only one that fails; in the app's file the number of skipped
  tests is held against the one number below.
  No tenant, no sign-in. Nothing of the folder leaves this machine.
  Exit codes: 0 all good, 1 a fault (named in the output).
#>
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { Write-Host 'folder: these tests need Windows (a second Windows user, the app); nothing was run here'; exit 0 }
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
. (Join-Path $repo 'lib' 'Common.ps1')
. (Join-Path $repo 'lib' 'clients' 'Tools.ps1')
. (Join-Path $repo 'build' 'Folder.ps1')
$pwsh = (Get-Process -Id $PID).Path
$id = [guid]::NewGuid().ToString('N').Substring(0, 8)
$root = Join-Path ([string] $env:SystemDrive + '\') "stamp-folder-$id"
$out = Join-Path $root 'Stamp'; $userHome = Join-Path $root 'home'
$user = "stamp-$id"
$word = 'Aa1!' + [guid]::NewGuid().ToString('N').Substring(0, 10)   # this run's only; the user is deleted below
$faults = [System.Collections.Generic.List[string]]::new()
$userMade = $false
# tests/pester/AppShell.Tests.ps1 run from the folder skips, by design, every test that the CI job "wrapper" runs with the
# program it builds itself: this many. Any other number of skipped tests is a fault here. A test added to or taken from
# that file's other parts changes this number in the same commit.
$appSkipped = 46
try {
    foreach ($d in $root, $userHome) { $null = New-Item -ItemType Directory -Path $d }
    # The hardest clone a build may meet: other line ends than the commit, and files git does not know that the compiler
    # would take. Nothing is put into the clone this script stands in. tests/folder/Folder.Tests.ps1 looks for the two words.
    $null = Get-StampFolderCommit -Repo $repo   # refuses when this clone was changed: the clone below would not have it
    $clone = Join-Path $root 'clone'
    $said = & git -c core.autocrlf=true clone -q -c core.autocrlf=true $repo $clone 2>&1
    if ($LASTEXITCODE -ne 0) { $said | ForEach-Object { Write-Host "  $_" }; throw 'the clone was not made' }
    Set-Content -LiteralPath (Join-Path $clone 'app' 'Stray.cs') -Value 'namespace Stamp; internal static class StampStrayClass { }'
    Set-Content -LiteralPath (Join-Path $clone 'Directory.Build.props') -Value '<Project><PropertyGroup><Product>StampStrayProps</Product></PropertyGroup></Project>'
    Write-Host "folder: laying out into $out"
    $lines = @(& $pwsh -NoProfile -NonInteractive -File (Join-Path $clone 'build' 'New-StampFolder.ps1') -Out $out -Work (Join-Path $root 'work') -Cache (Join-Path $root 'cache') 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { $lines | ForEach-Object { Write-Host "  $_" }; throw 'the folder was not laid out' }
    $info = $lines[-1] | ConvertFrom-Json -AsHashtable
    Write-Host "folder: laid out, version $($info.version), commit $($info.commit)"

    $null = & net.exe user $user $word /add /y 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'the Windows user could not be made' }
    $userMade = $true
    $null = & icacls.exe $userHome /grant "${user}:(OI)(CI)M" /Q 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'the user''s folder could not be given to the user' }
    $info['user'] = $user; $info['home'] = $userHome; $info['root'] = $root; $info['clone'] = $clone; $info['before'] = (Join-Path $root 'before.json')
    $infoFile = Join-Path $root 'info.json'
    $info | ConvertTo-Json | Set-Content -LiteralPath $infoFile
    $env:STAMP_FOLDER_INFO = $infoFile
    $env:STAMP_FOLDER_KEY = $word
    # The pinned test modules in a folder of this run's own: the suite that may be running above this one holds its own open.
    $modules = Join-Path $root 'psmodules'

    & $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'tests' 'pester' 'Invoke-Tests.ps1') -SkipAnalyzer -ToolsDir $modules -NothingSkipped -Path (Join-Path $PSScriptRoot 'Folder.Tests.ps1')
    if ($LASTEXITCODE -ne 0) { $faults.Add('the folder''s tests (tests/folder/Folder.Tests.ps1)') }

    if (Test-Path -LiteralPath ([string] $info.before)) {
        $env:STAMP_APP_FOLDER = $out; $env:STAMP_APP_USER = $user; $env:STAMP_APP_PASSWORD = $word; $env:STAMP_APP_WORK = $userHome; $env:STAMP_APP_VERSION = [string] $info.version
        & $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'tests' 'pester' 'Invoke-Tests.ps1') -SkipAnalyzer -ToolsDir $modules -Skipped $appSkipped -Path (Join-Path $repo 'tests' 'pester' 'AppShell.Tests.ps1')
        if ($LASTEXITCODE -ne 0) { $faults.Add('the app from the folder (tests/pester/AppShell.Tests.ps1 with STAMP_APP_FOLDER)') }
        foreach ($k in 'STAMP_APP_FOLDER', 'STAMP_APP_USER', 'STAMP_APP_PASSWORD', 'STAMP_APP_WORK', 'STAMP_APP_VERSION') { Remove-Item -LiteralPath "Env:$k" -ErrorAction SilentlyContinue }

        $before = Get-Content -LiteralPath ([string] $info.before) -Raw | ConvertFrom-Json -AsHashtable
        $now = Get-StampFolderState -Folder $out
        $changed = @(Compare-StampFolderState -Before $before -Now $now)
        foreach ($c in $changed) { Write-Host "folder: CHANGED: $c" }
        if ($changed.Count -gt 0) { $faults.Add("the folder is not what it was: $($changed.Count) difference(s)") }
        else { Write-Host "folder: after all of it the folder is byte for byte the same ($(@($now.files.Keys).Count) files, $(@($now.folders).Count) folders)" }
    } else { $faults.Add('the folder was never made read-only, so nothing was run from it') }
} catch {
    $faults.Add([string] $_.Exception.Message)
} finally {
    foreach ($k in 'STAMP_FOLDER_KEY', 'STAMP_APP_PASSWORD') { Remove-Item -LiteralPath "Env:$k" -ErrorAction SilentlyContinue }
    if ($userMade) {
        # The profile Windows made for the user at its first start goes with it, as far as Windows lets it go.
        try { Get-CimInstance -ClassName Win32_UserProfile | Where-Object { [string] $_.LocalPath -like "*\$user" } | Remove-CimInstance -ErrorAction Stop } catch { Write-Host 'folder: the user''s profile could not be removed whole' }
        $null = & net.exe user $user /delete 2>&1
        if ($LASTEXITCODE -ne 0) { $faults.Add('the Windows user could not be deleted') }
    }
    if (Test-Path -LiteralPath $root) {
        if (Test-Path -LiteralPath $out) { $null = & icacls.exe $out /reset /T /C /Q 2>&1 }
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $root) { Write-Host "folder: $root could not be deleted whole (a program still holds a file)" }
    }
}
foreach ($f in $faults) { Write-Host "folder: FAULT: $f" }
if ($faults.Count -gt 0) { exit 1 }
Write-Host 'folder: all good'
exit 0
