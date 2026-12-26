# The page's server (ui.ps1). It serves the files data/ui.json names and a small JSON API on 127.0.0.1 and starts `stamp.ps1 <verb>` as a
# child process, as cycle.ps1 does (R1): it never calls Graph, ARM or Terraform and loads no gate, undo or client code. It
# decides nothing (R2): every label, order, tone, state sentence, allowed action and refusal text is data/ui.json, and
# everything it shows comes from what a verb wrote: the progress events (stamp.ps1 -Progress), the read-back and the plan
# record. It hands the page only the fields data/ui.json names (R4): no user name, domain or id leaves through any answer
# except the log view, which says so, and the line that says who is signed in (Get-UiAccountView).
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..' 'assertion-endpoint' 'AssertionEndpoint.ps1')   # the loopback pattern: Get-FreeLoopbackPort, New-RunToken

function Get-UiData {
    if (-not (Get-Variable -Name UiData -Scope Script -ErrorAction SilentlyContinue) -or $null -eq $script:UiData) { $script:UiData = Get-StampData 'ui' }
    return $script:UiData
}

function Get-UiActions {
    # The action rows of data/ui.json by name (the comment key is not an action).
    $out = [ordered]@{}
    $rows = (Get-UiData).actions
    foreach ($k in @($rows.Keys)) { if ($rows[$k] -is [System.Collections.IDictionary]) { $out[[string] $k] = $rows[$k] } }
    return $out
}

function Assert-UiData {
    # R3: a verb on the never list (enforce, bootstrap, breakglass) under actions stops the server before it listens.
    $never = @((Get-UiData).never.verbs | ForEach-Object { [string] $_ })
    $actions = Get-UiActions
    foreach ($name in @($actions.Keys)) {
        if ([string] $actions[$name].verb -in $never -or $name -in $never) { throw (New-Refusal 'ui-verb-never' "refused: data/ui.json actions names '$name' ($($actions[$name].verb)); the page never starts $($never -join ', ')") }
    }
}

function Set-UiPort {
    # The port and the two texts every request is compared with.
    param([Parameter(Mandatory)] $Session, [Parameter(Mandatory)][int] $Port)
    $Session.port = $Port
    $Session.host = "127.0.0.1:$Port"
    $Session.origin = "http://127.0.0.1:$Port"
}

function New-UiSession {
    # One server's state. Reads the values file for state_dir only (the settings shown are read later, by the keys data names).
    param([Parameter(Mandatory)][string] $ValuesPath, [switch] $Practice, [string] $RepoRoot = (Get-RepoRoot))
    Assert-UiData
    $values = Read-JsonFile $ValuesPath
    if (-not $values.ContainsKey('state_dir') -or [string]::IsNullOrWhiteSpace([string] $values['state_dir'])) { throw (New-Refusal 'values-missing-key' "refused: the values file has no 'state_dir'") }
    $stateDir = Resolve-PriorRecordsDir -Dir ([string] $values['state_dir'])
    $port = Get-FreeLoopbackPort
    $u = (Get-UiData).update
    return @{
        values_path = (Resolve-Path -LiteralPath $ValuesPath).Path; repo = $RepoRoot; state_dir = $stateDir; state_dir_given = [string] $values['state_dir']; run_dir = (Join-Path $stateDir 'ui')
        practice = [bool] $Practice; port = $port; host = "127.0.0.1:$port"; origin = "http://127.0.0.1:$port"
        token = $null; cookie = $null; run = $null; run_count = 0; log = [System.Collections.Generic.List[string]]::new()
        signin = 'unknown'; tools = $null; tools_clock = $null; tools_refused = $false; plan = $null; build = $null; check = $null; card = $null; verify = $null; last = $null; notice = $null; notice_for = ''; removed = $false; account = $null; signed_out = $false; read_once = $false; soon = $null
        record_read = $null   # the last record that could be read: another program may hold the file for a moment
        window = $null; window_clock = $null; window_state = ''; profile_dir = (Join-Path $stateDir 'ui' "window-$PID")
        app = $false; owner_gone = $false; closing = $false; lock = $null
        look_on = [bool] ((-not $Practice -or [bool] $u.practice) -and -not ($values.ContainsKey([string] $u.values_key) -and $values[[string] $u.values_key] -is [bool] -and -not $values[[string] $u.values_key]))
        look_clock = $null; up_clock = [System.Diagnostics.Stopwatch]::StartNew()
    }
}

function New-UiAddress {
    # A new one-time address. The old token and the old cookie stop working at once (D3).
    param([Parameter(Mandatory)] $Session)
    $Session.token = New-RunToken
    $Session.cookie = $null
    return "$($Session.origin)/?$([string] (Get-UiData).security.token_parameter)=$($Session.token)"
}

function Test-UiSecretEqual {
    param([AllowNull()][string] $Given, [AllowNull()][string] $Expected)
    if ([string]::IsNullOrEmpty($Given) -or [string]::IsNullOrEmpty($Expected)) { return $false }
    return [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals([Text.Encoding]::UTF8.GetBytes($Given), [Text.Encoding]::UTF8.GetBytes($Expected))
}

function Write-UiLine {
    # The ONE way the server writes to its window or to the program that owns it. After the owner was killed, standard
    # output is a broken pipe: no write to it may end the server or a run, so whatever it throws is dropped here.
    param([AllowNull()][AllowEmptyString()][string] $Text, $Writer = [Console]::Out)
    try { $Writer.WriteLine([string] $Text); $Writer.Flush() } catch { Write-Debug 'the line had nowhere to go' }
}

function Write-UiAppLine {
    # A line for the program that owns the server (ui.ps1 -App): the word from data app.lines, then one JSON object if any.
    param([Parameter(Mandatory)] $Session, [Parameter(Mandatory)][string] $Name, [AllowNull()] $Value, $Writer = [Console]::Out)
    if (-not $Session.app) { return }
    $word = [string] (Get-UiData).app.lines[$Name]
    Write-UiLine -Writer $Writer -Text $(if ($null -eq $Value) { $word } else { "$word $($Value | ConvertTo-Json -Depth 4 -Compress)" })
}

function Lock-UiServer {
    # A2: one server for each state folder. A file under state_dir/ui, held open for as long as the server lives; a second
    # start is the named refusal. It is no run lock (R7): that one is lib/StateFirewall.ps1's and stays the only one.
    param([Parameter(Mandatory)] $Session)
    if (-not (Test-Path -LiteralPath $Session.run_dir)) { New-Item -ItemType Directory -Path $Session.run_dir -Force | Out-Null }
    $path = Join-Path $Session.run_dir ([string] (Get-UiData).app.server_lock)
    try {
        $Session.lock = [System.IO.FileStream]::new($path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None, 1, [System.IO.FileOptions]::DeleteOnClose)
    } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
        throw (New-Refusal 'ui-already-running' 'refused: another Stamp page is running on this state folder; use that one, or wait until it has ended')
    }
}

function Unlock-UiServer {
    param([Parameter(Mandatory)] $Session)
    if ($null -ne $Session.lock) { try { $Session.lock.Dispose() } catch { Write-Debug 'the lock was already free' }; $Session.lock = $null }
}

function Test-UiRunActive {
    # Whether a run a person started is in progress (a timed read is not one).
    param([Parameter(Mandatory)] $Session)
    return [bool] ($null -ne $Session.run -and -not $Session.run.finished -and -not $Session.run.quiet)
}

function Set-UiOwnerGone {
    # Standard input has ended: the program that owned this server is gone (closed, crashed or killed). The run in progress
    # is finished, never killed (but for a sign-in, which changes nothing and is ended at once); nothing new starts (Start-UiRun); a timed read is stopped. The run's own standard input is
    # closed, so every question it asks, now or later, reads an empty line at once, which is the verb's own "no"
    # (lib/Confirm.ps1 confirm-phrase-empty): it must not hold the run lock for an answer nobody can give.
    param([Parameter(Mandatory)] $Session)
    $Session.owner_gone = $true
    Stop-UiQuietRun -Session $Session
    if (Stop-UiWaitingRun -Session $Session) { return }   # a sign-in nobody will finish
    if (Test-UiRunActive -Session $Session) { try { $Session.run.process.StandardInput.Close() } catch { Write-Debug 'the run had ended' } }
}

function Invoke-UiOwnerLine {
    # One line from the owning program (ui.ps1 -App). Returns 'address' (make a new one-time address), 'stop' or ''.
    param([Parameter(Mandatory)] $Session, [AllowEmptyString()][string] $Line, $Writer = [Console]::Out)
    $d = Get-UiData
    if ($Line -ceq '') { return 'address' }
    if ($Line -cne [string] $d.app.lines.close) { return '' }
    Update-UiRun -Session $Session
    if (-not (Test-UiRunActive -Session $Session)) { Stop-UiQuietRun -Session $Session; return 'stop' }
    if (Stop-UiWaitingRun -Session $Session) { $Session.closing = $true; return '' }   # a sign-in nobody will finish
    if (Get-UiPendingConfirm -Session $Session) {
        # A run that waits for a person's answer gets "no" (an empty line, the verb's own path), and so does any question after
        # it; the server waits for the run's end.
        $null = Send-UiTyped -Session $Session -Line ''
        try { $Session.run.process.StandardInput.Close() } catch { Write-Debug 'the run had ended' }
        $Session.closing = $true
        return ''
    }
    Write-UiAppLine -Session $Session -Name 'running' -Value ([ordered]@{ action = [string] $Session.run.action; sentence = [string] $d.app.close.sentence; keep = [string] $d.app.close.keep; leave = [string] $d.app.close.leave }) -Writer $Writer
    return ''
}

function Get-UiEndableProcesses {
    # What may be ended of a run that waits for a person: the run's own process and, below it, the programs whose names data
    # app.end_with_run lists. A child with another name is left alone and nothing below it is looked at: the browser the
    # Azure CLI opened is one, and it can hold the person's other tabs. A child is younger than its parent; anything older
    # under the same number is a stranger.
    param([Parameter(Mandatory)][System.Diagnostics.Process] $Root)
    $pattern = [string] (Get-UiData).app.end_with_run
    $all = @(foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) { try { [pscustomobject]@{ process = $p; id = $p.Id; name = [string] $p.ProcessName; start = $p.StartTime; parent = $(if ($null -ne $p.Parent) { $p.Parent.Id } else { 0 }) } } catch { Write-Debug 'a process of somebody else' } })
    $mine = [System.Collections.Generic.List[object]]::new()
    $mine.Add([pscustomobject]@{ process = $Root; id = $Root.Id; start = $Root.StartTime })
    for ($i = 0; $i -lt $mine.Count; $i++) {
        foreach ($c in $all) { if ($c.parent -eq $mine[$i].id -and $c.id -ne $mine[$i].id -and $c.start -ge $mine[$i].start -and $c.name -match $pattern) { $mine.Add($c) } }
    }
    return @($mine | ForEach-Object { $_.process })
}

