#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Moves and targeted stages, with REAL terraform (the pinned CLI, terraform_data and the pinned hashicorp/local provider, a
  local state; no sign-in; only `terraform init` uses the network), through the live client's own stage function.
.DESCRIPTION
  Terraform refuses every plan with -target while the state holds a resource whose address changed in the code outside those
  targets (live 2026-12-23: stamp apply stopped in stage ca). The offline tests planned without targets and never saw it.
  Each case builds a state with an old configuration, changes the code (a moved block to a for_each key, a count added, a
  count removed, and an output that reads a key only the new code has), and runs a targeted stage of one module that did not move:
    apply      the stage changes its own module only; the moved resources keep their ids, under the new addresses
    destroy    the stage of undo, on a state with pending moves: only its own module goes
    again      a second targeted stage needs no settling any more
    gone       a moved resource that no longer exists and that the new code does not want either (a registration token that
               ran out): only the plan's drift names it
    refused    a rule of the new code (a precondition) refuses the plan that lists the moves: undo's destroy stage still
               goes, because the refused plan's file names them; twin: without reading that file it is refused
    unlisted   moves pending AND a replace the plan on record does not list: the moves are written, then the stage stops
               (plan-changed) and nothing is replaced; listed, it goes on
    halfway    the settling stopped after its first address: the next run writes the rest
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
resource "local_file" "token" {
  filename = "${path.root}/token"
  content  = "made up"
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
variable "token" { default = 1 }
resource "local_file" "token" {
  count    = var.token
  filename = "${path.root}/token"
  content  = "made up"
}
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
    Set-Content -LiteralPath (Join-Path $root 'main.tf') -Value "terraform {`n  required_providers {`n    local = {`n      source  = `"hashicorp/local`"`n      version = `"= 2.9.1`"`n    }`n  }`n}`nmodule `"first`" { source = `"./first`" }`nmodule `"moved`" { source = `"./moved`" }"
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
    # -Planned: the deletes and replaces the plan on record lists (none unless given). A destroy stage is undo's own.
    param([string] $Root, [string[]] $StageArguments, [object[]] $Planned = @())
    $client = [pscustomobject]@{ Binary = $script:terraform; RootDir = $Root; Runner = { param($StartInfo) $r = Invoke-TerraformProcess -StartInfo $StartInfo; if ($script:dropPlan -and $r.exit -ne 0) { Get-ChildItem -LiteralPath $StartInfo.WorkingDirectory -Filter 'moves-*' | Remove-Item -Force }; $r } }
    return (Invoke-TerraformStage -Client $client -StageName 'first' -StageArguments $StageArguments -Environment (Get-TerraformBaseEnvironment) -Secrets @() -RunDir $Root -ApplyIt -Destroying:($StageArguments[0] -eq 'destroy') -Planned $Planned)
}

