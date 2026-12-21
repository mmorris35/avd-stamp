# The JSON read-back document: counts, ids and states only. Validated against readback.schema.json before it is written.
Set-StrictMode -Version Latest

function New-Readback {
    param([Parameter(Mandatory)][string] $Verb, [Parameter(Mandatory)][string] $RunId, [string] $Clients = 'live')
    return [ordered]@{
        schema_version = 1
        run_id         = $RunId
        verb           = $Verb
        clients        = $Clients
        started_utc    = (Get-Date).ToUniversalTime().ToString('o')
        finished_utc   = $null
        result         = 'running'
        refusal        = $null
        profile        = $null
        mode           = $null
        mode_change    = $null
        tenant_id      = $null
        state_network  = [ordered]@{ public_network_access = 'unknown'; stamp_rules_remaining = 0; leftover_rules_removed = 0 }
        counts         = [ordered]@{ resources_planned = 0; resources_changed = 0; prior_records_written = 0; prior_records_verified = 0; objects_left = 0; ca_policies_report_only = 0; ca_policies_not_report_only = 0; ca_policies_without_emergency_exclusion = 0; breakglass_members = 0; breakglass_accounts_created = 0 }
        objects        = @()
    }
}

function Test-ReadbackDocument {
    # Schema first, then a content scan: no '@' (UPNs, emails) and no bearer or JWT shapes anywhere in a string value.
    param([Parameter(Mandatory)][string] $Json, [string] $SchemaPath = (Join-Path (Get-RepoRoot) 'readback.schema.json'))
    $errors = $null
    $ok = Test-Json -Json $Json -SchemaFile $SchemaPath -ErrorAction SilentlyContinue -ErrorVariable errors
    if (-not $ok) {
        $detail = ($errors | ForEach-Object { $_.Exception.Message }) -join '; '
        throw (New-Refusal 'readback-schema' "read-back does not match readback.schema.json: $detail")
    }
    $doc = $Json | ConvertFrom-Json -AsHashtable -Depth 32
    $strings = [System.Collections.Generic.List[string]]::new()
    $walk = {
        param($node)
        if ($node -is [string]) { $strings.Add($node); return }
        if ($node -is [System.Collections.IDictionary]) { foreach ($v in $node.Values) { & $walk $v }; return }
        if ($node -is [System.Collections.IEnumerable]) { foreach ($v in $node) { & $walk $v } }
    }
    & $walk $doc
    foreach ($s in $strings) {
        if ($s -match '@') { throw (New-Refusal 'readback-content' "read-back holds an address-like value ('@'): only counts, ids and states are allowed") }
        if ($s -match '(?i)\bbearer\b|^eyJ[A-Za-z0-9_-]+\.') { throw (New-Refusal 'readback-content' 'read-back holds a token-like value') }
    }
    return $true
}

function Write-Readback {
    param(
        [Parameter(Mandatory)] $Readback,
        [Parameter(Mandatory)][string] $Dir,
        [Parameter(Mandatory)][string] $Result,
        [string] $Refusal
    )
    $Readback.finished_utc = (Get-Date).ToUniversalTime().ToString('o')
    $Readback.result = $Result
    $Readback.refusal = if ($Refusal) { $Refusal } else { $null }
    $Readback.objects = @($Readback.objects)
    $json = $Readback | ConvertTo-Json -Depth 32
    Test-ReadbackDocument -Json $json | Out-Null
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
    $path = Join-Path $Dir "readback-$($Readback.verb)-$($Readback.run_id).json"
    [System.IO.File]::WriteAllText($path, $json + "`n", [System.Text.UTF8Encoding]::new($false))
    Copy-Item -LiteralPath $path -Destination (Join-Path $Dir 'readback-latest.json') -Force
    return $path
}