function Stop-UiWaitingRun {
    # Ends a run whose action has limit_seconds in data (the sign-in: it waits for a person and writes nothing). The page then
    # shows the refusal signin-not-finished. Returns whether it was such a run. No other run a person started is ever ended.
    param([Parameter(Mandatory)] $Session)
    $run = $Session.run
    if (-not $Session.app -or $null -eq $run -or $run.finished) { return $false }
    if (-not (Get-UiActions)[[string] $run.action].ContainsKey('limit_seconds')) { return $false }
    if ($run['limit_hit']) { return $true }
    $run['limit_hit'] = New-Refusal 'signin-not-finished' 'refused: the sign-in was not finished, so the page ended it; nothing was changed'
    $Session.log.Add([string] $run['limit_hit'].Message)
    try { foreach ($p in @(Get-UiEndableProcesses -Root $run.process)) { try { $p.Kill() } catch { Write-Debug 'it had already ended' } } } catch { Write-Debug 'the run had already ended' }
    return $true
}

function Stop-UiRunPastLimit {
    # Under -App a run that waits for a person is ended after its action's limit_seconds.
    param([Parameter(Mandatory)] $Session)
    $run = $Session.run
    if (-not $Session.app -or $null -eq $run -or $run.finished -or $run['limit_hit']) { return }
    $a = (Get-UiActions)[[string] $run.action]
    if ($a.ContainsKey('limit_seconds') -and $run.clock.Elapsed.TotalSeconds -ge [double] $a.limit_seconds) { $null = Stop-UiWaitingRun -Session $Session }
}

function Get-UiVersionParts {
    # The three numbers of a strict version, or $null: the only thing ever read from a release's tag.
    param([AllowNull()][AllowEmptyString()][string] $Text)
    $m = [regex]::Match([string] $Text, [string] (Get-UiData).update.tag_pattern)
    if (-not $m.Success) { return $null }
    return [version]::new([int] $m.Groups[1].Value, [int] $m.Groups[2].Value, [int] $m.Groups[3].Value)
}

function Get-UiVersionLine {
    # The line at the foot of the page: this copy's version and, when it is known, its commit (data/ui.json footer).
    $f = (Get-UiData).footer
    $commit = Get-StampCommit
    return ([string] $(if ($commit) { $f.line } else { $f.line_no_commit })).Replace('{version}', (Get-StampVersion)).Replace('{commit}', $commit)
}

function Get-UiNewVersion {
    # The line and the button about a new version, or $null: only for a tag that is a strict version and higher than ours.
    # The line holds the three numbers as numbers, never a character of the answer itself.
    param([Parameter(Mandatory)] $Session)
    if (-not $Session.look_on) { return $null }
    $u = (Get-UiData).update
    $seen = Read-NewVersionRecord -StateDir $Session.state_dir   # what stamp new-version wrote
    if ($null -eq $seen) { return $null }
    $theirs = Get-UiVersionParts -Text $seen.tag
    $ours = Get-UiVersionParts -Text (Get-StampVersion)
    if ($null -eq $theirs -or $null -eq $ours -or $theirs -le $ours) { return $null }
    return [ordered]@{ line = ([string] $u.line).Replace('{version}', $theirs.ToString(3)).Replace('{ours}', $ours.ToString(3)); button = [string] $u.button }
}

function Start-UiVersionLook {
    # A3: the daily look is a verb like every other thing the page does (R1): the quiet action data update.action names,
    # started here when nothing else runs. The verb itself asks at most once a day; this only spares starting it for nothing:
    # not in the first minutes (the page's first read of the desktop comes first), not while its record is young, and not
    # again within retry_minutes of a try. Returns whether it was started.
    param([Parameter(Mandatory)] $Session, [datetime] $Now = [datetime]::UtcNow)
    if (-not $Session.look_on -or $Session.owner_gone -or $Session.closing) { return $false }
    if ($null -ne $Session.run -and -not $Session.run.finished) { return $false }
    $u = (Get-UiData).update
    if ($Session.up_clock.Elapsed.TotalSeconds -lt [double] $u.first_after_seconds) { return $false }
    if ($null -ne $Session.look_clock -and $Session.look_clock.Elapsed.TotalMinutes -lt [double] $u.retry_minutes) { return $false }
    $seen = Read-NewVersionRecord -StateDir $Session.state_dir
    if ($null -ne $seen -and $seen.looked_utc -le $Now.AddMinutes(5) -and ($Now - $seen.looked_utc).TotalHours -lt [double] (Get-StampData 'live-clients').releases.every_hours) { return $false }
    $Session.look_clock = [System.Diagnostics.Stopwatch]::StartNew()
    return ([int] (Start-UiRun -Session $Session -Action ([string] $u.action)).status -eq 202)
}

function Start-UiToolsLook {
    # D4: whether Terraform and the Azure CLI are there is a verb's answer like everything else the page shows (R1, R2): the
    # quiet action data tools.action names (stamp.ps1 tools), started here when nothing else runs, until one has answered.
    # Not in practice mode, which needs neither. It waits for the page's first read of the desktop, or first_after_seconds.
    # A look that was refused is an answer too: the next one comes after something the person did, not by itself.
    # Returns whether it was started.
    param([Parameter(Mandatory)] $Session)
    if ($Session.practice -or $null -ne $Session.tools -or $Session.tools_refused -or $Session.owner_gone -or $Session.closing) { return $false }
    if ($null -ne $Session.run -and -not $Session.run.finished) { return $false }
    $t = (Get-UiData).tools
    if (-not $Session.read_once -and $Session.up_clock.Elapsed.TotalSeconds -lt [double] $t.first_after_seconds) { return $false }
    if ($null -ne $Session.tools_clock -and $Session.tools_clock.Elapsed.TotalSeconds -lt [double] $t.retry_seconds) { return $false }
    $Session.tools_clock = [System.Diagnostics.Stopwatch]::StartNew()
    return ([int] (Start-UiRun -Session $Session -Action ([string] $t.action)).status -eq 202)
}

function Get-UiToolsView {
    # The line at the top when a program the stamp needs is missing: how many, one button that fetches them, and for each
    # what is fetched, from whom, how large and under which licence. All of it is what stamp tools wrote into its read-back,
    # in data's words. A program the values file names is no matter of fetching: it has its own words and no part in the
    # button. $null when nothing is missing, when no look has answered yet, and in practice mode. No button on a
    # system the list has no programs for (the read-back's get_offered), and none while something runs.
    param([Parameter(Mandatory)] $Session, [bool] $Active)
    if ($Session.practice -or $null -eq $Session.tools) { return $null }
    $t = (Get-UiData).tools
    $need = @($Session.tools.rows | Where-Object { [bool] $_['needed'] })
    if ($need.Count -eq 0) { return $null }
    $line = [string] $(if ($t.counts.ContainsKey([string] $need.Count)) { $t.counts[[string] $need.Count] } else { ([string] $t.count_other).Replace('{count}', [string] $need.Count) })
    $offered = [bool] $Session.tools.get_offered
    $fetch = @($need | Where-Object { [string] $_['source'] -cne 'values' })
    $items = @(foreach ($r in $need) { ([string] $(if ([string] $r['source'] -ceq 'values') { $t.item_named } elseif ($offered) { $t.item } else { $t.item_plain })).Replace('{label}', [string] $r['label']).Replace('{version}', [string] $r['version']).Replace('{from}', [string] $r['from']).Replace('{licence}', [string] $r['licence']).Replace('{key}', [string] $r['values_key']).Replace('{size}', [string] [math]::Round([double] $r['size'] / 1MB)) })
    return [ordered]@{ line = $line; items = $items; note = [string] $(if ($offered -or $fetch.Count -eq 0) { '' } else { $t.no_button }); button = $(if ($offered -and $fetch.Count -gt 0 -and -not $Active) { [ordered]@{ label = [string] $t.button; action = [string] $t.get_action } } else { $null }) }
}

function Open-UiBrowser {
    # An address in the person's normal browser, without a command interpreter (data/connect.json launcher.openers). $true when
    # it was handed over. -Starter exists for the tests.
    param([Parameter(Mandatory)][string] $Address, [scriptblock] $Starter = { param($StartInfo) $null = [System.Diagnostics.Process]::Start($StartInfo) })
    try {
        if ($IsWindows) { $si = [System.Diagnostics.ProcessStartInfo]::new($Address); $si.UseShellExecute = $true; & $Starter $si; return $true }
        $openers = (Get-StampData 'connect').launcher.openers
        $si = [System.Diagnostics.ProcessStartInfo]::new([string] $(if ($IsMacOS) { $openers.macos } else { $openers.linux }))
        $si.UseShellExecute = $false; $si.RedirectStandardError = $true; $si.RedirectStandardOutput = $true
        $si.ArgumentList.Add($Address)
        & $Starter $si
        return $true
    } catch { return $false }
}

function Open-UiReleasePage {
    # The button under the line about a new version: the release page from data, never an address from an answer. Returns
    # @{ status; body } for the HTTP answer.
    param([Parameter(Mandatory)] $Session, [scriptblock] $Starter, $Writer = [Console]::Out)
    $d = Get-UiData
    if ($null -eq (Get-UiNewVersion -Session $Session)) { return @{ status = 409; body = [ordered]@{ ok = $false; name = 'no-new-version'; message = [string] $d.update.none } } }
    $r = (Get-StampData 'live-clients').releases
    $address = ([string] $r.release_page).Replace('{repository}', [string] $r.repository)
    Write-UiAppLine -Session $Session -Name 'front' -Value $null -Writer $Writer   # another program's window, as for the actions with front
    $opened = $(if ($Starter) { Open-UiBrowser -Address $address -Starter $Starter } else { Open-UiBrowser -Address $address })
    if (-not $opened) { return @{ status = 500; body = [ordered]@{ ok = $false; name = 'error'; message = [string] $d.messages.error } } }
    return @{ status = 200; body = [ordered]@{ ok = $true } }
}

function Get-UiInterruptAction {
    # D3: Ctrl+C in the window while a run is in progress warns once first; the second one stops the server (never the run).
    param([bool] $Running, [bool] $Warned)
    if ($Running -and -not $Warned) { return 'warn' }
    return 'stop'
}

function Format-UiTime {
    param([double] $Seconds)
    $s = [int] [math]::Max(0, [math]::Floor($Seconds))
    if ($s -lt 60) { return "$s s" }
    return ('{0} min {1:00} s' -f [int] [math]::Floor($s / 60), ($s % 60))
}

