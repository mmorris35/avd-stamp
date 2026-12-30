#!/usr/bin/env pwsh
<#
.SYNOPSIS
  The ONE script that tests what the release workflow decides. The CI job "installer" calls it as a step of its own.
.DESCRIPTION
  Runs tests/release/Release.Tests.ps1 with the test modules the repo pins, in a folder of this run's own: whether a run
  may make a release (the tag, the version, the commit that is not on main), the draft that is there already, the
  files and SHA256SUMS, the workflow file's own rules, and the twin of the rule that one skipped test makes a release
  run red. On every system; no test here may be skipped. What it cannot try is the run on a real tag: no tag and no
  release is made here, and nothing is sent to GitHub (every answer is a scripted one, through the real transport).
  Exit codes: 0 all good, 1 a fault.
#>
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
$pwsh = (Get-Process -Id $PID).Path
$root = Join-Path ([System.IO.Path]::GetTempPath()) ('stamp-release-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$code = 1
try {
    $null = New-Item -ItemType Directory -Path $root
    $env:STAMP_RELEASE_TOOLS = Join-Path $root 'psmodules'
    & $pwsh -NoProfile -NonInteractive -File (Join-Path $repo 'tests' 'pester' 'Invoke-Tests.ps1') -SkipAnalyzer -NothingSkipped -ToolsDir $env:STAMP_RELEASE_TOOLS -Path (Join-Path $PSScriptRoot 'Release.Tests.ps1')
    $code = $LASTEXITCODE
} finally {
    Remove-Item -LiteralPath 'Env:STAMP_RELEASE_TOOLS' -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($code -ne 0) { Write-Host 'release: FAULT: the release''s tests (tests/release/Release.Tests.ps1)'; exit 1 }
Write-Host 'release: all good'
exit 0
