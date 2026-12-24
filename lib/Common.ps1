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

function Start-StampProgress {
    # C1 (stamp.ps1 -Progress <file>): from here every Write-StampProgress call appends one JSON line to this file.
    param([Parameter(Mandatory)][string] $Path)
    $script:StampProgressPath = [System.IO.Path]::GetFullPath($Path)
    $script:StampProgressWarned = $false
}

function Stop-StampProgress { $script:StampProgressPath = $null }

function Test-StampProgress { return [bool] (Get-Variable -Name StampProgressPath -Scope Script -ValueOnly -ErrorAction SilentlyContinue) }

function Write-StampProgress {
    # One progress event, one JSON object on one line: utc, kind, id, state, seconds, then the optional fields in -More
    # (data/terraform.json progress names every kind, state and optional field). Without -Progress this does nothing.
    # C4: a file that cannot be written is one warning in the log and never stops a run; the next event is tried again.
    param([Parameter(Mandatory)][string] $Kind, [Parameter(Mandatory)][string] $Id, [Parameter(Mandatory)][string] $State, [double] $Seconds = 0, [System.Collections.IDictionary] $More)
    if (-not (Test-StampProgress)) { return }
    $row = [ordered]@{ utc = (Get-Date).ToUniversalTime().ToString('o'); kind = $Kind; id = $Id; state = $State; seconds = [math]::Round($Seconds, 1) }
    if ($null -ne $More) { foreach ($k in @($More.Keys)) { $row[[string] $k] = $More[$k] } }
    try {
        $dir = Split-Path -Parent $script:StampProgressPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::AppendAllText($script:StampProgressPath, (($row | ConvertTo-Json -Compress -Depth 4) + "`n"), [System.Text.UTF8Encoding]::new($false))
    } catch {
        if (-not $script:StampProgressWarned) {
            $script:StampProgressWarned = $true
            Write-StampLog "WARNING: the progress file could not be written ($($_.Exception.GetType().Name)); the run goes on without it"
        }
    }
}

function Test-Guid {
    param([AllowNull()][AllowEmptyString()][string] $Value)
    $g = [guid]::Empty
    return [bool]($Value -and [guid]::TryParse($Value, [ref] $g))
}

function Get-StampDisplayNames {
    # Every display name the stamp would create, from the same data the modules render. Callers wrap the result in @().
    $prefix = "$((Get-StampData 'gates').name_conflicts.policy_prefix): "
    $ca = Get-StampData 'ca-templates'; $strength = Get-StampData 'auth-strength'; $intune = Get-StampData 'intune'
    $names = @()
    foreach ($k in ($ca.templates.Keys | Sort-Object)) { $names += , ([ordered]@{ kind = 'conditional-access-policy'; name = "$prefix$($ca.templates[$k].display_name)" }) }
    $names += , ([ordered]@{ kind = 'authentication-strength'; name = [string] $strength.display_name })
    $names += , ([ordered]@{ kind = 'intune-compliance'; name = "$prefix$($intune.compliance.display_name)" })
    foreach ($k in ($intune.settings_catalog.policies.Keys | Sort-Object)) { $names += , ([ordered]@{ kind = 'intune-catalog'; name = "$prefix$($intune.settings_catalog.policies[$k].name)" }) }
    return @($names)
}

function Test-StampPolicyName {
    # Whether a policy is the stamp's own: its name is EXACTLY one the data files define (Get-StampDisplayNames: data/ca-templates.json,
    # auth-strength.json, intune.json, the prefix in gates.json). The one ownership rule for plan, apply, enforce, read-back, undo and
    # verify-clean. A shared prefix is not enough: another tool's 'stamp: ...' policy stopped the first live apply (2026-12-22).
    param([Parameter(Mandatory)][string] $Kind, [AllowNull()][AllowEmptyString()][string] $Name)
    return (@(Get-StampDisplayNames | Where-Object { $_.kind -eq $Kind -and $_.name -ceq $Name }).Count -gt 0)
}