function Get-UiCardWord {
    # What the desktop's card says in one word: when it changes, a line about an earlier act is out of date.
    param([AllowNull()] $Card)
    if ($null -eq $Card) { return '' }
    return "$([string] $Card.power.state) $([bool] $Card.ready)"
}

function Get-UiReadSeconds {
    # How often the page asks for a timed read now: more often for some minutes after a change.
    param([Parameter(Mandatory)] $Session)
    $d = (Get-UiData).desktop
    if ($null -ne $Session.soon -and $Session.soon.Elapsed.TotalMinutes -lt [double] $d.soon_minutes) { return [int] $d.soon_seconds }
    return [int] $d.refresh_seconds
}

function Get-UiAccountView {
    # The top line about the sign-in, from the newest account event. With Get-UiOpensAs the only answers that hold a name.
    param([Parameter(Mandatory)] $Session)
    $d = (Get-UiData).signin
    $a = $Session.account
    $state = [string] $Session.signin
    if ($null -eq $a -or [string]::IsNullOrEmpty([string] $a.user)) {
        if ($state -in 'in', 'wrong') { return [ordered]@{ line = [string] $d.states[$state].text; tone = [string] $d.account[$state].tone } }
        return [ordered]@{ line = [string] $d.account[$state].line; tone = [string] $d.account[$state].tone }
    }
    $who = $(if ($a.tenant) { ([string] $d.who).Replace('{user}', [string] $a.user).Replace('{tenant}', [string] $a.tenant) } else { [string] $a.user })
    $line = ([string] $d.account[$state].line).Replace('{who}', $who)
    $tone = [string] $d.account[$state].tone
    if ($state -eq 'in' -and $a.desktop_user) { $line += ". $(([string] $d.desktop_user).Replace('{user}', [string] $a.desktop_user))" }
    return [ordered]@{ line = $line; tone = $tone }
}

function Get-UiOpensAs {
    # The line under Connect: whose desktop it is, and that the page's sign-in is another matter. '' when the values file names nobody.
    param([Parameter(Mandatory)] $Session)
    $d = (Get-UiData).desktop
    $values = @{}
    try { $values = Read-JsonFile $Session.values_path } catch { $values = @{} }
    $key = [string] $d.user_values_key
    if (-not $values.ContainsKey($key) -or [string]::IsNullOrWhiteSpace([string] $values[$key])) { return '' }
    return ([string] $d.opens_as).Replace('{user}', [string] $values[$key])
}

function Read-UiEvents {
    # The progress file of a run, one event per line (lib/Common.ps1 Write-StampProgress). A line that is not JSON is skipped.
    param([AllowNull()][string] $Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $text = ''
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try { $text = ([System.IO.StreamReader]::new($fs, [Text.Encoding]::UTF8)).ReadToEnd() } finally { $fs.Dispose() }
    } catch { return @() }
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($line in ($text -split "`n")) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $out.Add(($line | ConvertFrom-Json -AsHashtable)) } catch { Write-Debug 'a progress line that is not JSON was skipped' }
    }
    return @($out.ToArray())
}

function Get-UiPlainName {
    # A resource address as plain words and a group, through data plan.types (by '<type>.<name>', then by '<type>'). The
    # address itself is never shown outside the log. A type data does not know is the other group.
    param([Parameter(Mandatory)][string] $Address)
    $plan = (Get-UiData).plan
    $parts = @(($Address -replace '\[[^\]]*\]', '') -split '\.')
    $i = 0
    while ($i + 1 -lt $parts.Count -and $parts[$i] -eq 'module') { $i += 2 }
    $type = if ($i -lt $parts.Count) { [string] $parts[$i] } else { '' }
    $name = if ($i + 1 -lt $parts.Count) { [string] $parts[$i + 1] } else { '' }
    foreach ($key in @("$type.$name", $type)) { if ($plan.types.ContainsKey($key)) { return [ordered]@{ group = [string] $plan.types[$key].group; name = [string] $plan.types[$key].name } } }
    return [ordered]@{ group = [string] $plan.other_group; name = [string] $plan.other_name }
}

function Get-UiNamedItems {
    # One row per address: its plain name, numbered when several items share a name ("Sign-in rule 3").
    param([AllowEmptyCollection()][string[]] $Addresses)
    $plain = @(foreach ($a in $Addresses) { $p = Get-UiPlainName -Address $a; [ordered]@{ address = $a; group = $p.group; base = $p.name } })
    $totals = @{}
    foreach ($p in $plain) { $totals[$p.base] = 1 + [int] $totals[$p.base] }
    $seen = @{}
    return @(foreach ($p in $plain) {
            $seen[$p.base] = 1 + [int] $seen[$p.base]
            [ordered]@{ address = $p.address; group = $p.group; name = $(if ($totals[$p.base] -gt 1) { "$($p.base) $($seen[$p.base])" } else { $p.base }) }
        })
}

function Get-UiPlanView {
    param([Parameter(Mandatory)] $Session)
    $d = (Get-UiData).plan
    $settings = @()
    $values = @{}
    try { $values = Read-JsonFile $Session.values_path } catch { $values = @{} }
    foreach ($row in @($d.settings)) {
        $key = [string] $row.values_key
        $value = if ($values.ContainsKey($key) -and -not [string]::IsNullOrWhiteSpace([string] $values[$key])) { [string] $values[$key] } elseif ($row.ContainsKey('default')) { ([string] $row.default).Replace('{standard_size}', [string] (Get-StampData 'avd').built.vm.size) } else { '' }
        $settings += , ([ordered]@{ label = [string] $row.label; value = $value })
    }
    if ($null -eq $Session.plan) { return [ordered]@{ made = $false; settings = @($settings) } }
    $items = @(Get-UiNamedItems -Addresses @($Session.plan.changes | ForEach-Object { [string] $_.address }))
    # A delete or a replace is a line of its own, never inside the number. A delete is a swap only for a resource that data
    # names (plan.swappable), and only when the same plan makes it again.
    $removals = @(); $kept = @()
    $bare = { param([string] $Address) $Address -replace '\[[^\]]*\]$', '' }
    $made = @($Session.plan.changes | Where-Object { [string] $_.action -eq 'create' } | ForEach-Object { & $bare ([string] $_.address) })
    for ($i = 0; $i -lt $items.Count; $i++) {
        $change = @($Session.plan.changes)[$i]
        if (-not $d.removal_actions.ContainsKey([string] $change.action)) { $kept += , ([ordered]@{ group = $items[$i].group; name = $items[$i].name; does = $(if ([string] $change.action -eq 'create') { 'make' } else { 'change' }) }); continue }
        $row = $(if ([string] $change.action -eq 'delete' -and (& $bare ([string] $change.address)) -cin @($d.swappable) -and (& $bare ([string] $change.address)) -cin $made) { $d.swapped } else { $d.removal_actions[[string] $change.action] })
        $label = [string] $items[$i].name
        if ((& $bare ([string] $change.address)) -ceq [string] $d.rule_address -and [string] $change.address -match '\["([^"]+)"\]$') {
            $rules = (Get-StampData 'ca-templates').templates
            if ($rules.ContainsKey($Matches[1])) { $label = ([string] $d.rule_line).Replace('{name}', [string] $rules[$Matches[1]].plain_name) }
        }
        $removals += , ([ordered]@{ label = $label; word = [string] $row.word; tone = [string] $row.tone })
    }
    $groups = @(foreach ($g in @($d.groups)) {
            $n = @($kept | Where-Object { $_.group -eq [string] $g.id }).Count
            if ($n -gt 0) { [ordered]@{ label = [string] $g.label; count = $n } }
        })
    $total = $kept.Count
    $parts = @(foreach ($does in 'make', 'change') {
            $n = @($kept | Where-Object { $_.does -ceq [string] $does }).Count
            if ($n -eq 1) { [string] $d.count_parts[$does].one } elseif ($n -gt 1) { ([string] $d.count_parts[$does].many).Replace('{n}', [string] $n) }
        })
    $named = @(if ($total -le [int] $d.name_up_to) { foreach ($k in $kept) { [ordered]@{ label = [string] $k.name; word = [string] $d.name_words[$k.does] } } })
    $lost = [bool] $Session.plan.desktop_lost
    # D4: Build is offered only for a plan this page has shown. 'Shown' means that it was in an answer to the page.
    $Session.plan.shown = $true
    return [ordered]@{ made = $true; total = $items.Count; removals = @($removals); desktop_lost = $lost; warning = $(if ($lost) { [string] $d.desktop_lost_line } else { '' }); build_label = $(if ($lost) { [string] $d.desktop_lost_button } else { [string] (Get-UiData).build.button }); notes = @($Session.plan['notes'] | Where-Object { $_ }); named = @($named); line = $(if ($total -gt 0) { ([string] $d.count_line).Replace('{parts}', ($parts -join [string] $d.count_and)) } elseif ($items.Count -eq 0) { [string] $d.nothing_line } else { '' }); groups = @($groups); settings = @($settings) }
}

