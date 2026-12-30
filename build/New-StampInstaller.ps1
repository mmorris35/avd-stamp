#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Makes the MSI around a folder that build/New-StampFolder.ps1 has laid out. Windows only.
.DESCRIPTION
  build/New-StampInstaller.ps1 -Layout <file> -Out <a folder> [-Work <folder>] [-Cache <folder>] [-Certificate <thumbprint>]
  -Layout: a file with the one line of JSON that build/New-StampFolder.ps1 wrote last (out, source, published, zip,
  version, commit). The plan is made again from those (build/Folder.ps1 Get-StampFolderPlan), the folder is held against
  it both ways, byte for byte, and a difference is refused: there is no way around that comparison. Then the MSI gets one
  File row for each row of the plan. The version is data/version.json's, and it must be the folder's.
  It fetches WiX 3 from its makers (pinned by size and sha256 in data/folder.json installer.wix, unpacked under -Cache,
  called by full path) and compiles the one custom action, the check for a running Stamp, with this machine's own C
  compiler (Visual Studio's, found through vswhere): without a compiler it refuses by name and makes no MSI. light.exe
  runs every check of Windows Installer, and a warning is an error.
  Signing is switched off in data (signing.on), so the MSI is not signed, and its name says so:
  Stamp-<version>-UNSIGNED.msi, in -Out. Whether a build is signed is read from the program the folder was laid out from
  (build/Folder.ps1 Test-StampSigned), never from the switch. On, the second half of the signing step signs the MSI
  itself with the certificate -Certificate names, after it is made and its folder compared, and before anybody takes
  its sha256; an MSI whose signature this machine does not read as valid is deleted and the build refuses by name.
  The last line it writes is one line of JSON: msi, sha256, version, product_code, library, signed.
  Exit codes: 0 made, 2 refused by name, 1 anything else.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string] $Layout, [Parameter(Mandatory)][string] $Out, [string] $Work, [string] $Cache, [string] $Certificate)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $repo 'lib' 'Common.ps1')
. (Join-Path $repo 'lib' 'clients' 'Tools.ps1')
. (Join-Path $PSScriptRoot 'Folder.ps1')
. (Join-Path $PSScriptRoot 'Installer.ps1')
try {
    if (-not $IsWindows) { throw (New-Refusal 'installer-windows' 'refused: installer-windows: an MSI can only be made on Windows') }
    $info = Get-Content -LiteralPath $Layout -Raw | ConvertFrom-Json -AsHashtable
    $version = [string] (Get-StampData 'version').version
    if ([string] $info.version -cne $version) { throw (New-Refusal 'folder-version' "refused: folder-version: the folder was laid out as version $($info.version), and data/version.json says $version") }
    $scratch = Join-Path ([System.IO.Path]::GetTempPath()) ('stamp-installer-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    if (-not $Work) { $Work = Join-Path $scratch 'work' }
    if (-not $Cache) { $Cache = Join-Path $scratch 'cache' }
    $plan = Get-StampFolderPlan -Repo ([string] $info.source) -Zip ([string] $info.zip) -Published ([string] $info.published)
    $rules = Get-StampData 'folder'
    $signed = Test-StampSigned -Path (Join-Path ([string] $info.published) ([string] $rules.app.program))
    $wix = Save-StampInstallerWix -Cache $Cache
    $msi = Join-Path $Out (Get-StampInstallerName -Version $version -Signed $signed)
    $made = New-StampInstallerFromPlan -Plan $plan -Folder ([string] $info.out) -Zip ([string] $info.zip) -Version $version -Commit ([string] $info.commit) -Repo ([string] $info.source) -Wix $wix -Work $Work -Out $msi -Signed $signed
    # The signing step's second half: the MSI itself, after it is made and its folder compared, before its sha256 is taken.
    try { $on = Invoke-StampSigning -Files @([string] $made.msi) -Certificate $Certificate } catch { Remove-Item -LiteralPath ([string] $made.msi) -Force; throw }
    if (($on -or $signed) -and -not ($signed -and (Test-StampSigned -Path ([string] $made.msi)))) {
        Remove-Item -LiteralPath ([string] $made.msi) -Force
        throw (New-Refusal 'signing-not-valid' 'refused: signing-not-valid: the program or the MSI carries no signature that this machine reads as valid, and the other one does, or signing is switched on. The MSI was deleted')
    }
    if ($made.said) { [Console]::Out.WriteLine($made.said) }
    [Console]::Out.WriteLine(([ordered]@{ msi = $made.msi; sha256 = (Get-FileSha256 -Path $made.msi); version = $version; product_code = $made.product_code; library = $made.library; signed = $signed } | ConvertTo-Json -Compress))
} catch {
    $ex = $_.Exception
    while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
    Write-Error -Message $ex.Message -ErrorAction Continue
    exit $(if ($ex -is [StampRefusal]) { 2 } else { 1 })
}
exit 0
