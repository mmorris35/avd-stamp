# The programs the stamp needs and does not ship: Terraform and the Azure CLI (stamp tools; data/tools.json, the only
# list). Three things live here:
# - which copy of a tool a verb uses (Get-StampToolPath, the ONE function, for every verb): the full path the values file
#   names, then the stamp's own folder, then PATH;
# - what is there (Get-StampToolStatus): right, another version, or missing;
# - the fetch (Save-StampTool): one GET through lib/clients/Http.ps1 Save-LiveFile, the one transport, with no token; the
#   archive's size and sha256 first, then unpacked into a new folder, then the folder gets its name. Nothing is put on PATH
#   and no administrator is asked. The files of a tool are checked as one archive when they arrive, not at each start.
# Every address, size, sha256, name, wait and word is data; nothing here is tuned in code.
Set-StrictMode -Version Latest

function Get-ToolRules {
    # data/tools.json, read once per process.
    if (-not (Get-Variable -Name ToolRules -Scope Script -ErrorAction SilentlyContinue) -or $null -eq $script:ToolRules) { $script:ToolRules = Get-StampData 'tools' }
    return $script:ToolRules
}

function Set-StampToolValues {
    # The values file of this run, for the lookups that have no other way to it (the az process is started deep inside the
    # token provider). Set once by New-StampClients.
    param([AllowNull()][hashtable] $Values)
    $script:ToolValues = $(if ($null -eq $Values) { @{} } else { $Values })
}

function Get-StampToolValues {
    if (-not (Get-Variable -Name ToolValues -Scope Script -ErrorAction SilentlyContinue) -or $null -eq $script:ToolValues) { return @{} }
    return $script:ToolValues
}

function Get-ToolDataValue {
    # A value another data file owns ({ data; path }): Terraform's version has one owner, data/terraform.json.
    param([Parameter(Mandatory)] $From)
    $node = Get-StampData ([string] $From.data)
    foreach ($key in @($From.path)) { $node = $node[[string] $key] }
    return $node
}

function Get-StampToolRow {
    # One tool of data/tools.json with everything filled in: its version, the archive's address, size and sha256 for that
    # version (listed = $false when the list has none), the program inside, the values key and the name on PATH.
    param([Parameter(Mandatory)][string] $Name)
    $rules = Get-ToolRules
    if (-not $rules.tools.ContainsKey($Name)) { throw (New-Refusal 'tool-unknown' "refused: data/tools.json has no tool '$Name'") }
    $row = $rules.tools[$Name]
    $pick = { param($key) if ($row.ContainsKey("${key}_from")) { Get-ToolDataValue -From $row["${key}_from"] } else { $row[$key] } }
    $version = [string] (& $pick 'version')
    $address = ([string] $row.address).Replace('{version}', $version)
    $archive = $(if ($row.archives.ContainsKey($version)) { $row.archives[$version] } else { $null })
    return [ordered]@{
        name = $Name; label = [string] $row.label; from = [string] $row.from; licence = [string] $row.licence; version = $version
        address = $address; host = ([uri] $address).DnsSafeHost; listed = ($null -ne $archive)
        size = $(if ($null -ne $archive) { [long] $archive.size } else { [long] 0 }); sha256 = $(if ($null -ne $archive) { ([string] $archive.sha256).ToLowerInvariant() } else { '' })
        program = @($row.program | ForEach-Object { [string] $_ }); values_key = [string] (& $pick 'values_key'); path_name = [string] $(if (-not $IsWindows -and $row.ContainsKey('path_name_elsewhere')) { $row.path_name_elsewhere } else { & $pick 'path_name' })
        other_version = [string] $row.other_version; missing_refusal = [string] $row.missing_refusal
    }
}

function Get-StampToolNames { return @((Get-ToolRules).tools.Keys | ForEach-Object { [string] $_ }) }