function Get-UiBuildView {
    <#
      .SYNOPSIS
      The Build (and Remove) list from a run's progress events. The owner's line: always the count from the plan's list
      ("12 of 33 done"), the plain name of the item it is on and how long that item has been running; when several run at
      once, the one that has run longest. After the last event: still working, and a running clock.
    #>
    param([Parameter(Mandatory)] $Build, [datetime] $Now = [datetime]::UtcNow)
    $d = (Get-UiData).build
    $events = @($Build.events)
    $addresses = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @($Build.planned)) { if (-not $addresses.Contains([string] $a)) { $addresses.Add([string] $a) } }
    $state = @{}
    foreach ($e in $events) {
        if ([string] $e.kind -ne 'resource') { continue }
        $id = [string] $e.id
        if (-not $addresses.Contains($id)) { $addresses.Add($id) }
        if (-not $state.ContainsKey($id)) { $state[$id] = @{ state = 'waiting'; started = $null; seconds = 0 } }
        switch ([string] $e.state) {
            'started' { $state[$id].state = 'working'; $state[$id].started = ([datetime] $e.utc).ToUniversalTime() }
            'working' { $state[$id].state = 'working'; if ($null -eq $state[$id].started) { $state[$id].started = ([datetime] $e.utc).ToUniversalTime().AddSeconds(-1 * [double] $e.seconds) } }
            # Of a replace, the delete alone is not done yet: the new one still has to be made, so the count never goes down.
            { $_ -eq 'done' -and [string] $e['action'] -eq 'delete' -and $id -cin @($Build['replaced']) } { break }
            'done' { $state[$id].state = 'done'; $state[$id].seconds = [double] $e.seconds }
            'failed' { $state[$id].state = 'failed' }
        }
    }
    $items = @()
    $current = $null
    foreach ($row in @(Get-UiNamedItems -Addresses @($addresses.ToArray()))) {
        $st = if ($state.ContainsKey($row.address)) { $state[$row.address] } else { @{ state = 'waiting'; started = $null; seconds = 0 } }
        $word = [string] $st.state
        if ($word -eq 'working' -and -not $Build.running) { $word = $(if ($Build.result -eq 'ok') { 'done' } else { 'failed' }) }
        $seconds = if ($word -eq 'working' -and $null -ne $st.started) { ($Now - $st.started).TotalSeconds } else { [double] $st.seconds }
        if ($word -eq 'working' -and ($null -eq $current -or $seconds -gt $current.seconds)) { $current = @{ name = $row.name; seconds = $seconds } }
        $items += , ([ordered]@{ name = $row.name; state = $word; word = [string] $d.item_words[$word]; tone = [string] $d.item_tones[$word]; time = $(if ($word -eq 'waiting') { '' } else { Format-UiTime $seconds }) })
    }
    $done = @($items | Where-Object { $_.state -eq 'done' }).Count
    $total = $items.Count
    $removing = ([string] $Build.kind -eq 'remove')
    $count = if ($removing) { ([string] $d.remove_count_line).Replace('{done}', [string] $done) } else { ([string] $d.count_line).Replace('{done}', [string] $done).Replace('{total}', [string] $total) }
    $line = ''
    if ($Build.running) {
        if ($null -ne $current) { $line = ([string] $d.on_line).Replace('{name}', [string] $current.name).Replace('{time}', (Format-UiTime $current.seconds)) }
        else {
            $lastUtc = if ($events.Count -gt 0) { ([datetime] $events[-1].utc).ToUniversalTime() } else { $Now }
            $stage = [string] $d.stage_default
            $open = @($events | Where-Object { [string] $_.kind -eq 'stage' -and [string] $_.state -eq 'started' })
            if ($open.Count -gt 0) { foreach ($s in @($d.stages)) { if (([string] $open[-1].id).StartsWith([string] $s.starts_with, [System.StringComparison]::Ordinal)) { $stage = [string] $s.name; break } } }
            $line = "$stage. " + ([string] $d.still_working).Replace('{time}', (Format-UiTime ($Now - $lastUtc).TotalSeconds))
        }
    } elseif ($removing) { $line = ([string] $d.remove_finished_line).Replace('{done}', [string] $done) }
    else { $line = ([string] $d.finished_line).Replace('{done}', [string] $done).Replace('{total}', [string] $total) }
    return [ordered]@{ kind = [string] $Build.kind; running = [bool] $Build.running; done = $done; total = $total; count = $count; now = $line; items = @($items) }
}

function Get-UiCheckView {
    # The read-back as a checklist: per type, how many are OK. Only the type and the state are read from each object.
    param([Parameter(Mandatory)] $Readback)
    $d = (Get-UiData).check
    $rows = @()
    $byType = [ordered]@{}
    foreach ($o in @($Readback.objects | Where-Object { $null -ne $_ })) {
        $type = [string] $o.type
        if (-not $byType.Contains($type)) { $byType[$type] = @{ ok = 0; total = 0 } }
        $byType[$type].total++
        if ([string] $o.state -ceq [string] $d.ok_state) { $byType[$type].ok++ }
    }
    foreach ($type in @($byType.Keys)) {
        $ok = ($byType[$type].ok -eq $byType[$type].total)
        $rows += , ([ordered]@{ label = $(if ($d.kinds.ContainsKey($type)) { [string] $d.kinds[$type] } else { $type }); line = ([string] $d.line).Replace('{ok}', [string] $byType[$type].ok).Replace('{total}', [string] $byType[$type].total); tone = $(if ($ok) { 'ok' } else { 'missing' }); word = $(if ($ok) { [string] $d.ok_word } else { [string] $d.missing_word }) })
    }
    $counts = $Readback.counts
    $mode = ''
    if ($null -ne $counts) {
        if ([int] $counts[[string] $d.enforced_count] -gt 0) { $mode = [string] $d.enforced_line }
        elseif ([int] $counts[[string] $d.test_mode_count] -gt 0) { $mode = [string] $d.test_mode_line }
    }
    return [ordered]@{ rows = @($rows); mode_line = $mode; read_utc = [string] $Readback.finished_utc }
}

function Get-UiCardView {
    # The card stamp status wrote, row by row, only the fields data desktop.pass_on names. A row this page does not know is
    # shown by its own label: nothing here lists the rows.
    param([Parameter(Mandatory)] $Readback)
    $d = (Get-UiData).desktop
    $card = $Readback.card
    if ($null -eq $card) { return $null }
    $rows = @()
    foreach ($r in @($card.rows | Where-Object { $null -ne $_ })) {
        $row = [ordered]@{}
        foreach ($k in @($d.pass_on)) { if ($r.Contains([string] $k)) { $row[[string] $k] = $r[[string] $k] } }
        $value = [string] $row['value']
        $row['tone'] = $(if ($d.value_tones.ContainsKey($value)) { [string] $d.value_tones[$value] } else { [string] $d.default_tone })
        $id = [string] $row['id']
        if ($d.row_buttons.ContainsKey($id) -and $d.row_buttons[$id] -is [System.Collections.IDictionary] -and $d.row_buttons[$id].ContainsKey($value)) {
            $row['button'] = $d.row_buttons[$id][$value]
            if ($row.button.ContainsKey('text')) { $row['text'] = [string] $row.button.text }
        }
        $rows += , $row
    }
    $word = [string] (@($rows | Where-Object { [string] $_['id'] -ceq 'power' } | ForEach-Object { $_['value'] }) | Select-Object -First 1)
    $power = $(if ($word -and $d.power.ContainsKey($word)) { $d.power[$word] } else { $d.power.default })
    return [ordered]@{ stamped = [bool] $card.stamped; power = $power; rows = @($rows); read_utc = $Readback['finished_utc']; ready = [bool] $card.connect_ready.ready; reasons = @($card.connect_ready.reasons | ForEach-Object { [string] $_ }) }
}

function Get-UiRunTitle {
    # What a run is doing now: its newest step that data desktop.steps has words for, else the action's title.
    # While tools are fetched: the newest step in data tools.steps, with the tool's name and how far the download is.
    param([Parameter(Mandatory)] $Run, [AllowNull()] $Tools)
    $steps = (Get-UiData).desktop.steps
    $toolSteps = (Get-UiData).tools.steps
    $fetch = @(Read-UiEvents -Path $Run.progress | Where-Object { [string] $_.kind -eq 'stage' -and $toolSteps.ContainsKey([string] $_.id) })
    if ($fetch.Count -gt 0) {
        $e = $fetch[-1]
        $label = [string] (@($(if ($null -ne $Tools) { $Tools.rows }) | Where-Object { [string] $_['name'] -ceq [string] $e['tool'] } | ForEach-Object { $_['label'] }) | Select-Object -First 1)
        return ([string] $toolSteps[[string] $e.id]).Replace('{label}', $(if ($label) { $label } else { [string] $e['tool'] })).Replace('{percent}', [string] [int] $e['percent'])
    }
    $seen = @(Read-UiEvents -Path $Run.progress | Where-Object { [string] $_.kind -eq 'stage' -and $steps.ContainsKey([string] $_.id) })
    if ($seen.Count -gt 0) { return [string] $steps[[string] $seen[-1].id] }
    return [string] (Get-UiActions)[[string] $Run.action].title
}

function Get-UiAsked {
    # The confirm event a running verb is waiting on: the ones of this run past the lines already sent; $null when none waits.
    param([Parameter(Mandatory)] $Session)
    $run = $Session.run
    if ($null -eq $run -or $run.finished) { return $null }
    $asked = @(Read-UiEvents -Path $run.progress | Where-Object { [string] $_.kind -eq 'confirm' })
    if ($asked.Count -le [int] $run.answered) { return $null }
    return $asked[[int] $run.answered]
}

function Get-UiPendingConfirm {
    # The name of the phrase a running verb is waiting for.
    param([Parameter(Mandatory)] $Session)
    $asked = Get-UiAsked -Session $Session
    if ($null -eq $asked) { return $null }
    return [string] $asked.id
}

function Set-UiFill {
    # {name} in a question's words, from the running verb's own confirm event (stamp's Confirm-TypedPhrase -Fill): the day of
    # the settings review, for one.
    param([Parameter(Mandatory)] $Session, [AllowEmptyString()][string] $Text)
    $asked = Get-UiAsked -Session $Session
    $fill = $(if ($null -ne $asked) { $asked['fill'] } else { $null })
    if ($fill -is [System.Collections.IDictionary]) { foreach ($k in @($fill.Keys)) { $Text = $Text.Replace("{$k}", [string] $fill[$k]) } }
    return $Text
}

function Get-UiProblemView {
    # D5: a refusal by its NAME, through data refusals; a name data does not know gets the fixed sentence, the name and
    # "see the log". The stamp's own sentence is never used. An error (not a refusal) gets the error sentence.
    # A row with get (the three about a missing or wrong Terraform or Azure CLI) leads to the button that fetches them, where
    # stamp tools has said that this system can (get_offered); everywhere else it stays as it is. When the values file names
    # that program, the line in the values file is what has to change, and it says so.
    param([Parameter(Mandatory)] $Last, [AllowNull()] $Tools)
    $d = Get-UiData
    if ([string] $Last.result -eq 'refused' -and $Last.refusal) {
        $name = [string] $Last.refusal
        if ($d.refusals.known.ContainsKey($name)) {
            $row = $d.refusals.known[$name]
            $button = $null
            if ($row.ContainsKey('action')) { $button = [ordered]@{ label = [string] $row.label; action = [string] $row.action } }
            elseif ($row.ContainsKey('screen')) { $button = [ordered]@{ label = [string] $row.label; screen = [string] $row.screen } }
            $next = [string] $row.next
            $named = @($(if ($row.ContainsKey('get') -and $null -ne $Tools) { $Tools.rows }) | Where-Object { [string] $_['name'] -ceq [string] $row.get.tool -and [bool] $_['needed'] -and [string] $_['source'] -ceq 'values' })
            if ($named.Count -gt 0) { $next = ([string] $d.tools.item_named).Replace('{label}', [string] $named[0]['label']).Replace('{version}', [string] $named[0]['version']).Replace('{key}', [string] $named[0]['values_key']) }
            elseif ($row.ContainsKey('get') -and $null -ne $Tools -and [bool] $Tools.get_offered) { $next = [string] $row.get.next; $button = [ordered]@{ label = [string] $row.get.label; action = [string] $row.get.action } }
            return [ordered]@{ known = $true; name = $name; message = [string] $row.message; next = $next; button = $button }
        }
        return [ordered]@{ known = $false; name = $name; message = [string] $d.refusals.unknown.sentence; next = [string] $d.refusals.unknown.next; button = $null }
    }
    return [ordered]@{ known = $false; name = ''; message = [string] $d.messages.error; next = [string] $d.messages.see_log; button = $null }
}

