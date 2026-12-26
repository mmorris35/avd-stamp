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

function Test-PathInside {
    # Whether a path is a folder itself or lies below it. Both are whole paths. A folder whose name only starts the same
    # way is another one; capitals count where the system tells them apart.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Folder)
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $cmp = if ($IsWindows -or $IsMacOS) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    $inside = [System.IO.Path]::GetFullPath($Path).TrimEnd($sep) + $sep
    return $inside.StartsWith([System.IO.Path]::GetFullPath($Folder).TrimEnd($sep) + $sep, $cmp)
}

function Get-StampBuildFile {
    # What the build wrote into a copy of Stamp that was laid out for an installer (build/New-StampFolder.ps1): its version
    # and the whole commit, in the one file data/folder.json build names. $null: no such file, or one that does not hold both.
    param([string] $Root = (Get-RepoRoot))
    try {
        $rules = (Get-StampData 'folder').build
        $path = Join-Path $Root ([string] $rules.file)
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        $build = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json -AsHashtable
        if ($build -is [System.Collections.IDictionary] -and [string] $build['version'] -cmatch [string] $rules.version_pattern -and [string] $build['commit'] -cmatch [string] $rules.commit_pattern) { return $build }
    } catch { Write-Verbose 'no build file to read' }
    return $null
}