function Test-StampToolsSystem {
    # Whether data/tools.json's archives are programs for this system (Windows, 64-bit Intel or AMD).
    param([string] $Os = $(if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' }), [string] $Architecture = [string] [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)
    $want = (Get-ToolRules).system
    return ($Os -ceq [string] $want.os -and $Architecture -ieq [string] $want.architecture)
}

function Get-StampToolsFolder {
    # The stamp's own folder for fetched tools: data/tools.json folder under this account's local application data.
    $base = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData, [Environment+SpecialFolderOption]::DoNotVerify)
    if ([string]::IsNullOrWhiteSpace($base)) { throw (New-Refusal 'tools-folder' 'refused: this account has no folder for application data, so the stamp has no place of its own for its tools') }
    return [System.IO.Path]::Combine([string[]] (@($base) + @((Get-ToolRules).folder)))
}

function Get-StampToolHome {
    # Where one tool in its listed version lies in the stamp's own folder: <folder>/<name>-<version>.
    param([Parameter(Mandatory)] $Row, [Parameter(Mandatory)][string] $Folder)
    return (Join-Path $Folder "$($Row.name)-$($Row.version)")
}

function Get-StampToolPath {
    <#
      .SYNOPSIS
      Which copy of a tool is used, for every verb (D3): the full path the values file names, if it names one; then the
      stamp's own folder; then PATH. @{ path; source }: source is 'values', 'own' or 'path'; path is $null when there is
      none. A values file that names a file that is not there refuses by the tool's own name (terraform-missing,
      az-cli-missing): a path somebody wrote down is never passed over in silence.
    #>
    param([Parameter(Mandatory)][string] $Name, [AllowNull()][hashtable] $Values, [string] $Folder)
    $row = Get-StampToolRow -Name $Name
    $sources = (Get-ToolRules).sources
    if ($null -eq $Values) { $Values = Get-StampToolValues }
    $key = [string] $row.values_key
    if ($key -and $Values.ContainsKey($key) -and -not [string]::IsNullOrWhiteSpace([string] $Values[$key])) {
        $given = [string] $Values[$key]
        if (-not (Test-Path -LiteralPath $given -PathType Leaf)) { throw (New-Refusal ([string] $row.missing_refusal) "refused: the values file's '$key' names no file: $given") }
        return [ordered]@{ path = (Resolve-Path -LiteralPath $given).Path; source = [string] $sources.values }
    }
    if (-not $Folder) { $Folder = Get-StampToolsFolder }
    $own = [System.IO.Path]::Combine([string[]] (@((Get-StampToolHome -Row $row -Folder $Folder)) + @($row.program)))
    if (Test-Path -LiteralPath $own -PathType Leaf) { return [ordered]@{ path = $own; source = [string] $sources.own } }
    $cmd = @(Get-Command -Name ([string] $row.path_name) -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($cmd.Count -gt 0) { return [ordered]@{ path = [string] $cmd[0].Source; source = [string] $sources.path } }
    return [ordered]@{ path = $null; source = '' }
}

function Invoke-ToolProcess {
    # One short run of a tool (its version): exit code, stdout, stderr. No shell.
    param([Parameter(Mandatory)][System.Diagnostics.ProcessStartInfo] $StartInfo)
    $StartInfo.UseShellExecute = $false; $StartInfo.RedirectStandardOutput = $true; $StartInfo.RedirectStandardError = $true; $StartInfo.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::new()
    $p.StartInfo = $StartInfo
    try {
        $null = $p.Start()
        if ($StartInfo.RedirectStandardInput) { $p.StandardInput.Close() }
        $err = $p.StandardError.ReadToEndAsync()
        $out = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        return [ordered]@{ exit = [int] $p.ExitCode; stdout = $out; stderr = [string] $err.GetAwaiter().GetResult() }
    } finally { $p.Dispose() }
}

function Get-StampToolVersion {
    # The version a copy of a tool says it is, by asking it: `terraform version -json` (data/terraform.json cli) or
    # `az version --output json` (data/tools.json). '' when it did not say. An error at the start (the file is no program,
    # or this PC does not let it start) goes up to the caller as it is.
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][scriptblock] $Runner)
    if ($Name -ceq 'terraform') {
        $cli = (Get-TerraformRules).cli
        $si = [System.Diagnostics.ProcessStartInfo]::new($Path)
        foreach ($a in @($cli.version_arguments)) { $si.ArgumentList.Add([string] $a) }
        foreach ($k in @($cli.environment.Keys)) { $si.Environment[[string] $k] = [string] $cli.environment[$k] }
        $field = [string] $cli.version_field
    } else {
        $row = (Get-ToolRules).tools[$Name]
        $si = New-AzProcessStartInfo -Start (Resolve-AzCliStart -AzCmdPath $Path) -Arguments @($row.version_arguments | ForEach-Object { [string] $_ })
        $field = [string] $row.version_field
    }
    $r = & $Runner $si
    if ([int] $r.exit -ne 0) { return '' }
    try { return [string] (Get-LiveField (([string] $r.stdout) | ConvertFrom-Json -Depth 8) $field) } catch { return '' }
}

