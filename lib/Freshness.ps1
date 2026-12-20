# Baseline-freshness gate (NEXT-BATCH 13:27 item 1): a dated review record, within N days, naming the committed catalog's sha.
Set-StrictMode -Version Latest

function Get-CommittedCatalogSha {
    $cfg = Get-StampData 'freshness'
    $path = Join-Path (Get-RepoRoot) $cfg.catalog_path
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw (New-Refusal 'catalog-missing' "committed catalog not found at $($cfg.catalog_path)")
    }
    return Get-FileSha256 $path
}

function Test-FreshnessRecord {
    # Returns the record on success; throws a named refusal for missing, stale or wrong-sha records.
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string] $RecordPath,
        [datetime] $Now = (Get-Date).ToUniversalTime()
    )
    $cfg = Get-StampData 'freshness'
    $maxAge = [int] $cfg.max_age_days
    if ([string]::IsNullOrWhiteSpace($RecordPath) -or -not (Test-Path -LiteralPath $RecordPath -PathType Leaf)) {
        throw (New-Refusal 'freshness-missing' "refused: no freshness record at '$RecordPath' (a dated security review within $maxAge days is required before apply)")
    }
    $record = Read-JsonFile $RecordPath
    foreach ($key in 'reviewed_on', 'catalog_sha256') {
        if (-not $record.ContainsKey($key)) {
            throw (New-Refusal 'freshness-invalid' "refused: freshness record lacks '$key'")
        }
    }
    $reviewed = [datetime]::Parse([string] $record.reviewed_on, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    $ageDays = ($Now - $reviewed).TotalDays
    $skew = [int] $cfg.max_future_skew_days
    if ($ageDays -lt -$skew) {
        throw (New-Refusal 'freshness-future' ("refused: freshness record is dated in the future: reviewed {0} (more than {1} day(s) ahead of now)" -f $record.reviewed_on, $skew))
    }
    if ($ageDays -gt $maxAge) {
        throw (New-Refusal 'freshness-stale' ("refused: freshness record is stale: reviewed {0} ({1:N0} days ago, limit {2} days)" -f $record.reviewed_on, [math]::Floor($ageDays), $maxAge))
    }
    $committed = Get-CommittedCatalogSha
    $named = ([string] $record.catalog_sha256).ToLowerInvariant()
    if ($named -ne $committed) {
        throw (New-Refusal 'freshness-wrong-sha' "refused: freshness record names catalog sha $named but the committed catalog is $committed")
    }
    return $record
}
