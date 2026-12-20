# Shared helpers. Dot-sourced by stamp.ps1 and the tests.
Set-StrictMode -Version Latest
$script:StampLogSink = $null

class StampRefusal : System.Exception {
    [string] $Reason
    StampRefusal([string] $reason, [string] $message) : base($message) { $this.Reason = $reason }
}

function New-Refusal {
    # A refusal is a named, expected stop: the message names the cause, the reason is a short machine-readable tag.
    param([Parameter(Mandatory)][string] $Reason, [Parameter(Mandatory)][string] $Message)
    return [StampRefusal]::new($Reason, $Message)
}

function Get-RepoRoot {
    # The repository root is the directory holding stamp.ps1 (lib/ sits beside it).
    return (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
}

function Read-JsonFile {
    param([Parameter(Mandatory)][string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw (New-Refusal 'file-missing' "file not found: $Path")
    }
    try {
        return Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable -Depth 32
    } catch [StampRefusal] { throw } catch {
        throw (New-Refusal 'file-invalid' "not valid JSON: $Path ($($_.Exception.Message))")
    }
}

function Write-JsonFile {
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)] $Value)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = $Value | ConvertTo-Json -Depth 32
    [System.IO.File]::WriteAllText($Path, $json + "`n", [System.Text.UTF8Encoding]::new($false))
}

function Get-StampData {
    # Loads one data file from data/ by its base name (for example 'profiles').
    param([Parameter(Mandatory)][string] $Name)
    return Read-JsonFile (Join-Path (Get-RepoRoot) 'data' "$Name.json")
}

function Get-FileSha256 {
    param([Parameter(Mandatory)][string] $Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Write-StampLog {
    # Run log lines go to the information stream, so they never mix with function output.
    param([Parameter(Mandatory)][string] $Message)
    $line = "[stamp $((Get-Date).ToUniversalTime().ToString('HH:mm:ss'))Z] $Message"
    Write-Information -MessageData $line -InformationAction Continue
    if ($null -ne $script:StampLogSink) { $null = $script:StampLogSink.Add($line) }   # an empty list is falsy: compare with null
}

function Start-StampLogCapture { $script:StampLogSink = [System.Collections.Generic.List[string]]::new() }
function Get-StampLogLines {
    # Callers wrap this in @(): a one-item result unrolls to a bare string through the pipeline.
    if ($null -ne $script:StampLogSink) { return @($script:StampLogSink) }
    return @()
}

function Test-Guid {
    param([AllowNull()][AllowEmptyString()][string] $Value)
    $g = [guid]::Empty
    return [bool]($Value -and [guid]::TryParse($Value, [ref] $g))
}