function Get-StampCommit {
    # The commit this copy of Stamp stands on, 12 characters; '' when that is not known. With a .git there, .git says it,
    # read without starting git ('' for a worktree, or a branch without a commit): a build file somebody forgot in a clone
    # never speaks. Without a .git, the build file says it (Get-StampBuildFile). It says nothing about files somebody
    # changed since.
    param([string] $Root = (Get-RepoRoot))
    $git = Join-Path $Root '.git'
    if (-not (Test-Path -LiteralPath $git)) {
        $build = Get-StampBuildFile -Root $Root
        if ($null -ne $build) { return ([string] $build['commit']).Substring(0, 12) }
        return ''
    }
    try {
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

function Get-StampVersion {
    # The version of this copy of Stamp, three numbers: the one function every place asks (the page, the look for a newer
    # one, every read-back). From the same place as the commit: with a .git there, the clone's own data/version.json;
    # without one, the build file, which the build filled from that same data/version.json.
    param([string] $Root = (Get-RepoRoot))
    if (-not (Test-Path -LiteralPath (Join-Path $Root '.git'))) {
        $build = Get-StampBuildFile -Root $Root
        if ($null -ne $build) { return [string] $build['version'] }
    }
    return [string] (Read-JsonFile (Join-Path $Root 'data' 'version.json')).version
}

function Enter-StampRunning {
    <#
      .SYNOPSIS
      Says to the whole PC that a Stamp runs, for as long as this process lives: a named mutex (data/folder.json running).
      An installer looks for it and changes no file of the program while it is there. stamp.ps1 and ui.ps1 both call this
      one function at their start and keep what it returns; nothing ever waits on the mutex or owns it: only that it
      exists counts, and it exists for as long as any process holds a handle on it. So several hold it at once: the
      server, each verb (also one whose server was killed), a verb in a terminal, and another Windows user's Stamp.
      First the one that exists is opened, asking for SYNCHRONIZE and nothing else; only when there is none, it is made,
      with full rights for this account and SYNCHRONIZE for everybody else, and no more. When another process was faster
      between the two, that one is opened. Only when it can neither be opened nor made, Stamp refuses by name and does
      not start. On macOS and Linux there is no installer and this does nothing ($null).
      Learn: https://learn.microsoft.com/dotnet/api/system.threading.mutexacl (Create, TryOpenExisting),
      https://learn.microsoft.com/windows/win32/sync/synchronization-object-security-and-access-rights (SYNCHRONIZE),
      https://learn.microsoft.com/windows/win32/termserv/kernel-object-namespaces (Global\).
    #>
    param([string] $Name)
    if (-not $IsWindows) { return $null }
    $rules = (Get-StampData 'folder')
    if (-not $Name) { $Name = [string] $rules.running.prefix + [string] $rules.upgrade_code }
    $why = ''
    # The classes live in an assembly of .NET that PowerShell loads only when it is asked for.
    try { Add-Type -AssemblyName 'System.Threading.AccessControl' } catch { Write-Verbose 'the type names find it by themselves' }
    foreach ($try in 1..([int] $rules.running.tries)) {
        try {
            $found = $null
            if ([System.Threading.MutexAcl]::TryOpenExisting($Name, [System.Security.AccessControl.MutexRights]::Synchronize, [ref] $found)) { return $found }
        } catch { $why = $_.Exception.GetBaseException().GetType().Name }
        try {
            $security = [System.Security.AccessControl.MutexSecurity]::new()
            $security.SetAccessRuleProtection($true, $false)
            $security.AddAccessRule([System.Security.AccessControl.MutexAccessRule]::new([System.Security.Principal.WindowsIdentity]::GetCurrent().User, [System.Security.AccessControl.MutexRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow))
            $security.AddAccessRule([System.Security.AccessControl.MutexAccessRule]::new([System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::WorldSid, $null), [System.Security.AccessControl.MutexRights]::Synchronize, [System.Security.AccessControl.AccessControlType]::Allow))
            $new = $false
            $made = [System.Threading.MutexAcl]::Create($false, $Name, [ref] $new, $security)
            if ($new) { return $made }
            # Another process made it between the two calls. This handle asks for more than SYNCHRONIZE; the next round
            # opens that one as everybody does.
            $made.Dispose()
        } catch { $why = $_.Exception.GetBaseException().GetType().Name }
    }
    throw (New-Refusal 'stamp-running-mark' ([string] $rules.running.refused).Replace('{error}', $why))
}

function Read-JsonFile {
    param([Parameter(Mandatory)][string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw (New-Refusal 'file-missing' "file not found: $Path")
    }
    $value = $null
    try { $value = Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable -Depth 32 }
    catch { throw (New-Refusal 'file-invalid' "not valid JSON: $Path ($($_.Exception.Message))") }
    # An empty file, and one full of zero bytes (what a power cut can leave), read as $null without an error. That is a
    # damaged file, never "there is nothing".
    if ($null -eq $value) { throw (New-Refusal 'file-invalid' "not valid JSON: $Path (the file is there and holds nothing)") }
    return $value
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
$script:RecordBase = @{}    # path of a record -> the fingerprint it had when this run last read or wrote it (Get-TextMark)

function Get-TextMark {
    # Twelve characters that name a text: which record a kept file was meant to replace.
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)
    return [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).Substring(0, 12).ToLowerInvariant()
}

function Write-WholeFile {
    # The text into the file, whole or not at all: beside it first, then in its place. A run that is killed in between leaves
    # the old file as it was, and nobody ever reads half of a record. On Windows a file somebody is reading can't be replaced
    # for that moment, so it is tried again (data/files.json waits). When that doesn't help, the text stays beside it under
    # another name and the refusal says where: the work it records is done and can't be done again. This run's next write of
    # the same record that works removes what this run kept, and only that: another run's file may hold what no record has.
    # The rights of a file that is there go over to the new one: somebody may have closed it further than its folder.
    # What a killed run left beside it is removed by the next write, when it is only half.
    # The name beside it says which record it was meant to replace: the one this run last read or wrote, not the one that
    # lies there when the write fails. Read-StampRecord goes by that, and by no clock.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][AllowEmptyString()][string] $Text, [AllowNull()][int[]] $Waits)
    $base = $(if ($script:RecordBase.ContainsKey($Path)) { [string] $script:RecordBase[$Path] } else { 'new' })
    $new = "$Path.$PID.$base.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp"
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Text)
    foreach ($old in @(Get-ChildItem -Path "$([WildcardPattern]::Escape($Path)).*.tmp" -File -ErrorAction SilentlyContinue)) {
        if ($old.LastWriteTimeUtc -ge [datetime]::UtcNow.AddHours(-1)) { continue }
        $whole = $true
        try { $whole = $null -ne ([System.IO.File]::ReadAllText($old.FullName) | ConvertFrom-Json -AsHashtable -ErrorAction Stop) } catch { $whole = $_.Exception -is [System.Management.Automation.MethodInvocationException] }   # can't be read: leave it
        if (-not $whole) { Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue }
    }
    $kept = $null
    try {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { [System.IO.File]::WriteAllText($new, ''); Copy-FileAccessRights -From $Path -To $new }   # the rights first, then the text
        $file = [System.IO.File]::Open($new, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
        try { $file.Write($bytes, 0, $bytes.Length); $file.Flush($true) } finally { $file.Dispose() }   # on the disk, not only on its way: a power cut after the move would leave zeros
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
                $name = "$Path.$PID.$base$([string] $rules.kept_ending)"
                try { [System.IO.File]::Move($new, $name, $true); $kept = $name } catch { $null = $_ }   # that name is blocked too: it stays where it is
                $script:KeptRecords[$Path] = @(@($script:KeptRecords[$Path]) + $kept | Where-Object { $_ } | Select-Object -Unique)
                throw (New-Refusal 'record-not-written' ([string] $rules.not_written).Replace('{path}', $Path).Replace('{kept}', $kept).Replace('{name}', (Split-Path -Leaf $Path)).Replace('{error}', $ex.Message.TrimEnd('.')))
            }
        }
        foreach ($mine in @($script:KeptRecords[$Path] | Where-Object { $_ })) { Remove-Item -LiteralPath $mine -Force -ErrorAction SilentlyContinue }
        $script:KeptRecords.Remove($Path)
        $script:RecordBase[$Path] = Get-TextMark -Bytes $bytes
    } finally { if ($null -eq $kept -and (Test-Path -LiteralPath $new)) { Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue } }
}

function Write-JsonFile {
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)] $Value)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = $Value | ConvertTo-Json -Depth 32
    Write-WholeFile -Path $Path -Text ($json + "`n")
}

