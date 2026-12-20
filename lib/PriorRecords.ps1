# Write-once prior-value records (design v1k sections 3.3 and 3.6). One record per object id; never overwritten.
Set-StrictMode -Version Latest

function Resolve-PriorRecordsDir {
    # The directory comes from the values file and must resolve OUTSIDE the repo working tree [J2-2].
    param([Parameter(Mandatory)][string] $Dir, [string] $RepoRoot = (Get-RepoRoot))
    $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine((Get-Location).Path, $Dir))
    $repo = [System.IO.Path]::GetFullPath($RepoRoot)
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $repoPrefix = $repo.TrimEnd($sep) + $sep
    $cmp = if ($IsWindows -or $IsMacOS) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    if ($full.TrimEnd($sep).Equals($repo.TrimEnd($sep), $cmp) -or $full.StartsWith($repoPrefix, $cmp)) {
        throw (New-Refusal 'prior-dir-inside-repo' "refused: prior_records_dir '$Dir' resolves inside the repository working tree ($repo); prior records never live in the repo")
    }
    return $full
}

function Get-PriorRecordPath {
    param([Parameter(Mandatory)][string] $Dir, [Parameter(Mandatory)][string] $ObjectId)
    if ($ObjectId -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') {
        throw (New-Refusal 'prior-id-invalid' "refused: object id '$ObjectId' is not a plain identifier")
    }
    return Join-Path $Dir "$ObjectId.json"
}

function Write-PriorRecord {
    # Writes prior/<id>.json once. An existing record is refused by name, whatever its content.
    param(
        [Parameter(Mandatory)][string] $Dir,
        [Parameter(Mandatory)][string] $ObjectId,
        [Parameter(Mandatory)] $Value,
        [string] $Source = 'graph'
    )
    $path = Get-PriorRecordPath -Dir $Dir -ObjectId $ObjectId
    if (Test-Path -LiteralPath $path) {
        throw (New-Refusal 'prior-record-exists' "refused: a prior record for '$ObjectId' already exists and is write-once ($path)")
    }
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
    $record = [ordered]@{
        object_id   = $ObjectId
        recorded_at = (Get-Date).ToUniversalTime().ToString('o')
        source      = $Source
        prior_value = $Value
    }
    # Create-new: a second writer racing us fails here instead of overwriting.
    $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)
    try {
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes(($record | ConvertTo-Json -Depth 32) + "`n")
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
    # Read back what was written (W3: the record is written first and read back before any change).
    $back = Read-JsonFile $path
    if ($back.object_id -ne $ObjectId) { throw "prior record read-back mismatch for $ObjectId" }
    return $path
}

function Get-PriorRecord {
    # Undo path: a missing record is a named refusal, never a default.
    param([Parameter(Mandatory)][string] $Dir, [Parameter(Mandatory)][string] $ObjectId)
    $path = Get-PriorRecordPath -Dir $Dir -ObjectId $ObjectId
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw (New-Refusal 'prior-record-missing' "refused: no prior record for '$ObjectId'; undo cannot restore a value it never recorded")
    }
    return Read-JsonFile $path
}