function Get-StampToolStatus {
    <#
      .SYNOPSIS
      What is there of one tool: @{ name; label; version (the listed one); state; found (the version it says, or '');
      source; path; needed }. state is data/tools.json states: right, other-version (also when it did not say its
      version) or missing. needed: whether the stamp can't work with what is there (a Terraform in another version is
      missing for us; an Azure CLI in another version is enough). A copy in the stamp's own folder is not started: its
      folder is named after the version, and its archive was checked when it arrived. A file the values file names and that is
      not there is missing with the source 'values': this look never refuses for it, and no fetch can help.
    #>
    param([Parameter(Mandatory)][string] $Name, [AllowNull()][hashtable] $Values, [string] $Folder, [Parameter(Mandatory)][scriptblock] $Runner)
    $rules = Get-ToolRules
    $row = Get-StampToolRow -Name $Name
    $out = [ordered]@{ name = $Name; label = [string] $row.label; version = [string] $row.version; state = [string] $rules.states.missing; found = ''; source = ''; path = $null; needed = $true }
    try { $at = Get-StampToolPath -Name $Name -Values $Values -Folder $Folder }
    catch {
        $ex = $_.Exception
        if ($ex -isnot [StampRefusal] -or [string] $ex.Reason -cne [string] $row.missing_refusal) { throw }
        $out.source = [string] $rules.sources.values
        return $out
    }
    if ($null -eq $at.path) { return $out }
    $out.source = [string] $at.source; $out.path = [string] $at.path
    if ([string] $at.source -ceq [string] $rules.sources.own) { $out.found = [string] $row.version }
    else { try { $out.found = Get-StampToolVersion -Name $Name -Path ([string] $at.path) -Runner $Runner } catch { $out.found = '' } }
    if ($out.found -ceq [string] $row.version) { $out.state = [string] $rules.states.right; $out.needed = $false }
    else { $out.state = [string] $rules.states.other; $out.needed = ([string] $row.other_version -cne 'enough' -or $out.found -ceq '') }
    return $out
}

function Get-ToolRefusalText {
    # The words of one refusal of stamp tools, from data (data/tools.json refusals), filled in.
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)] $Row, [hashtable] $Fill = @{})
    $text = [string] (Get-ToolRules).refusals[$Name]
    foreach ($k in 'label', 'version', 'host', 'size') { $text = $text.Replace("{$k}", [string] $Row[$k]) }
    $text = $text.Replace('{program}', (@($Row.program) -join '/'))
    foreach ($k in @($Fill.Keys)) { $text = $text.Replace("{$k}", [string] $Fill[$k]) }
    return $text
}

function Expand-StampToolArchive {
    # The archive into a NEW folder. Every entry's path is looked at first: one that leads out of the folder (.., a full
    # path, a drive) refuses the whole archive before a single file is written (tools-archive-path).
    param([Parameter(Mandatory)][string] $Archive, [Parameter(Mandatory)][string] $To, [Parameter(Mandatory)] $Row)
    $root = [System.IO.Path]::GetFullPath($To).TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        $targets = @(foreach ($e in $zip.Entries) {
                $name = ([string] $e.FullName).Replace('\', '/')
                $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $name.Replace('/', [System.IO.Path]::DirectorySeparatorChar)))
                if ($name.StartsWith('/') -or $name -match '(^|/)\.\.(/|$)' -or $name -match '^[A-Za-z]:' -or -not $full.StartsWith($root, [System.StringComparison]::Ordinal)) { throw (New-Refusal 'tools-archive-path' (Get-ToolRefusalText -Name 'tools-archive-path' -Row $Row)) }
                , @($e, $full, $name.EndsWith('/'))
            })
        $null = New-Item -ItemType Directory -Path $To
        foreach ($t in $targets) {
            if ($t[2]) { $null = [System.IO.Directory]::CreateDirectory($t[1]); continue }
            $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($t[1]))
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($t[0], $t[1], $false)
        }
    } finally { $zip.Dispose() }
}

