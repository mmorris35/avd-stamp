#!/usr/bin/env pwsh
# ui.ps1 -Offline runs this as a child process: it builds the ONE offline world (OfflineWorld.ps1, the function cycle.ps1
# -Offline calls) under -Root and prints it as one JSON line. Synthetic values only; nothing here touches a tenant.
param([Parameter(Mandatory)][string] $Root)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
foreach ($f in 'Common', 'Values', 'Confirm', 'Freshness', 'PriorRecords', 'StateFirewall', 'Readback', 'Clients', 'TerraformArgs', 'CaReadback', 'Singletons', 'breakglass', 'gates/Gates', 'gates/Enforce', 'readback/Assemble', 'undo/Undo') {
    $libPath = Join-Path $repo 'lib'
    foreach ($part in ($f -split '/')) { $libPath = Join-Path $libPath $part }
    . "$libPath.ps1"
}
. (Join-Path $PSScriptRoot 'Clients.ps1')
. (Join-Path $PSScriptRoot 'OfflineWorld.ps1')
$world = New-OfflineStampWorld -Root $Root -Reviewer 'practice'
[Console]::Out.WriteLine(($world | ConvertTo-Json -Compress))