function Get-UiState {
    # Everything the page shows, as one answer. The page renders it and decides nothing.
    param([Parameter(Mandatory)] $Session)
    $d = Get-UiData
    $run = $Session.run
    $active = ($null -ne $run -and -not $run.finished -and -not $run.quiet)
    $pending = Get-UiPendingConfirm -Session $Session
    $actions = Get-UiActions
    $read = Read-StampRecord -StateDir $Session.state_dir -Waits @(20, 50)   # the page asks again in a moment, so it waits for nobody
    if ([string] $read.state -ceq 'held' -and $null -ne $Session.record_read) { $read = $Session.record_read } elseif ([string] $read.state -cne 'held') { $Session.record_read = $read }
    $current = $read.record
    $unread = ($null -eq $current -and [string] $read.state -cne 'none')   # something is there and can't be used: never "nothing is built"

    # A person who said no at a confirmation has no problem: the page stays where it was, with one line.
    $calm = ($null -ne $Session.last -and [string] $Session.last.result -eq 'refused' -and $d.refusals.known.ContainsKey([string] $Session.last.refusal) -and $d.refusals.known[[string] $Session.last.refusal].ContainsKey('calm'))
    $key = 'nothing_built'
    if ($active) { $key = $(if ($pending) { 'confirm' } else { [string] $actions[[string] $run.action].state_while }) }
    elseif ($null -ne $Session.last -and [string] $Session.last.result -ne 'ok' -and -not $calm) { $key = 'problem' }
    elseif ($unread) { $key = 'record_unread' }
    elseif ($null -ne $current) {
        if ($current.ContainsKey('state') -and [string] $current.state -ne 'applied') { $key = 'built_unfinished' }
        elseif ($null -ne $Session.plan -and @($Session.plan.changes).Count -gt 0) { $key = 'planned_change' }   # a desktop is there, and a plan to change it
        elseif ($null -ne $Session.card -and $Session.card.ready) { $key = [string] $Session.card.power.state }
        else { $key = 'built' }
    }
    elseif ($Session.removed) { $key = 'removed' }
    elseif ([string] $Session.signin -ne 'in') { $key = 'sign_in_first' }
    elseif ($null -ne $Session.plan) { $key = 'planned' }
    $state = $d.states[$key]
    $enforced = ($null -ne $current -and $current.ContainsKey('enforced') -and $current.enforced -eq $true)
    $note = $(if ($calm -and -not $active) { [string] $d.refusals.known[[string] $Session.last.refusal].message } elseif ($state.ContainsKey('note')) { [string] $(if ($enforced) { $d.notes.enforced } else { $d.notes.test_mode }) } else { '' })
    $problem = $null
    $button = $state.button
    if ($key -eq 'problem') { $problem = Get-UiProblemView -Last $Session.last -Tools $Session.tools; $button = $problem.button }

    $confirm = $null
    if ($pending) {
        $c = Get-StampData 'confirmations'
        $about = @()
        $hasButton = $d.confirm.buttons.ContainsKey($pending)
        if ($hasButton -and $d.confirm.button_about.ContainsKey($pending)) { $about = @([string] $d.confirm.button_about[$pending]) }
        elseif ($c.prompts.ContainsKey($pending)) { $about = @($c.prompts[$pending] | ForEach-Object { Set-UiFill -Session $Session -Text ([string] $_) }) }
        if ($pending -ceq 'apply' -and $null -ne $Session.plan) { $about += @($Session.plan['notes'] | Where-Object { $_ }) }   # what the plan's record says a person should know
        $asked = Get-UiAsked -Session $Session
        if ($null -ne $asked -and $asked['note']) { $about += @([string] $asked['note']) }   # what the verb itself adds to its question
        $confirm = [ordered]@{ name = $pending; about = @($about); words = $(if ($hasButton) { '' } else { Set-UiFill -Session $Session -Text ([string] $c.phrases[$pending]) }); button = $(if ($hasButton) { [string] $d.confirm.buttons[$pending] } else { $null }); no = [string] $(if ($d.confirm.no_buttons.ContainsKey($pending)) { $d.confirm.no_buttons[$pending] } else { $d.confirm.not_now }) }
    }

    # Every time of the card as the person's own time, worked out now: tomorrow it needs the day beside it.
    $desktop = $null; $checked = ''
    if ($null -ne $Session.card) {
        $desktop = [ordered]@{}
        foreach ($k in @($Session.card.Keys)) { $desktop[$k] = $Session.card[$k] }
        $desktop.Remove('read_utc')
        $desktop.rows = @(foreach ($r in @($Session.card.rows)) {
                $row = [ordered]@{}
                foreach ($k in @($r.Keys)) { if ($k -cne 'read_utc') { $row[$k] = $r[$k] } }
                $row['when'] = $(if ($r['read_utc']) { ([string] $d.desktop.read_at).Replace('{time}', (Format-PersonTime -Time ([datetime] $r['read_utc']))) } else { '' })
                $row
            })
        if ($Session.card.read_utc) { $checked = ([string] $d.desktop.checked).Replace('{time}', (Format-UiTime ([datetime]::UtcNow - ([datetime] $Session.card.read_utc).ToUniversalTime()).TotalSeconds)) }
    }
    if ($null -ne $run -and -not $run.finished -and [string] $run.view -eq 'card' -and $run.quiet) { $checked = [string] $d.desktop.checking }

    $build = $null
    if ($active -and [string] $run.view -eq 'build') {
        $build = Get-UiBuildView -Build @{ kind = $run.build_kind; running = $true; result = $null; planned = @($run.planned); replaced = @($run.replaced); events = @(Read-UiEvents -Path $run.progress) }
    } elseif ($null -ne $Session.build) { $build = Get-UiBuildView -Build $Session.build }

    $c = Get-StampData 'confirmations'
    $signin = $d.signin.states[[string] $Session.signin]
    return [ordered]@{
        practice  = [bool] $Session.practice
        title     = $(if ($Session.practice) { [string] $d.practice.title_prefix + [string] $d.title } else { [string] $d.title })
        banner    = $(if ($Session.practice) { [string] $d.practice.banner } else { '' })
        state     = $key
        sentence  = [string] $(if ($active -and -not $pending -and $actions[[string] $run.action].ContainsKey('sentence_while')) { $actions[[string] $run.action].sentence_while } else { $state.sentence })
        note      = $note
        tone      = [string] $state.tone
        screen    = $state.screen
        button    = $button
        problem   = $problem
        running   = $(if ($active) { [ordered]@{ action = [string] $run.action; title = $(if ($pending) { [string] $(if ($d.confirm.waiting_for.ContainsKey($pending)) { $d.confirm.waiting_for[$pending] } else { $d.confirm.waiting }) } else { Get-UiRunTitle -Run $run -Tools $Session.tools }); time = (Format-UiTime $run.clock.Elapsed.TotalSeconds) } } else { $null })
        confirm   = $confirm
        notice    = $Session.notice
        update    = (Get-UiNewVersion -Session $Session)
        version   = (Get-UiVersionLine)
        tools     = (Get-UiToolsView -Session $Session -Active $active)
        signin    = [ordered]@{ state = [string] $Session.signin; text = [string] $(if ($Session.signed_out) { $d.signin.signed_out } else { $signin.text }); tone = [string] $(if ($Session.signed_out) { 'info' } else { $signin.tone }); shared = [string] $(if ($null -ne $Session.account -and $Session.account.shared_folder) { $d.signin.shared } else { '' }) }
        plan      = (Get-UiPlanView -Session $Session)
        build     = $build
        can_build = [bool] ($null -ne $Session.plan -and -not $active)
        check     = $Session.check
        desktop   = $desktop
        checked   = $checked
        read_seconds = (Get-UiReadSeconds -Session $Session)
        read_first = [bool] (-not $Session.read_once -and $null -eq $Session.account -and $Session.signin -eq 'unknown')
        account   = (Get-UiAccountView -Session $Session)
        built     = [bool] ($null -ne $current -or $unread)
        remove    = [ordered]@{ about = [string] $c.prompts.undo; verify = $Session.verify }
        screens   = @($d.screens)
        tones     = $d.tones
        texts     = [ordered]@{ signin = [ordered]@{ about = $d.signin.about; button = $d.signin.button; signout = $d.signin.signout }; plan = [ordered]@{ about = $d.plan.about; button = $d.plan.button; again = $d.plan.again; none_yet = $d.plan.none_yet; removals_title = $d.plan.removals_title; settings_title = $d.plan.settings_title; settings_note = $d.plan.settings_note }
            build = [ordered]@{ about = $d.build.about; need_plan = $d.build.need_plan }; check = [ordered]@{ about = $d.check.about; button = $d.check.button; none_yet = $d.check.none_yet }
            desktop = [ordered]@{ about = $d.desktop.about; device_rules_note = $d.desktop.device_rules_note; nothing_line = $d.desktop.nothing_line; none_yet = $d.desktop.none_yet; connect = $d.desktop.power.default.connect; connect_web = $d.desktop.connect_web; opens_as = (Get-UiOpensAs -Session $Session); stop = $d.desktop.stop; stop_about = $d.desktop.stop_about; refresh = $d.desktop.refresh; not_ready_title = $d.desktop.not_ready_title; no_evidence_word = $d.desktop.no_evidence_word }
            remove = [ordered]@{ button = $d.remove.button; nothing_line = $d.remove.nothing_line; after_line = $d.remove.after_line; verify_title = $d.remove.verify_title }
            confirm = [ordered]@{ title = $d.confirm.title; type_line = $d.confirm.type_line; send = $d.confirm.send }
            log = [ordered]@{ show = $d.log.show; caution = $d.log.caution; empty = $d.log.empty; copy = $d.log.copy; copied = $d.log.copied }; see_log = $d.messages.see_log }
    }
}

function Stop-UiQuietRun {
    # A timed read is the only thing the server ever stops: it reads only, so nothing is left locked (D4).
    param([Parameter(Mandatory)] $Session)
    $run = $Session.run
    if ($null -eq $run -or $run.finished -or -not $run.quiet) { return }
    try { if (-not $run.process.HasExited) { $run.process.Kill($true); $null = $run.process.WaitForExit(5000) } } catch { Write-Debug 'the timed read had already ended' }
    Remove-Item -LiteralPath $run.progress -Force -ErrorAction SilentlyContinue   # it can hold the signed-in name
    try { $run.process.Dispose() } catch { Write-Debug 'dispose' }
    $run.finished = $true
    $Session.run = $null
}

