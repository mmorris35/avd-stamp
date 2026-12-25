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

function Get-StampCommit {
    # The commit this copy of Stamp stands on, 12 characters, read from .git without starting git; '' when that is not known
    # (a copy without .git, a worktree). It says nothing about files somebody changed since.
    param([string] $Root = (Get-RepoRoot))
    try {
        $git = Join-Path $Root '.git'
        $head = ([System.IO.File]::ReadAllText((Join-Path $git 'HEAD'))).Trim()
        if ($head -match '^ref: (refs/[A-Za-z0-9._/-]+)$') {
            $ref = $Matches[1]
            $loose = Join-Path $git $ref
            if (Test-Path -LiteralPath $loose -PathType Leaf) { $head = ([System.IO.File]::ReadAllText($loose)).Trim() }
            else { $head = [string] (@(Get-Content -LiteralPath (Join-Path $git 'packed-refs') | Where-Object { $_ -cmatch "^[0-9a-f]{40} $([regex]::Escape($ref))$" })[0] -split ' ')[0] }
        }
        if ($head -cmatch '^[0-9a-f]{40}$') { return $head.Substring(0, 12) }
    } catch { Write-Verbose 'no commit to read' }
    return ''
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

function Copy-FileAccessRights {
    <#
      .SYNOPSIS
      A file that stands in for another, or beside it (the values file's copy), gets the same ACCESS RULES as the original: on Windows
      the discretionary access list with its protection from inheritance, on Unix the mode bits. Never the owner, the group
      or the audit rules: a file's owner can be one this user may not set (a values file made in an elevated window belongs to
      Administrators), and Set-Acl with a whole Get-Acl then fails for good. A new FileSecurity that is given the access
      section only is written with the access section only (.NET FileSystemSecurity persists the sections that changed).
      Copy-Item alone gives a new file the folder's rights.
    #>
    param([Parameter(Mandatory)][string] $From, [Parameter(Mandatory)][string] $To)
    if ($IsWindows) {
        $access = [System.Security.AccessControl.AccessControlSections]::Access
        $sddl = [System.IO.FileSystemAclExtensions]::GetAccessControl([System.IO.FileInfo]::new($From), $access).GetSecurityDescriptorSddlForm($access)
        $rules = [System.Security.AccessControl.FileSecurity]::new()
        $rules.SetSecurityDescriptorSddlForm($sddl, $access)
        [System.IO.FileSystemAclExtensions]::SetAccessControl([System.IO.FileInfo]::new($To), $rules)
    }
    else { [System.IO.File]::SetUnixFileMode($To, [System.IO.File]::GetUnixFileMode($From)) }
}

$script:KeptRecords = @{}   # path of a record -> the files this run kept beside it because it could not be replaced

function Write-WholeFile {
    # The text into the file, whole or not at all: beside it first, then in its place. A run that is killed in between leaves
    # the old file as it was, and nobody ever reads half of a record. On Windows a file somebody is reading can't be replaced
    # for that moment, so it is tried again (data/files.json waits). When that doesn't help, the text stays beside it under
    # another name and the refusal says where: the work it records is done and can't be done again. This run's next write of
    # the same record that works removes what this run kept, and only that: another run's file may hold what no record has.
    # The rights of a file that is there go over to the new one: somebody may have closed it further than its folder.
    # What a killed run left beside it is removed by the next write, when it is only half.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][AllowEmptyString()][string] $Text, [AllowNull()][int[]] $Waits)
    $new = "$Path.$PID.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp"
    foreach ($old in @(Get-ChildItem -Path "$([WildcardPattern]::Escape($Path)).*.tmp" -File -ErrorAction SilentlyContinue)) {
        if ($old.LastWriteTimeUtc -ge [datetime]::UtcNow.AddHours(-1)) { continue }
        $whole = $true
        try { $whole = $null -ne ([System.IO.File]::ReadAllText($old.FullName) | ConvertFrom-Json -AsHashtable -ErrorAction Stop) } catch { $whole = $_.Exception -is [System.Management.Automation.MethodInvocationException] }   # can't be read: leave it
        if (-not $whole) { Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue }
    }
    $kept = $null
    try {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { [System.IO.File]::WriteAllText($new, ''); Copy-FileAccessRights -From $Path -To $new }   # the rights first, then the text
        [System.IO.File]::WriteAllText($new, $Text, [System.Text.UTF8Encoding]::new($false))
        for ($try = 0; ; $try++) {
            try { [System.IO.File]::Move($new, $Path, $true); break }
            catch {
                $ex = $_.Exception
                while ($null -ne $ex.InnerException) { $ex = $ex.InnerException }
                if ($ex -isnot [System.IO.IOException] -and $ex -isnot [System.UnauthorizedAccessException]) { throw }
                if ($null -eq $Waits) { $Waits = @(foreach ($w in @((Get-StampData 'files').waits)) { @([int] $w.ms) * [int] $w.tries }) }   # read only when it is needed
                if ($try -lt $Waits.Count) { Start-Sleep -Milliseconds $Waits[$try]; continue }
                $kept = $new   # from here on nothing removes it, whatever fails next
                $rules = Get-StampData 'files'
                $name = "$Path.$PID$([string] $rules.kept_ending)"
                try { [System.IO.File]::Move($new, $name, $true); $kept = $name } catch { $null = $_ }   # that name is blocked too: it stays where it is
                $script:KeptRecords[$Path] = @(@($script:KeptRecords[$Path]) + $kept | Where-Object { $_ } | Select-Object -Unique)
                throw (New-Refusal 'record-not-written' ([string] $rules.not_written).Replace('{path}', $Path).Replace('{kept}', $kept).Replace('{name}', (Split-Path -Leaf $Path)).Replace('{error}', $ex.Message.TrimEnd('.')))
            }
        }
        foreach ($mine in @($script:KeptRecords[$Path] | Where-Object { $_ })) { Remove-Item -LiteralPath $mine -Force -ErrorAction SilentlyContinue }
        $script:KeptRecords.Remove($Path)
    } finally { if ($null -eq $kept -and (Test-Path -LiteralPath $new)) { Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue } }
}

function Write-JsonFile {
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)] $Value)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = $Value | ConvertTo-Json -Depth 32
    Write-WholeFile -Path $Path -Text ($json + "`n")
}

