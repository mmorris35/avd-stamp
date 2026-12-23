#!/usr/bin/env pwsh
<#
.SYNOPSIS
  The live-seam check (J8b check 5; review B1): the check that would have caught J1-J7 shipping every live client as a
  placeholder. Runs in CI on both wrapper legs and locally.
.DESCRIPTION
  ci/live-seam.ps1            the check (J10: marker-agnostic; J10b: markers, scan roots and the known-unbuilt list are data/live-seam.json):
    1. a case-insensitive grep for the data markers (`not built`, `NotBuilt`, `not-built`, `Stub:`) across the data scan roots
       (lib/, ops/, signers/, modules/, recursive, every file; stamp.ps1; cycle.ps1) finds 0 lines outside the data
       known-unbuilt list (the count is asserted; the list is printed with each entry's reason, and an entry whose file no
       longer carries a marker is a finding), and stamp.ps1 has no `exit 69` (the dispatcher's placeholder path is gone);
    2. smoke: with STAMP_FAKE_CLIENTS unset, `stamp.ps1 plan` with an example values file (documentation values, no stamp
       identity) runs the LIVE seam, reaches the first live call and refuses by name at SIGN-IN (exit 2, "cannot sign in"),
       never at "not built"; `stamp.ps1 bootstrap` with the same file reaches the operator's sign-in (az account show) and
       refuses by name there (exit 2, the refusal names az login or the Azure CLI), never at "not built".
  ci/live-seam.ps1 -Twin      the twins: (a) a copy of the tree gets a not-built client put back in place of the first live call;
    the same check against the copy must FAIL by name (count >= 1; the smoke names "not built yet"); (b) a second copy gets a
    `Stub:` line in a file the known-unbuilt list does not name; the check must FAIL naming that file; (c) (J11, N3) a third
    copy's known-unbuilt list names a file that carries no marker; the check must FAIL naming the stale entry. Exit 0 when all
    three twins fail as they should; 1 when the check would have let any through.
  J11 check 5: every known-unbuilt entry carries reason, detail and blocks (printed every run; a missing field is a finding),
    and data/live-seam.json deferred (decisions named rather than taken) is printed the same way.
  Exit 1 with one line per finding; 0 when clean. Nothing here touches a tenant: the refusal comes before any request.
#>
[CmdletBinding()]
param([switch] $Twin)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$pwsh = (Get-Process -Id $PID).Path
$marker = 'New-NotBuiltClient'   # what twin (a) puts back (its text carries 'NotBuilt' and 'not built yet', both caught below)
$stubLine = '# Stub: twin (b) of ci/live-seam.ps1'   # what twin (b) adds to a file outside the known-unbuilt list

function Get-LiveSeamRules {
    # data/live-seam.json of the tree under test (the twin copies carry their own).
    param([Parameter(Mandatory)][string] $Root)
    $rules = Get-Content -LiteralPath (Join-Path $Root 'data' 'live-seam.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 8
    foreach ($k in 'markers', 'scan', 'known_unbuilt', 'deferred') { if (-not $rules.ContainsKey($k) -or @($rules[$k]).Count -eq 0 -and $k -notin 'known_unbuilt', 'deferred') { throw "data/live-seam.json lacks '$k'" } }
    return $rules
}

function Get-MarkerPattern { param([Parameter(Mandatory)] $Rules) return ('(?i)' + (@($Rules.markers | ForEach-Object { [regex]::Escape([string] $_) }) -join '|')) }

function Get-NotBuiltHits {
    # Every file under the data scan roots (recursive) plus the listed files, any data marker, case-insensitive. Tests are not
    # scanned. Returns @{ hits = unlisted "path:line" strings; known = per known-unbuilt entry, its hit count; stale = entries with 0 hits }.
    param([Parameter(Mandatory)][string] $Root, [Parameter(Mandatory)] $Rules)
    $pattern = Get-MarkerPattern -Rules $Rules
    $files = @()
    foreach ($entry in @($Rules.scan)) {
        $p = Join-Path $Root ([string] $entry)
        if (Test-Path -LiteralPath $p -PathType Container) { $files += @(Get-ChildItem -LiteralPath $p -Recurse -File | ForEach-Object FullName) }
        elseif (Test-Path -LiteralPath $p -PathType Leaf) { $files += @((Get-Item -LiteralPath $p).FullName) }
    }
    $known = @{}
    foreach ($k in @($Rules.known_unbuilt)) { $known[[System.IO.Path]::GetFullPath((Join-Path $Root ([string] $k.path)))] = 0 }
    $hits = @()
    foreach ($f in $files) {
        $full = [System.IO.Path]::GetFullPath($f)
        $lines = @(Select-String -LiteralPath $f -Pattern $pattern)
        if ($known.ContainsKey($full)) { $known[$full] = $lines.Count; continue }
        foreach ($l in $lines) { $hits += "$($l.Path):$($l.LineNumber)" }
    }
    $stale = @(foreach ($k in @($Rules.known_unbuilt)) { if ($known[[System.IO.Path]::GetFullPath((Join-Path $Root ([string] $k.path)))] -eq 0) { [string] $k.path } })
    return [ordered]@{ hits = @($hits); known = $known; stale = @($stale) }
}

function Get-Exit69Hits {
    param([Parameter(Mandatory)][string] $Root)
    return @(Select-String -LiteralPath (Join-Path $Root 'stamp.ps1') -Pattern 'exit\s+69' | ForEach-Object { "stamp.ps1:$($_.LineNumber)" })
}

function Invoke-Smoke {
    # stamp.ps1 <verb> against an example values file with no stamp identity, fakes unset. Returns @{ exit; output }.
    param([Parameter(Mandatory)][string] $Root, [string] $Verb = 'plan')
    $world = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-live-seam-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $world | Out-Null
    try {
        $fresh = Join-Path $world 'freshness.json'
        [ordered]@{ reviewed_on = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd'); catalog_sha256 = (Get-FileHash -LiteralPath (Join-Path $Root 'data' 'catalog.json') -Algorithm SHA256).Hash.ToLowerInvariant(); reviewer = 'example' } | ConvertTo-Json | Set-Content -LiteralPath $fresh -Encoding utf8
        $values = Join-Path $world 'values.json'
        # Documentation values only (RFC 5737 / example ids). No client_id and no signer: the first live call must refuse at sign-in.
        [ordered]@{
            profile = 'personal-research'; mode = 'CMMC'; state_dir = (Join-Path $world 'state'); state_storage_account = 'ststampexample'; freshness_record = $fresh; allowed_ip_ranges = @('203.0.113.0/24')
            tenant_id = '11111111-2222-3333-4444-555555555555'; subscription_id = '44444444-4444-4444-4444-444444444444'
            stamp_admin_group_id = '22222222-2222-2222-2222-222222222222'; operator_user_object_id = '77777777-7777-7777-7777-777777777777'
            device_group_id = '33333333-3333-3333-3333-333333333333'; resource_group_name = 'rg-stamp-example'
            state_resource_group_name = 'rg-stamp-state-example'; location = 'eastus'
        } | ConvertTo-Json | Set-Content -LiteralPath $values -Encoding utf8
        $saved = $env:STAMP_FAKE_CLIENTS
        try {
            $env:STAMP_FAKE_CLIENTS = $null
            $out = "`n" | & $pwsh -NoProfile -NonInteractive -File (Join-Path $Root 'stamp.ps1') $Verb -Values $values 2>&1 | ForEach-Object { "$_" -replace '\x1b\[[0-9;]*m', '' }
            $code = $LASTEXITCODE
        } finally { $env:STAMP_FAKE_CLIENTS = $saved }
        return [ordered]@{ exit = $code; output = ($out -join "`n") }
    } finally { Remove-Item -LiteralPath $world -Recurse -Force -ErrorAction SilentlyContinue }
}

function Test-LiveSeam {
    # Returns the findings (strings) for one tree; empty means the seam is live end to end.
    param([Parameter(Mandatory)][string] $Root)
    $findings = @()
    $rules = Get-LiveSeamRules -Root $Root
    $scan = Get-NotBuiltHits -Root $Root -Rules $rules
    $hits = @($scan.hits)
    Write-Host "live-seam: marker hits ($(@($rules.markers) -join ', '); case-insensitive) in $(@($rules.scan) -join ', ') outside the known-unbuilt list = $($hits.Count) (must be 0)"
    foreach ($h in $hits) { $findings += "not-built client in the live tree: $h" }
    foreach ($k in @($rules.known_unbuilt)) {
        foreach ($field in 'path', 'reason', 'detail', 'blocks') { if (-not $k.ContainsKey($field) -or [string]::IsNullOrWhiteSpace([string] $k[$field])) { $findings += "known-unbuilt entry '$($k['path'])' lacks '$field' (data/live-seam.json: every entry carries reason, detail and blocks)" } }
        Write-Host "live-seam: known unbuilt (data/live-seam.json, printed, not counted): $($k['path']) [$($k['reason'])] $($k['detail']) BLOCKS: $($k['blocks'])"
    }
    foreach ($d in @($rules.deferred)) {
        foreach ($field in 'name', 'reason', 'detail', 'blocks') { if (-not $d.ContainsKey($field) -or [string]::IsNullOrWhiteSpace([string] $d[$field])) { $findings += "deferred entry '$($d['name'])' lacks '$field' (data/live-seam.json: every entry carries reason, detail and blocks)" } }
        Write-Host "live-seam: deferred (data/live-seam.json, a decision named, not a stub): $($d['name']) [$($d['reason'])] $($d['detail']) BLOCKS: $($d['blocks'])"
    }
    Write-Host "live-seam: known unbuilt $(@($rules.known_unbuilt).Count), deferred $(@($rules.deferred).Count), stale known-unbuilt entries $(@($scan.stale).Count) (must be 0)"
    foreach ($p in @($scan.stale)) { $findings += "known-unbuilt list names $p but the file carries no marker (stale entry; remove it from data/live-seam.json)" }
    $exit69 = @(Get-Exit69Hits -Root $Root)
    Write-Host "live-seam: 'exit 69' in stamp.ps1 = $($exit69.Count) (must be 0: no verb is a placeholder)"
    foreach ($h in $exit69) { $findings += "dispatcher placeholder exit path: $h" }
    $boot = Invoke-Smoke -Root $Root -Verb 'bootstrap'
    $bootSignIn = $boot.output -match 'az login|Azure CLI'
    $bootNotBuilt = $boot.output -match '(?i)not built'
    Write-Host "live-seam: smoke stamp bootstrap exit $($boot.exit) (must be 2); operator sign-in refusal = $bootSignIn; 'not built' = $bootNotBuilt (must be False)"
    if ($boot.exit -ne 2) { $findings += "smoke: stamp bootstrap exited $($boot.exit), not the named refusal 2" }
    if (-not $bootSignIn) { $findings += 'smoke: stamp bootstrap did not refuse at the operator''s sign-in by name' }
    if ($bootNotBuilt) { $findings += 'smoke: stamp bootstrap refused at a placeholder' }
    if ($boot.exit -ne 2 -or -not $bootSignIn -or $bootNotBuilt) { $boot.output -split "`n" | Select-Object -Last 6 | ForEach-Object { Write-Host "    $_" } }
    $smoke = Invoke-Smoke -Root $Root
    $live = $smoke.output -match 'clients live'
    $signIn = $smoke.output -match 'cannot sign in'
    $notBuilt = $smoke.output -match '(?i)not built'
    Write-Host "live-seam: smoke stamp plan exit $($smoke.exit) (must be 2); clients live = $live; sign-in refusal = $signIn; 'not built' = $notBuilt (must be False)"
    if ($smoke.exit -ne 2) { $findings += "smoke: stamp plan exited $($smoke.exit), not the named refusal 2" }
    if (-not $live) { $findings += 'smoke: stamp plan did not run the live seam (no "clients live" line)' }
    if (-not $signIn) { $findings += 'smoke: stamp plan did not refuse at sign-in by name' }
    if ($notBuilt) { $findings += 'smoke: stamp plan refused at a not-built client' }
    if ($findings.Count -gt 0 -and $smoke.exit -ne 2 -or $notBuilt -or -not $signIn) { $smoke.output -split "`n" | Select-Object -Last 6 | ForEach-Object { Write-Host "    $_" } }
    return $findings
}

if (-not $Twin) {
    $findings = @(Test-LiveSeam -Root $repo)
    foreach ($f in $findings) { Write-Host "live-seam: FINDING: $f" }
    if ($findings.Count -gt 0) { exit 1 }
    Write-Host 'live-seam: ok'
    exit 0
}

# The twin: a copy of the tracked tree with a not-built client in place of the first live call (J10: the bootstrap client, whose
# AccountShow is the first thing stamp bootstrap does and whose List is the first thing stamp plan does once the values file
# names a client_id). The check against the copy must fail by name: the count and a smoke naming the placeholder.
$copy = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-live-seam-twin-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $copy | Out-Null
try {
    Push-Location $repo
    try { $tracked = @(git ls-files) } finally { Pop-Location }
    foreach ($rel in $tracked) {
        $dest = Join-Path $copy $rel
        $dir = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Copy-Item -LiteralPath (Join-Path $repo $rel) -Destination $dest
    }
    $seam = Join-Path $copy 'lib' 'Clients.ps1'
    $text = Get-Content -LiteralPath $seam -Raw
    $liveArm = 'bootstrap = New-BootstrapClient -Transport $Transport -AzInvoker $AzInvoker -Sleeper $Sleeper -TokenProvider $az'   # J12: the shared operator provider
    if (-not $text.Contains($liveArm)) { Write-Host "live-seam twin: lib/Clients.ps1 no longer builds the bootstrap client as expected; update ci/live-seam.ps1"; exit 1 }
    $helper = @"
function $marker {
    param([Parameter(Mandatory)][string] `$Name, [Parameter(Mandatory)][string[]] `$Methods)
    `$client = [pscustomobject]@{ kind = 'live'; name = `$Name }
    foreach (`$m in `$Methods) { `$client | Add-Member -MemberType ScriptMethod -Name `$m -Value ([scriptblock]::Create("throw (New-Refusal 'not-built' 'not built yet: live `$Name client (`$m)')")) }
    return `$client
}
function New-StampClients {
"@
    $text = $text.Replace('function New-StampClients {', $helper).Replace($liveArm, "bootstrap = $marker -Name 'Bootstrap' -Methods 'Invoke', 'List', 'AccountShow'")
    Set-Content -LiteralPath $seam -Value $text -Encoding utf8 -NoNewline
    $findings = @(Test-LiveSeam -Root $copy)
    foreach ($f in $findings) { Write-Host "live-seam twin: finding (expected): $f" }
    $countNamed = @($findings | Where-Object { $_ -like 'not-built client in the live tree:*' }).Count
    $smokeNamed = @($findings | Where-Object { $_ -like 'smoke: stamp bootstrap refused at a placeholder' }).Count
    if ($countNamed -ge 1 -and $smokeNamed -eq 1) { Write-Host "live-seam twin (a): ok (the check failed by name: count $countNamed, smoke named 'not built')" }
    else { Write-Host "live-seam twin (a): FAILED: the check let a not-built client through (count findings $countNamed, smoke findings $smokeNamed)"; exit 1 }

    # Twin (b) (J10b check 5): the same copy, the client restored, and a `Stub:` line in a file the known-unbuilt list does not
    # name. The check must fail naming that file (the smoke stays green: the stub is a comment).
    Set-Content -LiteralPath $seam -Value (Get-Content -LiteralPath (Join-Path $repo 'lib' 'Clients.ps1') -Raw) -Encoding utf8 -NoNewline
    $stubbed = Join-Path $copy 'lib' 'Common.ps1'
    Add-Content -LiteralPath $stubbed -Value "`n$stubLine" -Encoding utf8
    $findings = @(Test-LiveSeam -Root $copy)
    foreach ($f in $findings) { Write-Host "live-seam twin (b): finding (expected): $f" }
    $stubNamed = @($findings | Where-Object { $_ -like 'not-built client in the live tree:*' -and $_ -like "*$(Join-Path 'lib' 'Common.ps1'):*" }).Count
    if ($stubNamed -eq 1 -and $findings.Count -eq 1) { Write-Host "live-seam twin (b): ok (the check failed by name: an unlisted 'Stub:' in lib/Common.ps1, 1 finding)" }
    else { Write-Host "live-seam twin (b): FAILED: an unlisted stub was not refused by name (stub findings $stubNamed of $($findings.Count))"; exit 1 }

    # Twin (c) (J11 check 5, N3): the stub line removed again, and the known-unbuilt list naming a file that carries no marker
    # (lib/Common.ps1). The check must fail naming the stale entry, and nothing else.
    Set-Content -LiteralPath $stubbed -Value (Get-Content -LiteralPath (Join-Path $repo 'lib' 'Common.ps1') -Raw) -Encoding utf8 -NoNewline
    $rulesPath = Join-Path $copy 'data' 'live-seam.json'
    $rules = Get-Content -LiteralPath $rulesPath -Raw | ConvertFrom-Json -AsHashtable -Depth 8
    $rules.known_unbuilt = @($rules.known_unbuilt) + @([ordered]@{ path = 'lib/Common.ps1'; reason = 'twin (c)'; detail = 'a stale entry: the file carries no marker'; blocks = 'nothing' })
    $rules | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $rulesPath -Encoding utf8
    $findings = @(Test-LiveSeam -Root $copy)
    foreach ($f in $findings) { Write-Host "live-seam twin (c): finding (expected): $f" }
    $staleNamed = @($findings | Where-Object { $_ -like 'known-unbuilt list names lib/Common.ps1 but the file carries no marker*' }).Count
    if ($staleNamed -eq 1 -and $findings.Count -eq 1) { Write-Host "live-seam twin (c): ok (the check failed by name: a stale known-unbuilt entry for lib/Common.ps1, 1 finding)"; exit 0 }
    Write-Host "live-seam twin (c): FAILED: a stale known-unbuilt entry was not refused by name (stale findings $staleNamed of $($findings.Count))"
    exit 1
} finally { Remove-Item -LiteralPath $copy -Recurse -Force -ErrorAction SilentlyContinue }