function Get-StampToolWaits { return @(foreach ($w in @((Get-StampData 'files').waits)) { @([int] $w.ms) * [int] $w.tries }) }   # the pauses the records use, one list

function Move-StampToolFolder {
    # The unpacked folder gets its name. On Windows a folder can't be renamed while another program holds a file in it open
    # (a virus scanner is often still in a fresh folder), so it is tried again with the waits of data/files.json (waits), the
    # same list the records use. After that: tools-folder-held, with what the system said.
    param([Parameter(Mandatory)][string] $From, [Parameter(Mandatory)][string] $To, [Parameter(Mandatory)] $Row, [AllowNull()][int[]] $Waits, [scriptblock] $Mover = { param($a, $b) [System.IO.Directory]::Move($a, $b) })
    if ($null -eq $Waits) { $Waits = Get-StampToolWaits }
    for ($try = 0; ; $try++) {
        try { & $Mover $From $To; return }
        catch {
            $ex = $_.Exception
            while ($null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if ($ex -isnot [System.IO.IOException] -and $ex -isnot [System.UnauthorizedAccessException]) { throw }
            if ($try -lt $Waits.Count) { Start-Sleep -Milliseconds $Waits[$try]; continue }
            throw (New-Refusal 'tools-folder-held' (Get-ToolRefusalText -Name 'tools-folder-held' -Row $Row -Fill @{ error = $ex.Message.TrimEnd('.') }))
        }
    }
}

function Save-StampTool {
    <#
      .SYNOPSIS
      Fetches one tool into the stamp's own folder (stamp tools -Get). Returns 'there' (nothing was fetched) or 'fetched'.
      One at a time for each tool: a lock file is held open, and a second get refuses tools-get-running. Under the lock,
      what an earlier try left behind is removed first, so every try starts clean. Then: one GET to a file in a new work
      folder (Save-LiveFile: counted, stopped above the listed size, given up after stall_seconds without a byte, no
      redirect followed), the size, the sha256, the unpacking (Expand-StampToolArchive), the program inside, and last the
      rename (Move-StampToolFolder). Whatever fails, the work folder is deleted: a tool is there whole and checked, or not at all.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][string] $Folder, [AllowNull()][int[]] $Waits, [scriptblock] $OnStep = { param($Step, $Percent, $Tool) $null = $Step, $Percent, $Tool }, $Row, [int] $StallSeconds = 0)
    $rules = Get-ToolRules
    $row = $(if ($null -ne $Row) { $Row } else { Get-StampToolRow -Name $Name })   # -Row and -StallSeconds exist for the tests: an archive and a wait of their own
    if ($StallSeconds -le 0) { $StallSeconds = [int] $rules.stall_seconds }
    if (-not $row.listed) { throw (New-Refusal 'tools-not-listed' (Get-ToolRefusalText -Name 'tools-not-listed' -Row $row)) }
    $null = [System.IO.Directory]::CreateDirectory($Folder)
    $home0 = Get-StampToolHome -Row $row -Folder $Folder
    $program = [System.IO.Path]::Combine([string[]] (@($home0) + @($row.program)))
    $lockPath = Join-Path $Folder "$Name$([string] $rules.lock_ending)"
    try { $lock = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None) }
    catch [System.IO.IOException] { throw (New-Refusal 'tools-get-running' (Get-ToolRefusalText -Name 'tools-get-running' -Row $row -Fill @{ path = $lockPath })) }
    $work = Join-Path $Folder "$([string] $rules.work_prefix)$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    try {
        foreach ($old in @(Get-ChildItem -LiteralPath $Folder -Directory -Force -Filter "$([string] $rules.work_prefix)$Name-*" -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $program -PathType Leaf) { return 'there' }
        if (Test-Path -LiteralPath $home0) { Remove-Item -LiteralPath $home0 -Recurse -Force }   # a folder of that name without its program is nobody's tool
        $null = New-Item -ItemType Directory -Path $work
        $archive = Join-Path $work ([string] $rules.archive_name)
        Write-StampLog (([string] $rules.lines.fetching).Replace('{label}', $row.label).Replace('{version}', $row.version).Replace('{host}', $row.host).Replace('{size}', [string] $row.size).Replace('{licence}', $row.licence))
        $request = New-LiveRequest -Method 'GET' -Url ([string] $row.address) -Resource 'none' -What "the archive of $($row.label)"
        # The handler runs deep inside the transport and finds this one variable up the call stack; it needs nothing else.
        $size = [long] $row.size
        $fetchState = @{ percent = -1; step = [int] $rules.progress_step_percent; size = $size; on_step = $OnStep; name = $Name }
        & $OnStep 'fetch' 0 $Name
        $onBytes = { param([long] $Bytes) $now = [int] [math]::Floor(100 * $Bytes / $fetchState.size); if ($now - $fetchState.percent -ge $fetchState.step) { $fetchState.percent = $now; & $fetchState.on_step 'fetch' $now $fetchState.name } }
        try { $got = Save-LiveFile -Client $Client -Request $request -Path $archive -MaxBytes $size -StallSeconds $StallSeconds -OnBytes $onBytes }
        catch {
            $ex = $_.Exception
            while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if ($ex -is [StampRefusal] -and [string] $ex.Reason -cin @($rules.download_refusals.no_connection)) { throw (New-Refusal 'tools-no-connection' (Get-ToolRefusalText -Name 'tools-no-connection' -Row $row)) }
            if ($ex -is [StampRefusal] -and [string] $ex.Reason -cin @($rules.download_refusals.blocked)) { throw (New-Refusal 'tools-download-blocked' (Get-ToolRefusalText -Name 'tools-download-blocked' -Row $row -Fill @{ reason = [string] $ex.Reason })) }
            throw
        }
        & $OnStep 'check' 100 $Name
        if ($got -ne $size) { throw (New-Refusal 'tools-size' (Get-ToolRefusalText -Name 'tools-size' -Row $row -Fill @{ got = [string] $got })) }
        if ((Get-FileSha256 -Path $archive) -cne [string] $row.sha256) { throw (New-Refusal 'tools-sha256' (Get-ToolRefusalText -Name 'tools-sha256' -Row $row)) }
        & $OnStep 'unpack' 100 $Name
        $unpacked = Join-Path $work ([string] $rules.unpacked_name)
        Expand-StampToolArchive -Archive $archive -To $unpacked -Row $row
        if (-not (Test-Path -LiteralPath ([System.IO.Path]::Combine([string[]] (@($unpacked) + @($row.program)))) -PathType Leaf)) { throw (New-Refusal 'tools-archive-layout' (Get-ToolRefusalText -Name 'tools-archive-layout' -Row $row)) }
        Move-StampToolFolder -From $unpacked -To $home0 -Row $row -Waits $Waits
        Write-StampLog (([string] $rules.lines.fetched).Replace('{label}', $row.label).Replace('{version}', $row.version).Replace('{path}', $home0))
        return 'fetched'
    } finally {
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
        $lock.Dispose()
        Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
    }
}