function Start-UiRun {
    # Starts `stamp.ps1 <verb>` for one action of data/ui.json. Returns @{ status; body } for the HTTP answer.
    param([Parameter(Mandatory)] $Session, [AllowNull()][AllowEmptyString()][string] $Action, $Writer = [Console]::Out)
    $d = Get-UiData
    $actions = Get-UiActions
    if ($Action -in @($d.never.verbs | ForEach-Object { [string] $_ })) { return @{ status = 403; body = [ordered]@{ ok = $false; name = 'never'; message = "$([string] $d.messages.never) ($Action)" } } }
    if ([string]::IsNullOrEmpty($Action) -or -not $actions.Contains($Action)) { return @{ status = 400; body = [ordered]@{ ok = $false; name = 'unknown-action'; message = [string] $d.messages.unknown_action } } }
    $a = $actions[$Action]
    $quiet = ($a.ContainsKey('quiet') -and [bool] $a.quiet)
    # The owner is gone, or it said close at a question: the run in progress is finished and nothing new starts.
    if ($Session.owner_gone -or $Session.closing) { return @{ status = 409; body = [ordered]@{ ok = $false; name = 'closing'; message = [string] $d.messages.closing } } }
    Update-UiRun -Session $Session
    if ($null -ne $Session.run -and -not $Session.run.finished) {
        if ($quiet) { return @{ status = 200; body = [ordered]@{ ok = $true; skipped = $true } } }
        if ($Session.run.quiet) { Stop-UiQuietRun -Session $Session }   # a click never loses to a timed read
        else { return @{ status = 409; body = [ordered]@{ ok = $false; name = 'busy'; message = [string] $d.messages.busy } } }
    }
    $arguments = @('-NoProfile', '-NonInteractive', '-File', (Join-Path $Session.repo 'stamp.ps1'), [string] $a.verb, '-Values', [string] $Session.values_path)
    $planned = @(); $replaced = @()
    if ($a.ContainsKey('expect_plan') -and [bool] $a.expect_plan) {
        if ($null -eq $Session.plan -or -not $Session.plan.shown) { return @{ status = 409; body = [ordered]@{ ok = $false; name = 'plan-first'; message = [string] $d.messages.plan_first } } }
        $arguments += @('-ExpectPlan', [string] $Session.plan.run_id)
        $planned = @($Session.plan.changes | ForEach-Object { [string] $_.address })
        $replaced = @($Session.plan.changes | Where-Object { [string] $_.action -eq 'replace' } | ForEach-Object { [string] $_.address })
    }
    if (-not (Test-Path -LiteralPath $Session.run_dir)) { New-Item -ItemType Directory -Path $Session.run_dir -Force | Out-Null }
    $Session.run_count++
    $progress = Join-Path $Session.run_dir "progress-$PID-$($Session.run_count).jsonl"
    if (Test-Path -LiteralPath $progress) { Remove-Item -LiteralPath $progress -Force }
    $arguments += @('-Progress', $progress) + @($a.arguments | ForEach-Object { [string] $_ })
    $si = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $si.UseShellExecute = $false; $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.CreateNoWindow = $true
    $si.WorkingDirectory = $Session.repo
    foreach ($x in $arguments) { $si.ArgumentList.Add([string] $x) }
    $p = [System.Diagnostics.Process]::new()
    $p.StartInfo = $si
    # A4: the verb is about to open another program's window. The owner hears it first, while it may still hand on the right
    # to come to the front.
    if ($a.ContainsKey('front') -and [bool] $a.front) { Write-UiAppLine -Session $Session -Name 'front' -Value $null -Writer $Writer }
    $null = $p.Start()
    $view = if ($a.ContainsKey('view')) { [string] $a.view } else { '' }
    $Session.run = @{
        action = $Action; verb = [string] $a.verb; quiet = $quiet; view = $view; build_kind = $(if ($a.ContainsKey('build_kind')) { [string] $a.build_kind } else { 'build' }); planned = @($planned); replaced = @($replaced)
        process = $p; progress = $progress; out = $p.StandardOutput.ReadLineAsync(); err = $p.StandardError.ReadLineAsync(); out_done = $false; err_done = $false
        answered = 0; finished = $false; clock = [System.Diagnostics.Stopwatch]::StartNew()
    }
    if (-not $quiet) {
        $Session.last = $null; $Session.notice = $null
        if ($view -eq 'plan') { $Session.removed = $false }
        if ($view -eq 'build') { $Session.build = $null }
        $Session.log.Add(([string] $d.log.title_line).Replace('{title}', [string] $a.title).Replace('{time}', (Format-PersonTime -Time ([datetime]::UtcNow) -Day)))
    }
    return @{ status = 202; body = [ordered]@{ ok = $true; started = $Action } }
}

function Update-UiRun {
    # Called from the server loop: moves the child's output into the log, and when the child has ended reads what it wrote.
    param([Parameter(Mandatory)] $Session)
    $run = $Session.run
    if ($null -eq $run -or $run.finished) { return }
    Stop-UiRunPastLimit -Session $Session
    foreach ($stream in 'out', 'err') {
        while (-not $run["${stream}_done"] -and $run[$stream].IsCompleted) {
            $line = $null
            try { $line = $run[$stream].GetAwaiter().GetResult() } catch { $line = $null }
            if ($null -eq $line) { $run["${stream}_done"] = $true; break }
            if (-not $run.quiet) { $Session.log.Add(($line -replace '\x1b\[[0-9;]*m', '')) }
            $run[$stream] = $(if ($stream -eq 'out') { $run.process.StandardOutput.ReadLineAsync() } else { $run.process.StandardError.ReadLineAsync() })
        }
    }
    $max = [int] (Get-UiData).log.max_lines
    if ($Session.log.Count -gt $max) { $Session.log.RemoveRange(0, $Session.log.Count - $max) }
    # A run the server ended counts as ended with its own process: what it leaves open (a browser) may hold its output for hours.
    if (-not ((($run.out_done -and $run.err_done) -or $run['limit_hit']) -and $run.process.HasExited)) { return }
    $exit = [int] $run.process.ExitCode
    $run.process.Dispose()
    $run.finished = $true
    Complete-UiRun -Session $Session -Run $run -Exit $exit
}

function Complete-UiRun {
    # A run has ended: its result, the refusal's name, and the part of its read-back or plan record its view shows.
    param([Parameter(Mandatory)] $Session, [Parameter(Mandatory)] $Run, [Parameter(Mandatory)][int] $Exit)
    $d = Get-UiData
    $a = (Get-UiActions)[[string] $Run.action]
    $events = @(Read-UiEvents -Path $Run.progress)
    $runId = ''
    foreach ($e in $events) { if ($e.ContainsKey('run')) { $runId = [string] $e.run; break } }
    $result = switch ($Exit) { 0 { 'ok' } 2 { 'refused' } default { 'failed' } }
    $refusal = ''
    foreach ($e in $events) { if ([string] $e.kind -eq 'end' -and $e.ContainsKey('reason')) { $refusal = [string] $e.reason } }
    if ($Run['limit_hit']) { $result = 'refused'; $refusal = [string] $Run['limit_hit'].Reason }   # the server ended it (Stop-UiRunPastLimit)
    $readback = $null
    if ($runId -match '^[0-9a-f]{12}$') {
        $path = Join-Path $Session.state_dir 'readback' "readback-$($Run.verb)-$runId.json"
        if (Test-Path -LiteralPath $path -PathType Leaf) { try { $readback = Read-JsonFile $path } catch { $readback = $null } }
    }
    $who = @($events | Where-Object { [string] $_.kind -eq 'account' }) | Select-Object -Last 1
    # The CLI still names an account whose sign-in has run out. So "not signed in" is lifted only by the good end of an action
    # that needed the sign-in, never by a read.
    $proved = ($result -eq 'ok' -and $a.ContainsKey('proves_sign_in') -and [bool] $a.proves_sign_in)
    if ($null -ne $who -and ($proved -or [string] $who.state -ceq 'out' -or [string] $Session.signin -cne 'out')) {
        $Session.signin = [string] $who.state
        $Session.account = @{ user = [string] $who['user']; tenant = [string] $who['tenant']; desktop_user = [string] $who['desktop_user']; shared_folder = [bool] $who['shared_folder'] }
        if ([string] $who.state -cne 'out') { $Session.signed_out = $false }
    }
    if ($proved) { $Session.signin = 'in' }
    if ($result -eq 'refused' -and $d.signin.refusals.ContainsKey($refusal)) { $Session.signin = [string] $d.signin.refusals[$refusal] }
    if ($result -eq 'ok' -and [string] $Run.verb -ceq 'signout') { $Session.signed_out = $true }
    if ([string] $Run.view -ceq 'card') { $Session.read_once = $true }   # asked once, whatever came back: without the Azure CLI it would be asked for ever
    if ([string] $Run.view -in 'card', 'build' -and -not $Run.quiet -or $a.ContainsKey('soon')) { $Session.soon = [System.Diagnostics.Stopwatch]::StartNew() }
    if (-not $Run.quiet) { $Session.tools_refused = $false }
    switch ([string] $Run.view) {
        'plan' {
            $Session.plan = $null
            if ($result -eq 'ok') { $Session.build = $null }   # the Build screen is about the new plan now
            $record = Join-Path $Session.state_dir 'plans' "plan-$runId.json"
            if ($result -eq 'ok' -and (Test-Path -LiteralPath $record -PathType Leaf)) {
                $plan = Read-JsonFile $record
                $Session.plan = @{ run_id = $runId; shown = $false; notes = @($(if ($plan.ContainsKey('notes')) { $plan.notes }) | Where-Object { $_ } | ForEach-Object { [string] $_ }); desktop_lost = [bool] ($plan.ContainsKey('desktop_lost') -and $plan.desktop_lost); changes = @($(if ($plan.ContainsKey('changes')) { $plan.changes } else { @() }) | Where-Object { $null -ne $_ } | ForEach-Object { @{ address = [string] $_.address; action = [string] $_.action } }) }
            }
        }
        'build' {
            # A run that changed nothing (a no at the confirmation, a refusal before the first item) leaves no list behind.
            $Session.build = $null
            if (@($events | Where-Object { [string] $_.kind -eq 'resource' }).Count -gt 0) { $Session.build = @{ kind = $Run.build_kind; running = $false; result = $result; planned = @($Run.planned); replaced = @($Run.replaced); events = $events } }
            $Session.card = $null
            if ($result -eq 'ok') { $Session.plan = $null; $Session.check = $null; if ($Run.build_kind -eq 'remove') { $Session.verify = $null } }
        }
        'check' { if ($null -ne $readback) { $Session.check = Get-UiCheckView -Readback $readback } }
        'tools' { if ($null -ne $readback -and $readback.ContainsKey('tools') -and $null -ne $readback.tools) { $Session.tools = $readback.tools } elseif ($result -eq 'refused') { $Session.tools_refused = $true } }   # what stamp tools said is there
        'card' {
            if ($null -ne $readback) { $card = Get-UiCardView -Readback $readback; if ($null -ne $card) { $Session.card = $card } }
            if ($result -eq 'ok' -and $d.desktop.opened.ContainsKey([string] $Run.action)) { $Session.notice = [string] $(if ($Session.practice -and $d.desktop.opened_practice.ContainsKey([string] $Run.action)) { $d.desktop.opened_practice[[string] $Run.action] } else { $d.desktop.opened[[string] $Run.action] }); $Session.notice_for = Get-UiCardWord -Card $Session.card }
            elseif ($Session.notice -and (Get-UiCardWord -Card $Session.card) -cne $Session.notice_for) { $Session.notice = $null }   # the desktop is no longer as that line left it
        }
        'verify' {
            $Session.verify = [ordered]@{ ok = ($result -eq 'ok'); text = $(if ($result -eq 'ok') { [string] $d.remove.verify_ok } else { '' }) }
            if ($result -eq 'ok') { $Session.removed = $true }
        }
    }
    if (-not $Run.quiet) { $Session.last = @{ action = [string] $Run.action; result = $result; refusal = $refusal; exit = $Exit } }
    $Session.run = $null
    try { Remove-Item -LiteralPath $Run.progress -Force -ErrorAction SilentlyContinue } catch { Write-Debug 'progress file already gone' }
    if ($result -eq 'ok' -and $a.ContainsKey('then')) { $null = Start-UiRun -Session $Session -Action ([string] $a.then) }
}

