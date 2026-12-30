#!/usr/bin/env pwsh
<#
.SYNOPSIS
  The steps of the release workflow (.github/workflows/release.yml), one at a time. The workflow file only calls this.
.DESCRIPTION
  build/New-StampRelease.ps1 -Step check
    Whether this run may go on (build/Release.ps1 Get-StampReleasePlan). What started the run is read from the
    environment, where the workflow put GitHub's own words: STAMP_RELEASE_EVENT, STAMP_RELEASE_REF_TYPE,
    STAMP_RELEASE_REF_NAME. A tag: it is "v" and data/version.json's version, that version is one Windows Installer can
    hold, and the tag's commit is on main. By hand: main itself. Anything else is refused by name. It tells the workflow
    whether the run publishes (publish=true or false in GITHUB_OUTPUT): only a tag does.
  build/New-StampRelease.ps1 -Step build -Out <a folder that is not there, or is empty>
    Windows only. Runs the release's own tests (tests/release/Invoke-ReleaseTests.ps1) and every test of the installer:
    tests/folder/Invoke-FolderTests.ps1, then
    tests/installer/Invoke-InstallerTests.ps1, which makes the folder and the MSI and keeps the MSI it has tested, with
    the list of contents, in -Out. In both, a test that is skipped, inconclusive or not run is a fault. Then it writes
    SHA256SUMS beside them. Nothing leaves this machine.
  build/New-StampRelease.ps1 -Step draft -Out <that folder>
    The one step with a token (GH_TOKEN in its environment, and nowhere else). It asks -Step check's question again and
    goes on only for a tag; looks for a release or a draft of that tag and refuses when one is there; then makes the
    DRAFT with the files of -Out. It never publishes and never writes over anything.
  The build attestation is the workflow's own last step, after this one.
  Exit codes: 0 done, 2 refused by name, 1 anything else.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('check', 'build', 'draft')][string] $Step, [string] $Out)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $repo 'lib' 'Common.ps1')
. (Join-Path $repo 'lib' 'clients' 'Http.ps1')
. (Join-Path $PSScriptRoot 'Release.ps1')
try {
    if ($Step -cne 'check' -and -not $Out) { throw "-Step $Step needs -Out" }
    $plan = $null
    if ($Step -cne 'build') {
        $plan = Get-StampReleasePlan -Repo $repo -By ([string] $env:STAMP_RELEASE_EVENT) -RefType ([string] $env:STAMP_RELEASE_REF_TYPE) -RefName ([string] $env:STAMP_RELEASE_REF_NAME)
    }
    switch ($Step) {
        'check' {
            Write-Host "release: version $($plan.version), commit $($plan.commit); $(if ($plan.publish) { "the tag $($plan.tag): this run ends with a draft and its attestation" } else { 'started by hand: everything is made and tested, and nothing is published' })"
            if ($env:GITHUB_OUTPUT) { Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "publish=$(([string] [bool] $plan.publish).ToLowerInvariant())" }
        }
        'build' {
            if (-not $IsWindows) { throw (New-Refusal 'installer-windows' 'refused: installer-windows: an MSI can only be made on Windows') }
            if ((Test-Path -LiteralPath $Out) -and @(Get-ChildItem -LiteralPath $Out -Force).Count -gt 0) { throw (New-Refusal 'folder-not-empty' "refused: folder-not-empty: $Out is not empty; the files of a release go into an empty folder") }
            $pwsh = (Get-Process -Id $PID).Path
            & $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'tests' 'release' 'Invoke-ReleaseTests.ps1')
            if ($LASTEXITCODE -ne 0) { throw "the release's own tests ended with $LASTEXITCODE; nothing was made" }
            & $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'tests' 'folder' 'Invoke-FolderTests.ps1')
            if ($LASTEXITCODE -ne 0) { throw "the folder's tests ended with $LASTEXITCODE; nothing was kept" }
            & $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'tests' 'installer' 'Invoke-InstallerTests.ps1') -Keep $Out
            if ($LASTEXITCODE -ne 0) {
                if (Test-Path -LiteralPath $Out) { Remove-Item -LiteralPath $Out -Recurse -Force }
                throw "the installer's tests ended with $LASTEXITCODE; nothing was kept"
            }
            $text = Write-StampReleaseSums -Folder $Out
            Write-Host "release: the files in ${Out}:"
            $text.TrimEnd("`n").Split("`n") | ForEach-Object { Write-Host "  $_" }
        }
        'draft' {
            if (-not $plan.publish) { throw (New-Refusal 'release-event' 'refused: release-event: only a tag ends with a draft; this run was started by hand. Nothing was sent') }
            $token = [string] $env:GH_TOKEN
            if (-not $token) { throw (New-Refusal 'release-no-token' 'refused: release-no-token: this step was given no token, so it can neither look for a draft nor make one. Nothing was sent') }
            $id = New-StampReleaseDraft -Client (New-StampReleaseClient -Token $token) -Tag ([string] $plan.tag) -Version ([string] $plan.version) -Folder $Out
            Write-Host "release: the draft of $($plan.tag) is made (release $id). It is a draft: a person publishes it, after docs/release-checklist.md"
        }
    }
} catch {
    $ex = $_.Exception
    while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
    Write-Error -Message $ex.Message -ErrorAction Continue
    exit $(if ($ex -is [StampRefusal]) { 2 } else { 1 })
}
exit 0