function Assert-StampToolStarts {
    # After a fetch, and for one that was there already: the program has to say the version of the list. A PC that does not let
    # a program in a person's own folder start (AppLocker, App Control) answers here, or lets it start and stops a part of it,
    # so that it ends with an error. The stamp's own folder comes before PATH, so a copy that does not run is taken away
    # first: then one on PATH is used, and Get is offered again. Its own refusal says the next step (tools-program-blocked).
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][string] $Folder, [Parameter(Mandatory)][scriptblock] $Runner, [AllowNull()][int[]] $Waits)
    $row = Get-StampToolRow -Name $Name
    $home0 = Get-StampToolHome -Row $row -Folder $Folder
    $program = [System.IO.Path]::Combine([string[]] (@($home0) + @($row.program)))
    $seen = @{ exit = $null }; $ask = $Runner
    $asked = { param($StartInfo) $r = & $ask $StartInfo; $seen.exit = [int] $r.exit; $r }.GetNewClosure()
    try {
        $said = Get-StampToolVersion -Name $Name -Path $program -Runner $asked
        if ($said -ceq [string] $row.version) { return }
        $words = (Get-ToolRules).lines
        $why = $(if ($said) { ([string] $words.says_other).Replace('{found}', $said) } elseif ([int] $seen.exit -ne 0) { ([string] $words.ended_with).Replace('{exit}', [string] $seen.exit) } else { [string] $words.says_nothing })
    } catch {
        $ex = $_.Exception
        while ($null -ne $ex.InnerException -and $ex -isnot [System.ComponentModel.Win32Exception]) { $ex = $ex.InnerException }
        $why = $ex.Message.TrimEnd('.')
    }
    Remove-StampToolHome -Path $home0 -Waits $Waits
    throw (New-Refusal 'tools-program-blocked' (Get-ToolRefusalText -Name 'tools-program-blocked' -Row $row -Fill @{ path = $program; error = $why }))
}