function Read-NewVersionRecord {
    # What the last look for a new version wrote into the state folder (stamp new-version, lib/clients/Releases.ps1):
    # @{ looked_utc (datetime, UTC); tag (text as GitHub wrote it, unchecked) }, or $null when there is none that can be read.
    # The ONE reader: the verb asks it how old the last look is, the page what it saw.
    param([Parameter(Mandatory)][string] $StateDir)
    $path = Join-Path $StateDir ([string] (Get-StampData 'live-clients').releases.record_file)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        $j = Read-JsonFile $path
        return @{ looked_utc = ([datetime] $j.looked_utc).ToUniversalTime(); tag = [string] $j.tag }
    } catch { return $null }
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

function Format-PersonTime {
    # The ONE way a stored time becomes the time a person sees: this PC's zone and this PC's kind of clock (12 or 24 hours),
    # with the day when it is not today or when -Day asks for it. Records and files keep UTC.
    param([Parameter(Mandatory)][datetime] $Time, [switch] $Day, [System.TimeZoneInfo] $Zone = [System.TimeZoneInfo]::Local, [datetime] $Now = [datetime]::UtcNow, [cultureinfo] $Culture = [cultureinfo]::CurrentCulture)
    $local = [System.TimeZoneInfo]::ConvertTimeFromUtc($Time.ToUniversalTime(), $Zone)
    $today = [System.TimeZoneInfo]::ConvertTimeFromUtc($Now.ToUniversalTime(), $Zone).Date
    $clock = $(if ($Culture.DateTimeFormat.ShortTimePattern -cmatch 't') { 'h:mm:ss tt' } else { 'HH:mm:ss' })
    $form = $(if ($local.Year -ne $today.Year) { "ddd MMM d yyyy, $clock" } elseif ($Day -or $local.Date -ne $today) { "ddd MMM d, $clock" } else { $clock })
    return $local.ToString($form, [cultureinfo]::InvariantCulture)   # plain spaces and English words, whatever the PC's language
}

function Convert-LineTimes {
    # A line for a person: every UTC time in it (2026-12-24T20:12:03Z) becomes that person's time. What only looks like a time
    # stays as it is: a log line never ends a run.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Line)
    return [regex]::Replace($Line, '\b\d{4}-\d\d-\d\dT\d\d:\d\d(:\d\d(\.\d+)?)?Z', { param($m)
            $time = [datetime]::MinValue
            if ([datetime]::TryParse($m.Value, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref] $time)) { Format-PersonTime -Time $time } else { $m.Value } })
}

function Write-StampLog {
    # Run log lines go to the information stream, so they never mix with function output. The person sees local times; the
    # line kept for the run bundle has them in UTC.
    param([Parameter(Mandatory)][string] $Message)
    $now = [datetime]::UtcNow
    Write-Information -MessageData "[stamp $(Format-PersonTime -Time $now -Now $now)] $(Convert-LineTimes -Line $Message)" -InformationAction Continue
    if ($null -ne $script:StampLogSink) { $null = $script:StampLogSink.Add("[stamp $($now.ToString('HH:mm:ss'))Z] $Message") }   # an empty list is falsy: compare with null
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
    $names += , ([ordered]@{ kind = 'intune-compliance'; name = "$prefix$($intune.updates.display_name)" })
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