function Send-UiTyped {
    # The typed line, exactly as typed, to the waiting verb. -Button: only for a phrase data confirm.buttons names does the
    # server send the words itself; for every other phrase a button is refused by name.
    param([Parameter(Mandatory)] $Session, [AllowNull()][AllowEmptyString()][string] $Line, [switch] $Button)
    $d = Get-UiData
    $pending = Get-UiPendingConfirm -Session $Session
    if (-not $pending) { return @{ status = 409; body = [ordered]@{ ok = $false; name = 'no-confirm'; message = [string] $d.messages.no_confirm } } }
    if ($Session.owner_gone) { return @{ status = 409; body = [ordered]@{ ok = $false; name = 'closing'; message = [string] $d.messages.closing } } }   # the question has its "no" already
    if ($Button) {
        if (-not $d.confirm.buttons.ContainsKey($pending)) { return @{ status = 403; body = [ordered]@{ ok = $false; name = 'must-be-typed'; message = [string] $d.confirm.must_be_typed } } }
        $Line = [string] (Get-StampData 'confirmations').phrases[$pending]
    }
    if ($null -eq $Line) { $Line = '' }
    if ($Line.Length -gt [int] $d.security.max_typed_length -or $Line -match '[\x00-\x1f]') { return @{ status = 400; body = [ordered]@{ ok = $false; name = 'bad-request'; message = [string] $d.messages.bad_request } } }
    $Session.run.process.StandardInput.WriteLine($Line)
    $Session.run.process.StandardInput.Flush()
    $Session.run.answered = 1 + [int] $Session.run.answered
    return @{ status = 200; body = [ordered]@{ ok = $true } }
}

function Send-UiResponse {
    param([Parameter(Mandatory)] $Context, [Parameter(Mandatory)][int] $Status, [string] $Type = 'application/json; charset=utf-8', [byte[]] $Body = [byte[]]::new(0), [hashtable] $Headers = @{})
    $r = $Context.Response
    try {
        $r.StatusCode = $Status
        $fixed = (Get-UiData).security.headers
        foreach ($k in @($fixed.Keys)) { $r.Headers[[string] $k] = [string] $fixed[$k] }
        foreach ($k in @($Headers.Keys)) { $r.AppendHeader([string] $k, [string] $Headers[$k]) }
        $r.ContentType = $Type
        $r.ContentLength64 = $Body.Length
        if ($Body.Length -gt 0) { $r.OutputStream.Write($Body, 0, $Body.Length) }
    } catch { Write-Debug "response not sent: $($_.Exception.GetType().Name)" }
    finally { try { $r.Close() } catch { Write-Debug 'response already closed' } }
}

function Send-UiJson {
    param([Parameter(Mandatory)] $Context, [Parameter(Mandatory)][int] $Status, [Parameter(Mandatory)] $Value)
    Send-UiResponse -Context $Context -Status $Status -Body ([Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Depth 12 -Compress)))
}

function Read-UiBody {
    # A POST body: JSON, no longer than data max_body_bytes, an object whose ONLY key is -Key (or no key at all when -Key is
    # empty). Anything else is $null: the page may send a verb name and a typed line, and nothing more (D2).
    param([Parameter(Mandatory)] $Request, [AllowEmptyString()][string] $Key)
    $max = [int] (Get-UiData).security.max_body_bytes
    if ($Request.ContentLength64 -gt $max) { return $null }
    $buffer = [byte[]]::new($max + 1)
    $read = 0
    while ($read -le $max) { $n = $Request.InputStream.Read($buffer, $read, $buffer.Length - $read); if ($n -le 0) { break }; $read += $n }
    if ($read -gt $max) { return $null }
    try { $body = [Text.Encoding]::UTF8.GetString($buffer, 0, $read) | ConvertFrom-Json -AsHashtable } catch { return $null }
    if ($body -isnot [System.Collections.IDictionary]) { return $null }
    $keys = @($body.Keys)
    if ($Key -eq '') { if ($keys.Count -ne 0) { return $null }; return @{} }
    if ($keys.Count -ne 1 -or [string] $keys[0] -cne $Key -or $body[$Key] -isnot [string]) { return $null }
    return $body
}

