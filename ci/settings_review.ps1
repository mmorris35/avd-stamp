#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Is the settings review that ships (data/settings-review.json) fresh enough? The same reader as the stamp's own gate
  (lib/Freshness.ps1); the days stand in data/freshness.json.
.DESCRIPTION
  ci/settings_review.ps1 -For watch     the daily job (.github/workflows/settings-review.yml): fails from watch_days on, so that
                                        there is time to look at the settings again before anybody is asked about an old review
  ci/settings_review.ps1 -For release   for a release (no workflow runs it yet): fails when the review is older than max_age_days. A version that
                                        asks for old words on its first day is not released
  Both fail when the review is missing, is dated ahead, or does not fit the settings. Exit 0 when it is fine, else 1.
  -Now and -Root are for the tests (tests/pester/Freshness.Tests.ps1).
#>
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('watch', 'release')][string] $For, [datetime] $Now = [datetime]::UtcNow, [string] $Root)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
foreach ($f in 'Common', 'Freshness') { . (Join-Path $repo 'lib' "$f.ps1") }
if (-not $Root) { $Root = $repo }

$rules = Get-ReviewRules
$Now = $Now.ToUniversalTime()   # a time read from the command line comes back in this PC's zone, and a day is counted in UTC
$status = Get-SettingsReviewStatus -Now $Now -Root $Root
if ($status.state -cin 'missing', 'changed', 'future') {
    foreach ($line in @(Get-SettingsReviewLines -Status $status)) { Write-Host "FAIL $line" }
    exit 1
}
$age = [int] ($Now.Date - (ConvertTo-ReviewDay $status.day)).TotalDays
$last = $(if ($For -ceq 'watch') { [int] $rules.watch_days - 1 } else { [int] $rules.max_age_days })
Write-Host "settings last checked on $($status.day), $age day(s) ago; $For`: at most $last"
if ($age -gt $last) {
    Write-Host "FAIL look at every setting again against its page and write the new day into data/settings-review.json. After $($status.good_until) each build asks about an old review"
    exit 1
}
exit 0
