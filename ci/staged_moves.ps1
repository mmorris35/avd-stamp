#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Moves and targeted stages, with REAL terraform (the pinned CLI, the built-in terraform_data resource, a local state; no
  provider download, no sign-in, no network), through the live client's own stage function.
.DESCRIPTION
  Terraform refuses every plan with -target while the state holds a resource whose address changed in the code outside those
  targets (live 2026-12-23: stamp apply stopped in stage ca). The offline tests planned without targets and never saw it.
  Each case builds a state with an old configuration, changes the code (a moved block to a for_each key, a count added, a
  count removed, and an output that reads a key only the new code has), and runs a targeted stage of one module that did not move:
    apply      the stage changes its own module only; the moved resources keep their ids, under the new addresses
    destroy    the stage of undo, on a state with pending moves: only its own module goes
    again      a second targeted stage needs no settling any more
    twin       the same stage with the settling step taken out must fail with Terraform's own error
  Exit 0 when every case ends as it must, else 1.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot
foreach ($f in 'Common', 'Values', 'Confirm', 'Freshness', 'PriorRecords', 'StateFirewall', 'Readback', 'Clients', 'TerraformArgs', 'CaReadback', 'Singletons') { . (Join-Path $repo 'lib' "$f.ps1") }
if (-not (Get-Command -Name Invoke-TerraformStage -ErrorAction SilentlyContinue)) { . (Join-Path $repo 'lib' 'clients' 'Terraform.ps1') }

$terraform = [string] (Get-Command -Name terraform -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$failures = [System.Collections.Generic.List[string]]::new()
function Assert-Case { param([bool] $Ok, [string] $What) if ($Ok) { Write-Information "ok    $What" } else { $script:failures.Add($What); Write-Information "FAIL  $What" } }

$old = @'
resource "terraform_data" "keyed" { input = "keyed" }
resource "terraform_data" "counted" { input = "counted" }
resource "terraform_data" "plain" {
  count = 1
  input = "plain"
}
'@
$new = @'
resource "terraform_data" "keyed" {
  for_each = toset(["full"])
  input    = "keyed, new"
}
moved {
  from = terraform_data.keyed
  to   = terraform_data.keyed["full"]
}
resource "terraform_data" "counted" {
  count = 1
  input = "counted"
}
resource "terraform_data" "plain" { input = "plain" }
resource "terraform_data" "added" {
  for_each = toset(["new"])
  input    = "added"
}
output "added_id" { value = terraform_data.added["new"].id }
'@

function New-MovedRoot {
    # A root whose state was made by the old code and whose files are the new code. Returns its directory.
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-moves-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    foreach ($d in 'first', 'moved') { New-Item -ItemType Directory -Path (Join-Path $root $d) -Force | Out-Null }
    Set-Content -LiteralPath (Join-Path $root 'main.tf') -Value "module `"first`" { source = `"./first`" }`nmodule `"moved`" { source = `"./moved`" }"
    Set-Content -LiteralPath (Join-Path $root 'first' 'main.tf') -Value 'resource "terraform_data" "x" { input = "1" }'
    Set-Content -LiteralPath (Join-Path $root 'moved' 'main.tf') -Value $script:old
    & $script:terraform "-chdir=$root" init -input=false -no-color | Out-Null
    & $script:terraform "-chdir=$root" apply -input=false -no-color -auto-approve | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'the old state could not be made' }
    Set-Content -LiteralPath (Join-Path $root 'first' 'main.tf') -Value 'resource "terraform_data" "x" { input = "2" }'
    Set-Content -LiteralPath (Join-Path $root 'moved' 'main.tf') -Value $script:new
    return $root
}
function Get-StateIds { param([string] $Root) $ids = [ordered]@{}; $s = Get-Content -LiteralPath (Join-Path $Root 'terraform.tfstate') -Raw | ConvertFrom-Json -AsHashtable -Depth 32; foreach ($r in $s.resources) { foreach ($i in $r.instances) { $k = $(if ($i.Contains('index_key')) { "[$($i.index_key)]" } else { '' }); $ids["$($r.module).$($r.name)$k"] = [string] $i.attributes.id } }; return $ids }
function Invoke-Stage {
    param([string] $Root, [string[]] $StageArguments)
    $client = [pscustomobject]@{ Binary = $script:terraform; RootDir = $Root; Runner = { param($StartInfo) Invoke-TerraformProcess -StartInfo $StartInfo } }
    return (Invoke-TerraformStage -Client $client -StageName 'first' -StageArguments $StageArguments -Environment (Get-TerraformBaseEnvironment) -Secrets @() -RunDir $Root -ApplyIt)
}

