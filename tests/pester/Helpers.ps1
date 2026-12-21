# Shared test setup. Dot-sourced from each *.Tests.ps1 BeforeAll.
Set-StrictMode -Version Latest

$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
$script:StampScript = Join-Path $script:RepoRoot 'stamp.ps1'
$script:FakeClients = Join-Path $PSScriptRoot 'fakes' 'Clients.ps1'

foreach ($libFile in 'Common', 'Values', 'Confirm', 'Freshness', 'PriorRecords', 'StateFirewall', 'Readback', 'Clients', 'TerraformArgs', 'CaReadback', 'Singletons', 'breakglass') {
    . (Join-Path $script:RepoRoot 'lib' "$libFile.ps1")
}
. $script:FakeClients

function New-TestWorld {
    # A temp dir OUTSIDE the repo holding: fake state, prior records, state dir, a values file and a fresh freshness record.
    param([string] $ProfileName = 'personal-research', [string] $Mode = 'CMMC')
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $root | Out-Null
    $fakeDir = Join-Path $root 'fake'
    $env:STAMP_FAKE_STATE_DIR = $fakeDir
    $env:STAMP_FAKE_CLIENTS = $script:FakeClients
    New-FakeState -Dir $fakeDir | Out-Null
    $catalog = Join-Path $script:RepoRoot 'data' 'catalog.json'
    $fresh = Join-Path $root 'freshness.json'
    [ordered]@{ reviewed_on = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd'); catalog_sha256 = (Get-FileHash -LiteralPath $catalog -Algorithm SHA256).Hash.ToLowerInvariant(); reviewer = 'example' } |
        ConvertTo-Json | Set-Content -LiteralPath $fresh -Encoding utf8
    $values = [ordered]@{
        profile               = $ProfileName
        mode                  = $Mode
        prior_records_dir     = (Join-Path $root 'prior')
        state_dir             = (Join-Path $root 'state')
        state_storage_account = 'ststampexample'
        freshness_record      = $fresh
    }
    $valuesPath = Join-Path $root 'values.json'
    $values | ConvertTo-Json | Set-Content -LiteralPath $valuesPath -Encoding utf8
    return [ordered]@{ root = $root; fake = $fakeDir; values = $valuesPath; valuesObject = $values; freshness = $fresh; prior = $values.prior_records_dir; state = $values.state_dir }
}

function Set-TestValues {
    param([Parameter(Mandatory)] $World, [Parameter(Mandatory)][hashtable] $Changes)
    $v = Get-Content -LiteralPath $World.values -Raw | ConvertFrom-Json -AsHashtable
    foreach ($k in $Changes.Keys) { $v[$k] = $Changes[$k] }
    $v | ConvertTo-Json | Set-Content -LiteralPath $World.values -Encoding utf8
}

function Edit-FakeState {
    param([Parameter(Mandatory)][scriptblock] $Edit)
    $s = Read-FakeState
    & $Edit $s
    Save-FakeState $s
}

function Invoke-Stamp {
    # Runs stamp.ps1 as its own process (the way the operator does), with optional typed lines on stdin.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Verb, [string] $Values, [string[]] $Typed = @(), [string] $WorkingDirectory = $script:RepoRoot, [string[]] $ExtraArgs = @())
    $pwsh = (Get-Process -Id $PID).Path
    $argList = @('-NoProfile', '-NonInteractive', '-File', $script:StampScript, $Verb)
    if ($Values) { $argList += @('-Values', $Values) }
    $argList += $ExtraArgs
    $stdin = ($Typed -join "`n") + "`n"
    Push-Location $WorkingDirectory
    try {
        $out = $stdin | & $pwsh @argList 2>&1 | ForEach-Object { "$_" -replace '\x1b\[[0-9;]*m', '' }   # colour codes stripped
        $code = $LASTEXITCODE
    } finally { Pop-Location }
    return [ordered]@{ exit = $code; output = ($out -join "`n"); lines = @($out) }
}

function Get-LatestReadback {
    param([Parameter(Mandatory)] $World)
    $path = Join-Path $World.state 'readback' 'readback-latest.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
}

$script:Typed = @{ domain = 'example.onmicrosoft.com'; tenant = '11111111-2222-3333-4444-555555555555' }

function New-StampClientsLiveForTest {
    # The live (not built) client set, built with the fake switch off, so tests can inspect its method surface.
    $saved = $env:STAMP_FAKE_CLIENTS
    try { $env:STAMP_FAKE_CLIENTS = $null; return New-StampClients } finally { $env:STAMP_FAKE_CLIENTS = $saved }
}