$script:dropPlan = $false
function Get-StageRefusal {
    param([string] $Root, [string[]] $StageArguments, [object[]] $Planned = @())
    try { $null = Invoke-Stage $Root $StageArguments $Planned; return '' }
    catch { $ex = $_.Exception; while ($ex -isnot [StampRefusal] -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }; return $(if ($ex -is [StampRefusal]) { [string] $ex.Reason } else { "error: $($ex.Message)" }) }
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
    Assert-Case ((@($after.Keys | Sort-Object) -join ' ') -ceq 'module.first.x module.moved.counted[0] module.moved.keyed[full] module.moved.plain module.moved.token[0]') "apply: the state holds the new addresses ($(@($after.Keys) -join ' '))"
    Assert-Case ($after['module.moved.counted[0]'] -ceq $before['module.moved.counted'] -and $after['module.moved.keyed[full]'] -ceq $before['module.moved.keyed'] -and $after['module.moved.plain'] -ceq $before['module.moved.plain[0]']) 'apply: every moved resource keeps its id (nothing was made again)'
    $serial = [int] (Get-Content -LiteralPath (Join-Path $root 'terraform.tfstate') -Raw | ConvertFrom-Json).serial
    $r = Invoke-Stage $root $applyStage
    Assert-Case ([int] $r.resources_planned -eq 0 -and [int] (Get-Content -LiteralPath (Join-Path $root 'terraform.tfstate') -Raw | ConvertFrom-Json).serial -eq $serial) 'again: a second targeted stage has nothing to do and writes nothing'

    $root = New-MovedRoot; $roots += $root
    $before = Get-StateIds $root
    $r = Invoke-Stage $root $destroyStage
    $after = Get-StateIds $root
    Assert-Case (@($r.changes | ForEach-Object { "$($_.address) $($_.action)" }) -join ',' -ceq 'module.first.terraform_data.x delete' -and $after.Count -eq 4 -and $after['module.moved.plain'] -ceq $before['module.moved.plain[0]']) 'destroy: only the targeted module goes, the moved resources stay'

    foreach ($case in @(@{ stage = $applyStage; what = 'apply'; want = 'module.first.terraform_data.x update' }, @{ stage = $destroyStage; what = 'undo'; want = 'module.first.terraform_data.x delete' })) {
        $root = New-MovedRoot; $roots += $root
        Remove-Item -LiteralPath (Join-Path $root 'token') -Force
        (Get-Content -LiteralPath (Join-Path $root 'moved' 'main.tf') -Raw).Replace('variable "token" { default = 1 }', 'variable "token" { default = 0 }') | Set-Content -LiteralPath (Join-Path $root 'moved' 'main.tf')
        $r = Invoke-Stage $root $case.stage
        Assert-Case (@($r.changes | ForEach-Object { "$($_.address) $($_.action)" }) -join ',' -ceq $case.want) "gone ($($case.what)): a moved resource that is gone and not wanted any more does not stop the stage"
    }

    $rule = "`nlocals { answer = `"no`" }`nresource `"terraform_data`" `"rule`" {`n  input = `"r`"`n  lifecycle {`n    precondition {`n      condition     = local.answer == `"yes`"`n      error_message = `"a rule of the code refuses`"`n    }`n  }`n}"
    $root = New-MovedRoot; $roots += $root
    Add-Content -LiteralPath (Join-Path $root 'moved' 'main.tf') -Value $rule
    $r = Invoke-Stage $root $destroyStage
    Assert-Case (@($r.changes | ForEach-Object { "$($_.address) $($_.action)" }) -join ',' -ceq 'module.first.terraform_data.x delete' -and (Get-StateIds $root).Count -eq 4) 'refused: undo''s stage goes although a rule refuses the plan that lists the moves'
    $root = New-MovedRoot; $roots += $root
    Add-Content -LiteralPath (Join-Path $root 'moved' 'main.tf') -Value $rule
    $script:dropPlan = $true
    Assert-Case ((Get-StageRefusal $root $destroyStage) -ceq 'terraform-moves-list-failed') 'twin: with the refused plan''s file taken away the stage is refused by name'
    $script:dropPlan = $false

    $root = New-MovedRoot; $roots += $root
    Set-Content -LiteralPath (Join-Path $root 'first' 'main.tf') -Value 'resource "terraform_data" "x" { triggers_replace = "changed" }'
    $before = Get-StateIds $root
    Assert-Case ((Get-StageRefusal $root $applyStage) -ceq 'plan-changed') 'unlisted: with moves pending, a replace that the plan on record does not list still stops the stage'
    $after = Get-StateIds $root
    Assert-Case ($after['module.first.x'] -ceq $before['module.first.x'] -and $after.Contains('module.moved.keyed[full]')) 'unlisted: nothing was replaced; the new addresses are in the state'
    $null = Invoke-Stage $root $applyStage @([ordered]@{ address = 'module.first.terraform_data.x'; action = 'replace' })
    Assert-Case ((Get-StateIds $root)['module.first.x'] -cne $before['module.first.x']) 'unlisted, twin: listed, the replace goes on'

    $root = New-MovedRoot; $roots += $root
    & $terraform "-chdir=$root" state mv 'module.moved.terraform_data.counted' 'module.moved.terraform_data.counted[0]' | Out-Null
    $r = Invoke-Stage $root $applyStage
    Assert-Case ((@((Get-StateIds $root).Keys | Sort-Object) -join ' ') -ceq 'module.first.x module.moved.counted[0] module.moved.keyed[full] module.moved.plain module.moved.token[0]') 'halfway: the next run writes the addresses that are left'

    # Twin: a refresh-only apply instead (the first design): the output of the new code stops it.
    $root = New-MovedRoot; $roots += $root
    $out = (& $terraform "-chdir=$root" apply -refresh-only -input=false -no-color -auto-approve 2>&1 | Out-String)
    Assert-Case ($LASTEXITCODE -ne 0 -and $out.Contains('Invalid index')) 'twin: a refresh-only apply cannot settle this state'

    # Twin: the settling step taken out.
    $root = New-MovedRoot; $roots += $root
    function Invoke-TerraformSettleMoves { Write-Information 'twin: no settling' }
    Assert-Case ((Get-StageRefusal $root $applyStage) -ceq 'terraform-moves-pending') 'twin: without the settling step the stage is refused with the error of the live run'
} finally { foreach ($r in $roots) { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue } }
Write-Information "RESULT: $(if ($failures.Count) { "FAIL ($($failures.Count))" } else { 'PASS' })"
exit $(if ($failures.Count) { 1 } else { 0 })
