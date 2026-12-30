#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Lays out the folder the installer holds, into an empty folder. build/New-StampInstaller.ps1 makes the MSI around it.
.DESCRIPTION
  build/New-StampFolder.ps1 -Out <a folder that is not there, or is empty> [-Work <folder>] [-Cache <folder>] [-Certificate <thumbprint>]
  Everything that goes in is data/folder.json: the app (dotnet restore with the runtime's version from data, the fetched
  packages held against data's sha256, then dotnet publish without a second restore; self-contained, never the twin),
  PowerShell's pinned ZIP beside it (fetched from its maker, refused unless size and sha256 are data's), the stamp's own
  files one by one, the licences with the list of contents, and the build file with the version, the commit and signed.
  Signing is one switch in data (signing.on) and it says off. On, the program and our scripts are signed as the copies
  under -Work, BEFORE the plan is made, with the certificate -Certificate names; without one the build refuses by name.
  signed is true only when the program's signature was read afterwards and is valid on this machine. The commit is the
  clone's: the script refuses where there is no clone and when a file of the clone was changed. git writes that commit
  out into a folder of its own, and the app and every file of the stamp are taken from there: a file git does not know,
  or the line ends of a Windows clone, never get into the folder. Needs Windows' or any other system's .NET SDK
  (app/global.json) and git. -Work: where the commit and dotnet publish's output lie, outside the clone (kept, so that a test can hold the
  folder against them); -Cache: where the ZIP is kept. Without them, both are new folders under the temp folder of this
  account, and they stay there after the run.
  The last line it writes is one line of JSON: out, work, source, published, zip, version, commit, signed.
  Exit codes: 0 laid out, 2 refused by name, 1 anything else.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string] $Out, [string] $Work, [string] $Cache, [string] $Certificate)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $repo 'lib' 'Common.ps1')
. (Join-Path $repo 'lib' 'clients' 'Tools.ps1')
. (Join-Path $PSScriptRoot 'Folder.ps1')
try {
    $rules = Get-StampData 'folder'
    $commit = Get-StampFolderCommit -Repo $repo
    $version = [string] (Get-StampData 'version').version
    if ($version -cnotmatch [string] $rules.build.version_pattern) { throw (New-Refusal 'folder-version' "refused: folder-version: data/version.json does not hold three numbers") }
    if ((Test-Path -LiteralPath $Out) -and @(Get-ChildItem -LiteralPath $Out -Force).Count -gt 0) { throw (New-Refusal 'folder-not-empty' "refused: folder-not-empty: $Out is not empty; the folder is laid out into an empty one") }
    $null = [System.IO.Directory]::CreateDirectory($Out)
    $Out = (Resolve-Path -LiteralPath $Out).Path
    $scratch = Join-Path ([System.IO.Path]::GetTempPath()) ('stamp-folder-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    if (-not $Work) { $Work = Join-Path $scratch 'work' }
    if (-not $Cache) { $Cache = Join-Path $scratch 'cache' }

    $source = Export-StampFolderSource -Repo $repo -Commit $commit -Work $Work
    $Work = Split-Path -Parent $source   # its whole path: dotnet publish runs from another folder
    $zip = Save-StampFolderPowerShell -Cache $Cache
    $published = Publish-StampFolderApp -Repo $source -Work $Work
    # The signing step stands here, before the plan: it signs the copies under -Work, and the plan carries those bytes.
    $on = Invoke-StampSigning -Files @(Get-StampSigningFiles -Source $source -Published $published) -Certificate $Certificate
    $signed = Test-StampSigned -Path (Join-Path $published ([string] $rules.app.program))
    if ($on -and -not $signed) { throw (New-Refusal 'signing-not-valid' 'refused: signing-not-valid: signing is switched on, and the program''s signature is not one this machine reads as valid. Nothing was laid out') }
    $plan = Get-StampFolderPlan -Repo $source -Zip $zip -Published $published

    New-StampFolderFromPlan -Out $Out -Plan $plan -Zip $zip -Version $version -Commit $commit -Signed $signed
    [Console]::Out.WriteLine(([ordered]@{ out = $Out; work = $Work; source = $source; published = $published; zip = $zip; version = $version; commit = $commit; signed = $signed } | ConvertTo-Json -Compress))
} catch {
    $ex = $_.Exception
    while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
    Write-Error -Message $ex.Message -ErrorAction Continue
    exit $(if ($ex -is [StampRefusal]) { 2 } else { 1 })
}
exit 0