$applyStage = @('apply', '-input=false', '-auto-approve', '-target=module.first')
$destroyStage = @('destroy', '-input=false', '-auto-approve', '-target=module.first')
$roots = @()
try {
    $root = New-MovedRoot; $roots += $root
    $before = Get-StateIds $root
    $r = Invoke-Stage $root $applyStage
    $after = Get-StateIds $root
    Assert-Case (@($r.changes | ForEach-Object { "$($_.address) $($_.action)" }) -join ',' -ceq 'module.first.terraform_data.x update') 'apply: the targeted stage changes its own module only'
    Assert-Case ((@($after.Keys) -join ' ') -ceq 'module.first.x module.moved.counted[0] module.moved.keyed[full] module.moved.plain') "apply: the state holds the new addresses ($(@($after.Keys) -join ' '))"
    Assert-Case ($after['module.moved.counted[0]'] -ceq $before['module.moved.counted'] -and $after['module.moved.keyed[full]'] -ceq $before['module.moved.keyed'] -and $after['module.moved.plain'] -ceq $before['module.moved.plain[0]']) 'apply: every moved resource keeps its id (nothing was made again)'
    $serial = [int] (Get-Content -LiteralPath (Join-Path $root 'terraform.tfstate') -Raw | ConvertFrom-Json).serial
    $r = Invoke-Stage $root $applyStage
    Assert-Case ([int] $r.resources_planned -eq 0 -and [int] (Get-Content -LiteralPath (Join-Path $root 'terraform.tfstate') -Raw | ConvertFrom-Json).serial -eq $serial) 'again: a second targeted stage has nothing to do and writes nothing'

    $root = New-MovedRoot; $roots += $root
    $before = Get-StateIds $root
    $r = Invoke-Stage $root $destroyStage
    $after = Get-StateIds $root
    Assert-Case (@($r.changes | ForEach-Object { "$($_.address) $($_.action)" }) -join ',' -ceq 'module.first.terraform_data.x delete' -and $after.Count -eq 3 -and $after['module.moved.plain'] -ceq $before['module.moved.plain[0]']) 'destroy: only the targeted module goes, the moved resources stay'

    # Twin: a refresh-only apply instead (the first design): the output of the new code stops it.
    $root = New-MovedRoot; $roots += $root
    $out = (& $terraform "-chdir=$root" apply -refresh-only -input=false -no-color -auto-approve 2>&1 | Out-String)
    Assert-Case ($LASTEXITCODE -ne 0 -and $out.Contains('Invalid index')) 'twin: a refresh-only apply cannot settle this state'

    # Twin: the settling step taken out.
    $root = New-MovedRoot; $roots += $root
    function Invoke-TerraformSettleMoves { Write-Information 'twin: no settling' }
    $caught = $null
    try { $null = Invoke-Stage $root $applyStage } catch { $caught = $_.Exception; while ($caught -isnot [StampRefusal] -and $null -ne $caught.InnerException) { $caught = $caught.InnerException } }
    Assert-Case ($null -ne $caught -and $caught.Reason -ceq 'terraform-moves-pending') 'twin: without the settling step the stage is refused with the error of the live run'
} finally { foreach ($r in $roots) { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue } }
Write-Information "RESULT: $(if ($failures.Count) { "FAIL ($($failures.Count))" } else { 'PASS' })"
exit $(if ($failures.Count) { 1 } else { 0 })
