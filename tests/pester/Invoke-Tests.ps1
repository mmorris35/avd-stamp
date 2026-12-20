#!/usr/bin/env pwsh
# Offline harness entry: saves the pinned modules into tools/ (gitignored), runs the Pester suite, then PSScriptAnalyzer.
# Usage: pwsh -NoProfile -File tests/pester/Invoke-Tests.ps1 [-SkipAnalyzer]
param([switch] $SkipAnalyzer, [string] $ToolsDir)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
if (-not $ToolsDir) { $ToolsDir = Join-Path $repo 'tools' 'psmodules' }
$pins = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'requirements.psd1')

foreach ($name in $pins.Keys) {
    $version = $pins[$name]
    $manifest = Join-Path $ToolsDir $name $version "$name.psd1"
    if (-not (Test-Path -LiteralPath $manifest)) {
        Write-Host "saving $name $version to $ToolsDir"
        New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
        Save-Module -Name $name -RequiredVersion $version -Path $ToolsDir -Repository PSGallery -Force
    }
    Import-Module $manifest -Force
    $loaded = Get-Module $name
    if ($loaded.Version.ToString() -ne $version) { throw "$name loaded as $($loaded.Version), pinned $version" }
    Write-Host "$name $($loaded.Version)"
}

$config = New-PesterConfiguration
$config.Run.Path = $PSScriptRoot
$config.Run.Exit = $false
$config.Run.PassThru = $true
$config.Output.Verbosity = 'Detailed'
$config.TestResult.Enabled = $true
$config.TestResult.OutputPath = (Join-Path $repo 'tools' 'pester-results.xml')
$result = Invoke-Pester -Configuration $config
$failed = [int] $result.FailedCount
Write-Host ("pester: {0} passed, {1} failed, {2} skipped" -f $result.PassedCount, $failed, $result.SkippedCount)

$analyzerFindings = 0
if (-not $SkipAnalyzer) {
    $targets = @((Join-Path $repo 'stamp.ps1')) + @(Get-ChildItem -Path (Join-Path $repo 'lib') -Filter '*.ps1' | ForEach-Object FullName) + @(Get-ChildItem -Path $PSScriptRoot -Recurse -Filter '*.ps1' | ForEach-Object FullName)
    $findings = @()
    foreach ($t in $targets) {
        $findings += @(Invoke-ScriptAnalyzer -Path $t -Severity Error, Warning -Settings (Join-Path $PSScriptRoot 'PSScriptAnalyzerSettings.psd1'))
    }
    $analyzerFindings = $findings.Count
    if ($analyzerFindings -gt 0) { $findings | Format-Table RuleName, Severity, ScriptName, Line, Message -AutoSize -Wrap | Out-String -Width 200 | Write-Host }
    Write-Host "psscriptanalyzer: $analyzerFindings finding(s)"
}
if ($failed -gt 0 -or $analyzerFindings -gt 0) { exit 1 }
exit 0