function Remove-StampToolHome {
    # A tool's folder is deleted, with the waits of data/files.json: a program that was just asked, or a virus scanner, may still
    # hold a file in it. When it can't be, the log says which folder to delete by hand, because it stands before PATH.
    param([Parameter(Mandatory)][string] $Path, [AllowNull()][int[]] $Waits)
    if ($null -eq $Waits) { $Waits = Get-StampToolWaits }
    for ($try = 0; Test-Path -LiteralPath $Path; $try++) {
        try { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop }
        catch {
            if ($try -lt $Waits.Count) { Start-Sleep -Milliseconds $Waits[$try]; continue }
            Write-StampLog ([string] (Get-ToolRules).lines.delete_by_hand).Replace('{path}', $Path).Replace('{error}', $_.Exception.Message.TrimEnd('.'))
            return
        }
    }
}

function New-LiveToolsClient {
    # The live client, method for method with the fake (tests/pester/fakes/Clients.ps1 tools). Status(): what is there of
    # each tool. Get(name, onStep): fetches one into the stamp's own folder and asks it for its version. It carries no token
    # (resource 'none': the provider is never asked). -Transport, -Runner and -Folder exist for the tests.
    param([hashtable] $Values, [scriptblock] $Transport, [scriptblock] $Runner, [string] $Folder)
    if ($null -eq $Values) { $Values = @{} }
    if (-not $Runner) { $Runner = { param($StartInfo) Invoke-ToolProcess -StartInfo $StartInfo } }
    $none = [pscustomobject]@{ name = 'none' }
    $none | Add-Member -MemberType ScriptMethod -Name Get -Value { param([string] $Resource) throw (New-Refusal 'token-empty' "refused: a tool is fetched with no token ($Resource)") }
    $client = [pscustomobject]@{ kind = 'live'; name = 'Tools'; Values = $Values; Runner = $Runner; Folder = $Folder; Transport = (New-LiveTransportClient -TokenProvider $none -Transport $Transport) }
    $client | Add-Member -MemberType ScriptMethod -Name Where -Value { return $(if ($this.Folder) { [string] $this.Folder } else { Get-StampToolsFolder }) }
    $client | Add-Member -MemberType ScriptMethod -Name Status -Value { $folder = $this.Where(); return @(foreach ($n in @(Get-StampToolNames)) { Get-StampToolStatus -Name $n -Values $this.Values -Folder $folder -Runner $this.Runner }) }
    $client | Add-Member -MemberType ScriptMethod -Name Get -Value {
        param([string] $Name, [scriptblock] $OnStep)
        $folder = $this.Where()
        $done = Save-StampTool -Client $this.Transport -Name $Name -Folder $folder -OnStep $OnStep
        Assert-StampToolStarts -Name $Name -Folder $folder -Runner $this.Runner
        return $done
    }
    return $client
}