function Read-RecordFile {
    # One file as @{ path; whole; record; mark; bytes }: a record is whole when it reads as an object. $null when it can't be
    # read now: another program holds it, or it has just gone. Tried again for as long as data/files.json read_waits says.
    param([Parameter(Mandatory)][string] $Path, [AllowNull()][int[]] $Waits)
    $bytes = $null
    if ($null -eq $Waits) { $Waits = @(foreach ($w in @((Get-StampData 'files').read_waits)) { @([int] $w.ms) * [int] $w.tries }) }
    for ($try = 0; ; $try++) {
        try { $bytes = [System.IO.File]::ReadAllBytes($Path); break }
        catch { if ($try -ge $Waits.Count -or -not (Test-Path -LiteralPath $Path)) { return $null }; Start-Sleep -Milliseconds $Waits[$try] }
    }
    $value = $null
    try { $value = [System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json -AsHashtable -Depth 32 -ErrorAction Stop } catch { Write-Debug 'not whole' }
    return @{ path = $Path; whole = ($value -is [System.Collections.IDictionary]); record = $value; mark = (Get-TextMark -Bytes $bytes); bytes = $bytes }
}

function Get-KeptRecordFiles {
    # The files that lie beside a record because a run could not put them in its place, or was killed before it did:
    # <record>.<run>.<the record it was meant to replace><kept_ending>, or the same with .tmp. Callers wrap in @().
    param([Parameter(Mandatory)][string] $Path)
    $ending = [regex]::Escape([string] (Get-StampData 'files').kept_ending)
    $shape = '^' + [regex]::Escape((Split-Path -Leaf $Path)) + '\.\d+(\.(?<base>[0-9a-f]{12}|new))?(' + $ending + '|\.[0-9a-f]{8}\.tmp)$'
    foreach ($f in @(Get-ChildItem -LiteralPath (Split-Path -Parent $Path) -File -ErrorAction SilentlyContinue)) {
        if ($f.Name -cmatch $shape) { @{ path = $f.FullName; base = $(if ($Matches.ContainsKey('base')) { [string] $Matches['base'] } else { '' }); half_is_nothing = $f.Name.EndsWith('.tmp', [System.StringComparison]::Ordinal) } }
    }
}

function Read-StampRecord {
    <#
      .SYNOPSIS
      The stamp's current record (state_dir/current.json), and whether it is the latest. The ONE reader: every verb and the page.
      @{ state; record; path; kept }. state:
        none      there is no record and nothing beside it: nothing is stamped
        good      the record is whole and nothing newer lies beside it
        newer     a run could not put its record in place, and what it meant to replace is what lies there: record is the newer one
        unclear   files lie beside it and nothing says which is the latest; record is the one in its place, or $null
        damaged   the record is there, was read, and is no record; record is $null, whole names the kept files that are one
        held      the record is there and could not be opened: another program holds it. It says nothing about the record itself
      Changes nothing. Move-NewerRecord puts a newer one in its place.
    #>
    param([Parameter(Mandatory)][string] $StateDir, [AllowNull()][int[]] $Waits)
    $path = Join-Path $StateDir 'current.json'
    $out = [ordered]@{ state = 'none'; record = $null; path = $path; kept = @(); whole = @() }
    if (-not (Test-Path -LiteralPath $StateDir -PathType Container)) { return $out }
    $there = Test-Path -LiteralPath $path -PathType Leaf
    $now = $(if ($there) { Read-RecordFile -Path $path -Waits $Waits } else { $null })
    if ($there -and $null -eq $now) {
        if (Test-Path -LiteralPath $path -PathType Leaf) { $out.state = 'held'; return $out }
        $there = $false   # it went while it was read: an undo has just ended
    }
    $mark = $(if ($null -ne $now) { [string] $now.mark } else { 'new' })
    $script:RecordBase[$path] = $mark
    $kept = @(foreach ($k in @(Get-KeptRecordFiles -Path $path)) {
            $file = Read-RecordFile -Path $k.path -Waits $Waits
            if ($null -eq $file -or ($k.half_is_nothing -and -not $file.whole)) { continue }   # another run is writing it, or was killed in the middle
            if ($file.mark -ceq $mark) { continue }   # what it holds is in its place already
            $file['base'] = $k.base; $file
        })
    $out.kept = @($kept | ForEach-Object { [string] $_.path })
    $out.whole = @($kept | Where-Object { $_.whole } | ForEach-Object { [string] $_.path })
    if ($there -and -not $now.whole) { $out.state = 'damaged'; return $out }
    if ($there) { $out.record = $now.record }
    if ($kept.Count -eq 0) { if ($there) { $out.state = 'good' }; return $out }
    $texts = @($kept | ForEach-Object { [string] $_.mark } | Select-Object -Unique)
    if ($there -and $texts.Count -eq 1 -and $kept[0].whole -and @($kept | Where-Object { $_.base -cne $mark }).Count -eq 0) { $out.state = 'newer'; $out.record = $kept[0].record; return $out }
    $out.state = 'unclear'
    return $out
}

function Move-NewerRecord {
    # Puts the record of a run that could not write it in its place. The caller holds the run lock. Nothing newer: nothing happens.
    # From here on the kept files are this run's own: when this write fails too, the next one that works removes them.
    param([Parameter(Mandatory)][string] $StateDir)
    $read = Read-StampRecord -StateDir $StateDir   # again, now that no other run can change it
    if ($read.state -cne 'newer') { return $false }
    $text = [System.IO.File]::ReadAllText([string] $read.kept[0])
    $script:KeptRecords[$read.path] = @(@($script:KeptRecords[$read.path]) + @($read.kept) | Where-Object { $_ } | Select-Object -Unique)
    Write-WholeFile -Path $read.path -Text $text
    return $true
}

function Assert-RecordAsRead {
    # Under the run lock, before anything is done: the record must still be the one this run read. Between the two another run
    # can have ended (a build waits at its question for as long as a person does), and its record would be written over.
    param([Parameter(Mandatory)][string] $StateDir)
    $path = Join-Path $StateDir 'current.json'
    if (-not $script:RecordBase.ContainsKey($path)) { return }   # this verb has read none
    $now = $(if (Test-Path -LiteralPath $path -PathType Leaf) { Read-RecordFile -Path $path } else { @{ mark = 'new' } })
    if ($null -eq $now) { throw (New-Refusal 'record-held' (Get-RecordLine -Name 'held' -Read @{ path = $path; kept = @() })) }
    if ([string] $now.mark -cne [string] $script:RecordBase[$path]) { throw (New-Refusal 'record-changed' (Get-RecordLine -Name 'changed' -Read @{ path = $path; kept = @() })) }
}

function Remove-StampRecord {
    # Nothing is stamped any more. What lies beside the record goes first: left alone, it would speak of a desktop that is gone.
    param([Parameter(Mandatory)][string] $StateDir)
    $path = Join-Path $StateDir 'current.json'
    foreach ($k in @(Get-KeptRecordFiles -Path $path)) { Remove-Item -LiteralPath $k.path -Force }
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
}

function New-StandInRecord {
    # For the verbs that have to work without a record that can be read (undo first of all): it says what an apply always says,
    # that every setting of the tenant in data/singletons.json was recorded, and it takes the sign-in rules for enforced, so
    # that undo looks at them. Terraform's own state says what is destroyed, not this.
    param([Parameter(Mandatory)][string] $RunId)
    return @{ state = 'applied'; applied_run_id = $RunId; enforced = $true; changed_singletons = @((Get-StampData 'singletons').singletons.Values | ForEach-Object { [string] $_.object_id }) }
}

function Get-RecordLine {
    # What data says about a record that is not simply good: a line of the log, or a refusal's words.
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)] $Read)
    return ([string] (Get-StampData 'files').record.lines[$Name]).Replace('{path}', [string] $Read.path).Replace('{kept}', (@($Read.kept) -join ', ')).Replace('{name}', (Split-Path -Leaf ([string] $Read.path)))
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
