#!/usr/bin/env pwsh
# Offline harness entry: fetches the pinned modules into tools/ (gitignored) and checks each package's SHA-512, runs the Pester suite, then PSScriptAnalyzer.
# Usage: pwsh -NoProfile -File tests/pester/Invoke-Tests.ps1 [-SkipAnalyzer] [-Path <one test file, for a quick look; CI runs them all>] [-Part <k/n: one of n parts that are all files together; the first one runs the analyzer>] [-NothingSkipped <a skipped, inconclusive or not run test is a fault too>] [-Skipped <n: exactly n tests are skipped by design; any other number is a fault>]
param([switch] $SkipAnalyzer, [string] $ToolsDir, [string] $Path, [string] $Part, [switch] $NothingSkipped, [int] $Skipped = -1)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($Path -and $Part) { throw 'either -Path or -Part, not both' }
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
if (-not $ToolsDir) { $ToolsDir = Join-Path $repo 'tools' 'psmodules' }
$pins = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'requirements.psd1')

. (Join-Path $PSScriptRoot 'TestRun.ps1')
foreach ($name in $pins.Keys) {
    # B5: the .nupkg is fetched by exact version and checked against the pinned SHA-512 before anything in it loads.
    # The check runs on every run, cached or not, so a swapped package in tools/ is caught too.
    $version = $pins[$name].Version
    $want = $pins[$name].Sha512.ToLowerInvariant()
    $moduleDir = Join-Path $ToolsDir $name $version
    $nupkg = Join-Path $ToolsDir "$name.$version.nupkg"
    New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
    if (-not (Test-Path -LiteralPath $nupkg)) {
        Write-Host "downloading $name $version"
        Save-TestModule -Url "https://www.powershellgallery.com/api/v2/package/$name/$version" -Path $nupkg
    }
    $got = (Get-FileHash -LiteralPath $nupkg -Algorithm SHA512).Hash.ToLowerInvariant()
    if ($got -ne $want) {
        Remove-Item -LiteralPath $nupkg -Force
        if (Test-Path -LiteralPath $moduleDir) { Remove-Item -LiteralPath $moduleDir -Recurse -Force }
        throw "$name $version package SHA-512 mismatch: got $got, pinned $want (package removed; nothing was loaded)"
    }
    # S-a: always re-expand from the verified package, so nothing cached in tools/ is imported unverified.
    if (Test-Path -LiteralPath $moduleDir) { Remove-Item -LiteralPath $moduleDir -Recurse -Force }
    Expand-Archive -LiteralPath $nupkg -DestinationPath $moduleDir
    Import-Module (Join-Path $moduleDir "$name.psd1") -Force
    $loaded = Get-Module $name
    if ($loaded.Version.ToString() -ne $version) { throw "$name loaded as $($loaded.Version), pinned $version" }
    Write-Host "$name $($loaded.Version) (sha512 ok)"
}

$files = @(if ($Path) { $Path } else { Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -Filter '*.Tests.ps1' | ForEach-Object FullName })
if ($Part) {
    $all = $files.Count
    $files = @(Get-TestPart -Files $files -Part $Part -Times (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'parts.json') -Raw | ConvertFrom-Json -AsHashtable))
    if ($files.Count -eq 0) { throw "part $Part has no test file" }
    Write-Host "part ${Part}: $($files.Count) of $all test files"
    if ($Part -notlike '1/*') { $SkipAnalyzer = $true }
}
$config = New-PesterConfiguration
$config.Run.Path = $files
$config.Run.Exit = $false
$config.Run.PassThru = $true
$config.Output.Verbosity = 'Detailed'
$config.TestResult.Enabled = $true
$config.TestResult.OutputPath = (Join-Path $repo 'tools' 'pester-results.xml')
$result = Invoke-Pester -Configuration $config
$failed = [int] $result.FailedCount
$faults = @(Get-TestRunFaults -Result $result -Files $files.Count -NothingSkipped:$NothingSkipped -Skipped $Skipped)
Write-Host ("pester: {0} passed, {1} failed, {2} skipped" -f $result.PassedCount, $failed, $result.SkippedCount)
foreach ($f in $faults) { Write-Host "pester: FAULT: $f" }

$analyzerFindings = 0
if (-not $SkipAnalyzer) {
    # Every script in the repo except saved tooling: wrapper, lib (recursively), signers and the tests themselves.
    $targets = @(Get-ChildItem -Path $repo -Recurse -Filter '*.ps1' | Where-Object { $_.FullName -notlike (Join-Path $repo 'tools' '*') } | ForEach-Object FullName)
    $findings = @()
    foreach ($t in $targets) {
        $findings += @(Invoke-ScriptAnalyzer -Path $t -Severity Error, Warning -Settings (Join-Path $PSScriptRoot 'PSScriptAnalyzerSettings.psd1'))
    }
    $analyzerFindings = $findings.Count
    if ($analyzerFindings -gt 0) { $findings | Format-Table RuleName, Severity, ScriptName, Line, Message -AutoSize -Wrap | Out-String -Width 200 | Write-Host }
    Write-Host "psscriptanalyzer: $analyzerFindings finding(s) in $($targets.Count) file(s)"
}
if ($faults.Count -gt 0 -or $analyzerFindings -gt 0) { exit 1 }
exit 0