function Invoke-StampTools {
    <#
      .SYNOPSIS
      stamp tools: says for each tool whether it is there and right, there in another version, or missing, and writes that
      into the read-back (tools: rows of name, state, source, needed and, for the page, the name of its values key and the
      list's own label, version, maker, licence and size; get_offered: whether this system can fetch them).
      stamp tools -Get fetches what is needed and missing from here, one after the other, then says again what is there.
      On a system data/tools.json has no programs for, -Get refuses tools-system. A tool the values file names is never
      fetched over: the values file wins, and a line says so.
    #>
    param([Parameter(Mandatory)] $Tools, [Parameter(Mandatory)] $Readback, [switch] $Get, [bool] $SystemFits = (Test-StampToolsSystem))
    $rules = Get-ToolRules
    $say = {
        param($rows)
        foreach ($s in @($rows)) {
            $line = $(if ([string] $s.state -ceq [string] $rules.states.missing) { $(if ($s.source) { 'missing_named' } else { 'missing' }) } elseif ([string] $s.state -ceq [string] $rules.states.right) { 'right' } elseif (-not $s.found) { 'unread' } elseif (-not $s.needed) { 'other_enough' } else { 'other' })
            $where = $(if ($s.source) { [string] $rules.lines.where[[string] $s.source] } else { '' })
            Write-StampLog (([string] $rules.lines[$line]).Replace('{label}', [string] $s.label).Replace('{version}', [string] $s.version).Replace('{found}', [string] $s.found).Replace('{where}', $where).Replace('{path}', [string] $s.path).Replace('{key}', [string] (Get-StampToolRow -Name ([string] $s.name)).values_key))
        }
    }
    $rows = @($Tools.Status())
    if ($Get) {
        if (-not $SystemFits) { & $say $rows; throw (New-Refusal 'tools-system' ([string] $rules.refusals['tools-system'])) }
        $fetched = 0
        foreach ($s in @($rows | Where-Object { $_.needed })) {
            if ([string] $s.source -ceq [string] $rules.sources.values) { Write-StampLog (([string] $rules.lines.values_wins).Replace('{label}', [string] $s.label).Replace('{key}', [string] (Get-StampToolRow -Name ([string] $s.name)).values_key)); continue }
            $name = [string] $s.name
            # One progress event for each step: which tool, and how far the download is. It takes everything from its arguments and from data.
            $onStep = { param($Step, $Percent, $Tool) Write-StampProgress -Kind ([string] (Get-TerraformRules).progress.stage_kind) -Id ([string] (Get-ToolRules).progress[[string] $Step]) -State working -More ([ordered]@{ tool = [string] $Tool; percent = [int] $Percent }) }
            $done = $Tools.Get($name, $onStep)
            if ([string] $done -ceq 'there') { Write-StampLog (([string] $rules.lines.there).Replace('{label}', [string] $s.label).Replace('{version}', [string] $s.version)) }
            $fetched++
        }
        if ($fetched -eq 0 -and @($rows | Where-Object { $_.needed }).Count -eq 0) { Write-StampLog ([string] $rules.lines.nothing) }
        $rows = @($Tools.Status())
    }
    & $say $rows
    $missing = @($rows | Where-Object { $_.needed -and [string] $_.source -cne [string] $rules.sources.values })   # what a fetch can help with
    if (-not $Get -and $missing.Count -gt 0) { Write-StampLog ([string] $(if ($SystemFits) { $rules.lines.get_hint } else { $rules.lines.elsewhere })) }
    $Readback['tools'] = [ordered]@{ get_offered = [bool] $SystemFits; rows = @($rows | ForEach-Object { $r = Get-StampToolRow -Name ([string] $_.name); [ordered]@{ name = [string] $_.name; state = [string] $_.state; source = [string] $_.source; needed = [bool] $_.needed; values_key = [string] $r.values_key; label = [string] $r.label; version = [string] $r.version; from = [string] $r.from; licence = [string] $r.licence; size = [long] $r.size } }) }
    return $rows
}