function Invoke-UiRequest {
    # One request. In this order: the Host header, the one-time token, the cookie, the Origin of a POST, then the route.
    param([Parameter(Mandatory)] $Session, [Parameter(Mandatory)] $Context)
    $d = Get-UiData
    $sec = $d.security
    $request = $Context.Request
    $forbidden = { Send-UiResponse -Context $Context -Status 403 -Type 'text/plain; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes([string] $d.messages.forbidden)) }
    try {
        if ([string] $request.Headers['Host'] -cne [string] $Session.host) { & $forbidden; return }
        $path = [string] $request.Url.AbsolutePath
        $method = [string] $request.HttpMethod
        $given = [string] $request.QueryString[[string] $sec.token_parameter]
        if ($method -ceq 'GET' -and $path -ceq '/' -and $given) {
            if (-not (Test-UiSecretEqual -Given $given -Expected $Session.token)) { & $forbidden; return }
            $Session.token = $null   # it works once
            $Session.cookie = New-RunToken
            Send-UiResponse -Context $Context -Status 303 -Headers @{ 'Location' = '/'; 'Set-Cookie' = "$([string] $sec.cookie_name)=$($Session.cookie); HttpOnly; SameSite=Strict; Path=/" }
            return
        }
        $cookie = $request.Cookies[[string] $sec.cookie_name]
        if ($null -eq $cookie -or -not (Test-UiSecretEqual -Given ([string] $cookie.Value) -Expected $Session.cookie)) { & $forbidden; return }
        if ($method -ceq 'GET') {
            if ($sec.files.ContainsKey($path)) {
                $file = Join-Path $Session.repo 'ui' ([string] $sec.files[$path].file)
                Send-UiResponse -Context $Context -Status 200 -Type ([string] $sec.files[$path].type) -Body ([System.IO.File]::ReadAllBytes($file))
                return
            }
            if ($path -ceq '/api/state') { Send-UiJson -Context $Context -Status 200 -Value (Get-UiState -Session $Session); return }
            if ($path -ceq '/api/log') { Send-UiJson -Context $Context -Status 200 -Value ([ordered]@{ lines = @($Session.log.ToArray()) }); return }
            Send-UiJson -Context $Context -Status 404 -Value ([ordered]@{ ok = $false; name = 'not-found' })
            return
        }
        if ($method -cne 'POST') { Send-UiJson -Context $Context -Status 405 -Value ([ordered]@{ ok = $false; name = 'method' }); return }
        if ([string] $request.Headers['Origin'] -cne [string] $Session.origin) { & $forbidden; return }
        $bad = @{ status = 400; body = [ordered]@{ ok = $false; name = 'bad-request'; message = [string] $d.messages.bad_request } }
        $answer = $null
        switch -CaseSensitive ($path) {
            '/api/run' { $body = Read-UiBody -Request $request -Key 'action'; $answer = $(if ($null -eq $body) { $bad } else { Start-UiRun -Session $Session -Action ([string] $body.action) }) }
            '/api/typed' { $body = Read-UiBody -Request $request -Key 'line'; $answer = $(if ($null -eq $body) { $bad } else { Send-UiTyped -Session $Session -Line ([string] $body.line) }) }
            '/api/confirm' { $body = Read-UiBody -Request $request -Key ''; $answer = $(if ($null -eq $body) { $bad } else { Send-UiTyped -Session $Session -Button }) }
            '/api/release' { $body = Read-UiBody -Request $request -Key ''; $answer = $(if ($null -eq $body) { $bad } else { Open-UiReleasePage -Session $Session }) }
            default { $answer = @{ status = 404; body = [ordered]@{ ok = $false; name = 'not-found' } } }
        }
        Send-UiJson -Context $Context -Status ([int] $answer.status) -Value $answer.body
    } catch {
        Write-UiLine -Text "[ui] a request failed: $($_.Exception.Message) ($($_.InvocationInfo.ScriptLineNumber))"   # to the window only, never to the page
        Send-UiJson -Context $Context -Status 500 -Value ([ordered]@{ ok = $false; name = 'error'; message = [string] $d.messages.error })
    }
}

function Get-UiWindowProgram {
    # The first program of data window.programs for this system that exists on this PC, or $null.
    $system = $(if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' })
    $programs = (Get-UiData).window.programs
    if (-not $programs.ContainsKey($system)) { return $null }
    foreach ($p in @($programs[$system])) {
        $path = [System.Environment]::ExpandEnvironmentVariables([string] $p)
        if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
    }
    return $null
}

function Open-UiPage {
    # The page in a window of its own (data window), else in the default browser; without a command interpreter either way.
    # Returns 'window', 'browser' or '' (nothing opened).
    param([Parameter(Mandatory)] $Session, [Parameter(Mandatory)][string] $Address)
    $program = Get-UiWindowProgram
    if ($program) {
        Close-UiWindow -Session $Session   # its cookie has just stopped working
        try {
            $null = New-PrivateDirectory -Path ([string] $Session.profile_dir)   # only this person can read or write it
            $si = [System.Diagnostics.ProcessStartInfo]::new($program)
            $si.UseShellExecute = $false
            foreach ($a in @((Get-UiData).window.arguments)) { $si.ArgumentList.Add(([string] $a).Replace('{address}', $Address).Replace('{profile}', [string] $Session.profile_dir)) }
            $Session.window = [System.Diagnostics.Process]::Start($si)
            $Session.window_clock = [System.Diagnostics.Stopwatch]::StartNew()
            $Session.window_state = 'waiting'
            return 'window'
        } catch { $Session.window = $null; $Session.window_state = '' }
    }
    if (Open-UiBrowser -Address $Address) { return 'browser' }
    return ''
}

function Close-UiWindow {
    # Closes the window this server opened (its own process, by its handle) and nothing else. A run is another process.
    param([Parameter(Mandatory)] $Session)
    $w = $Session.window
    $Session.window = $null
    $Session.window_state = ''
    if ($null -eq $w) { return }
    try {
        if (-not $w.HasExited) {
            $null = $w.CloseMainWindow()
            if (-not $w.WaitForExit([int] (Get-UiData).window.close_wait_ms)) { $w.Kill($true); $null = $w.WaitForExit([int] (Get-UiData).window.close_wait_ms) }
        }
    } catch { Write-Debug 'the window had already closed' }
    finally { $w.Dispose() }
}

function Get-UiWindowNews {
    # What there is to say about the window, each once: 'arrived' (the page used its one-time address, so a person sees it),
    # 'missing' (nothing used the address in time: the program failed, or a policy stopped it) or 'closed' (the person closed
    # a window that had arrived). A program that ends before the page arrives may only have handed it to another process.
    param([Parameter(Mandatory)] $Session)
    if ($Session.window_state -eq 'waiting') {
        if ($null -eq $Session.token) {
            $Session.window_state = 'open'
            if ($null -ne $Session.window -and $Session.window.HasExited) { $Session.window.Dispose(); $Session.window = $null }   # it handed the page on: nothing here can say when that window closes
            return 'arrived'
        }
        if ($Session.window_clock.Elapsed.TotalSeconds -ge [double] (Get-UiData).window.arrive_seconds) { $Session.window_state = ''; return 'missing' }
        return ''
    }
    if ($Session.window_state -eq 'open' -and $null -ne $Session.window -and $Session.window.HasExited) {
        $Session.window.Dispose(); $Session.window = $null; $Session.window_state = ''
        return 'closed'
    }
    return ''
}

function Remove-UiOldProgress {
    # Progress files an earlier start left behind (it was killed in the middle of a run): one can hold the signed-in name. The
    # same rule as for its window folder: only when no process has its number any more, and never this start's own.
    param([Parameter(Mandatory)] $Session)
    if (-not (Test-Path -LiteralPath $Session.run_dir)) { return }
    foreach ($file in @(Get-ChildItem -LiteralPath $Session.run_dir -File -Filter 'progress-*.jsonl')) {
        if ($file.Name -notmatch '^progress-(\d+)-\d+\.jsonl$' -or [int] $Matches[1] -eq $PID) { continue }
        if ($null -eq (Get-Process -Id ([int] $Matches[1]) -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue }
    }
}

function Remove-UiOldProfile {
    # A window folder an earlier start left behind (its PowerShell window was closed with the X): deleted when no process has
    # its number any more. Never the folder of a start that may still be alive.
    param([Parameter(Mandatory)] $Session)
    if (-not (Test-Path -LiteralPath $Session.run_dir)) { return }
    foreach ($dir in @(Get-ChildItem -LiteralPath $Session.run_dir -Directory -Filter 'window-*')) {
        if ($dir.Name -notmatch '^window-(\d+)$' -or [int] $Matches[1] -eq $PID) { continue }
        if ($null -eq (Get-Process -Id ([int] $Matches[1]) -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Remove-UiProfile {
    # The window's own folder (state_dir/ui/window-<this process>), when the server stops. A file still in use stays behind.
    param([Parameter(Mandatory)] $Session)
    if (Test-Path -LiteralPath $Session.profile_dir) { Remove-Item -LiteralPath $Session.profile_dir -Recurse -Force -ErrorAction SilentlyContinue }
}

function Start-UiServer {
    <#
      .SYNOPSIS
      The server loop: 127.0.0.1 only, one thread. It answers requests, moves the running verb's output along, and watches
      the window: Enter makes a new one-time address (the old cookie stops working; the page shows the run in progress);
      Ctrl+C during a run warns once first. Closing the browser does not stop a run, and there is no way to stop one from
      the page: a killed run leaves the state locked.
    #>
    param([Parameter(Mandatory)] $Session, [switch] $NoBrowser, [switch] $App)
    $d = Get-UiData
    $Session.app = [bool] $App
    # A program that owns the server starts it in a folder of its own, and the verbs run in the repository's folder: a
    # state_dir that is no whole path would be two different folders. So it is refused before any folder is made.
    if ($App -and -not [System.IO.Path]::IsPathFullyQualified([string] $Session.state_dir_given)) { throw (New-Refusal 'state-dir-not-full' 'refused: the values file names state_dir without its whole path; under -App it must be a full path') }
    Lock-UiServer -Session $Session
    $opened = Open-LoopbackListener -First $Session.port
    $listener = $opened.listener
    Set-UiPort -Session $Session -Port $opened.port
    $say = { param([string] $Text) Write-UiLine -Text $Text }
    $address = New-UiAddress -Session $Session
    $open = -not $NoBrowser -and -not $App   # a program that owns the server shows the page itself
    Remove-UiOldProfile -Session $Session
    Remove-UiOldProgress -Session $Session
    $show = {
        # The address is printed only when the page has no window of its own: it works once, so a second try with it fails.
        param([string] $Address, [string] $Words)
        if ($open -and (Open-UiPage -Session $Session -Address $Address) -eq 'window') { return }   # what became of it: Get-UiWindowNews
        & $say $Words
        & $say $Address
        & $say ([string] $d.messages.press_enter)
    }
    & $show $address ([string] $d.messages.address)
    $redirected = [Console]::IsInputRedirected
    $lineTask = $null
    $lineReader = $(if ($redirected) { [System.IO.StreamReader]::new([Console]::OpenStandardInput()) } else { $null })
    $inputOpen = $true
    $warned = $false
    if (-not $redirected) { try { [Console]::TreatControlCAsInput = $true } catch { Write-Debug 'no console' } }
    $pending = $null
    $told = $null
    $asked = ''
    try {
        while ($listener.IsListening) {
            if ($null -eq $pending) { $pending = $listener.GetContextAsync() }
            if ($pending.Wait(100)) { $context = $pending.Result; $pending = $null; Invoke-UiRequest -Session $Session -Context $context }
            Update-UiRun -Session $Session
            # A run has ended and nothing follows it: the owner hears how, in data's words (it may have no window to show it in).
            $nowActive = Test-UiRunActive -Session $Session
            # By the result itself, not by having seen the run: one that starts and ends within a round is told too.
            if (-not $nowActive -and $null -ne $Session.last -and -not [object]::ReferenceEquals($Session.last, $told)) {
                $told = $Session.last
                Write-UiAppLine -Session $Session -Name 'ended' -Value ([ordered]@{ result = [string] $Session.last.result; sentence = [string] $d.app.ended[[string] $Session.last.result] })
            }
            # A question waits: the owner hears it once, for when its window is closed.
            $asks = $(if ($nowActive) { [string] (Get-UiPendingConfirm -Session $Session) } else { '' })
            if ($asks -and $asks -cne $asked) { Write-UiAppLine -Session $Session -Name 'question' -Value ([ordered]@{ sentence = [string] $d.app.question }) }
            $asked = $asks
            if (($Session.owner_gone -or $Session.closing) -and ($null -eq $Session.run -or $Session.run.finished)) { break }
            $null = Start-UiToolsLook -Session $Session
            $null = Start-UiVersionLook -Session $Session
            switch (Get-UiWindowNews -Session $Session) {
                'arrived' { & $say ([string] $d.messages.window_opened) }
                'missing' { & $say ([string] $d.messages.window_missing); & $say $address; & $say ([string] $d.messages.press_enter) }
                'closed' {
                    $busy = ($null -ne $Session.run -and -not $Session.run.finished -and -not $Session.run.quiet)
                    & $say ([string] $(if ($busy) { $d.messages.window_closed_run } else { $d.messages.window_closed }))
                }
            }
            $enter = $false; $interrupt = $false
            if ($redirected) {
                if ($inputOpen) {
                    if ($null -eq $lineTask) { $lineTask = $lineReader.ReadLineAsync() }   # not [Console]::In: its ReadLineAsync blocks
                    if ($lineTask.IsCompleted) {
                        $line = $null
                        try { $line = $lineTask.GetAwaiter().GetResult() } catch { $line = $null }   # a pipe that broke is an input that ended
                        $lineTask = $null
                        if ($null -eq $line) { $inputOpen = $false; if ($App) { Set-UiOwnerGone -Session $Session } }
                        elseif (-not $App) { $enter = $true }
                        else {
                            $what = Invoke-UiOwnerLine -Session $Session -Line $line
                            if ($what -ceq 'stop') { break }
                            if ($what -ceq 'address') { $enter = $true }
                        }
                    }
                }
            } else {
                while ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq [ConsoleKey]::Enter) { $enter = $true }
                    elseif ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { $interrupt = $true }
                }
            }
            if ($enter) {
                $address = New-UiAddress -Session $Session
                & $show $address ([string] $d.messages.new_address)
            }
            if ($interrupt) {
                $running = ($null -ne $Session.run -and -not $Session.run.finished -and -not $Session.run.quiet)
                if ((Get-UiInterruptAction -Running $running -Warned $warned) -eq 'warn') { $warned = $true; & $say ([string] $d.messages.run_in_window) }
                else { break }
            }
        }
    } finally {
        if (-not $redirected) { try { [Console]::TreatControlCAsInput = $false } catch { Write-Debug 'no console' } }
        try { $listener.Stop(); $listener.Close() } catch { Write-Debug 'listener already closed' }
        Close-UiWindow -Session $Session   # without the server it is a dead page
        Remove-UiProfile -Session $Session
        Unlock-UiServer -Session $Session
    }
}
