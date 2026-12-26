# The server's side of the app (ui.ps1 -App, lib/ui/Server.ps1, stamp new-version, data/ui.json app and update).
# Kinds: unit (the functions, with scripted writers, transports and starters) and end-to-end against a REAL ui.ps1 process:
# on the fakes (-Offline) for everything a verb does, and with a values file and no verb at all for the two things that
# need a state folder of the test's own (the second server, the line about a new version). The owner that is KILLED is a
# real process of its own, ended with Kill, not a closed pipe. No tenant, and nothing here reaches the network.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    . (Join-Path $RepoRoot 'lib' 'ui' 'Server.ps1')
    $script:Data = Get-StampData 'ui'
    $script:Pwsh = (Get-Process -Id $PID).Path
    $script:AddressPattern = '^http://127\.0\.0\.1:\d+/\?t=\S+$'

    function New-AppStartInfo {
        # ui.ps1 with pipes for all three streams. The environment is the practice one: no fakes of the test's own, and an
        # Azure CLI folder that is empty, so nothing here can find a sign-in.
        param([string[]] $Arguments, [string] $Root = $RepoRoot, [int] $DelayMs = 40)
        $si = [System.Diagnostics.ProcessStartInfo]::new($Pwsh)
        $si.UseShellExecute = $false; $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.CreateNoWindow = $true
        $si.WorkingDirectory = $Root
        foreach ($a in @('-NoProfile', '-NonInteractive', '-File', (Join-Path $Root 'ui.ps1')) + $Arguments) { $si.ArgumentList.Add($a) }
        $si.Environment['STAMP_FAKE_EVENT_DELAY_MS'] = [string] $DelayMs
        foreach ($k in 'STAMP_FAKE_CLIENTS', 'STAMP_FAKE_STATE_DIR') { $null = $si.Environment.Remove($k) }
        $empty = Join-Path $TestDrive 'no-azure'; $null = New-Item -ItemType Directory -Path $empty -Force
        $si.Environment['AZURE_CONFIG_DIR'] = $empty
        return $si
    }
    function New-AppHttp {
        $handler = [System.Net.Http.HttpClientHandler]::new(); $handler.AllowAutoRedirect = $false; $handler.UseCookies = $false; $handler.UseProxy = $false
        $c = [System.Net.Http.HttpClient]::new($handler); $c.Timeout = [timespan]::FromSeconds(30)
        return $c
    }
    function Start-AppUi {
        # The test is the owner: it holds the server's standard input and reads its lines.
        param([string[]] $Arguments = @('-App', '-Offline'), [string] $Root = $RepoRoot, [int] $DelayMs = 40, [switch] $NoAddress)
        $p = [System.Diagnostics.Process]::new(); $p.StartInfo = New-AppStartInfo -Arguments $Arguments -Root $Root -DelayMs $DelayMs
        $null = $p.Start()
        $ui = [pscustomobject]@{ Process = $p; Pid = $p.Id; Lines = [System.Collections.Generic.List[string]]::new(); Pending = $p.StandardOutput.ReadLineAsync(); Origin = $null; Cookie = $null; Client = (New-AppHttp); LinesFile = $null }
        if (-not $NoAddress) { Enter-AppUi -Ui $ui -Address (Wait-AppLine -Ui $ui -Pattern $AddressPattern) }
        return $ui
    }
    function Read-AppLines {
        # Moves what the server has written so far into Lines (from the pipe, or from the file a killed owner kept).
        param($Ui)
        if ($Ui.LinesFile) { $Ui.Lines.Clear(); if (Test-Path -LiteralPath $Ui.LinesFile) { foreach ($l in @(Get-Content -LiteralPath $Ui.LinesFile)) { $Ui.Lines.Add([string] $l) } }; return }
        while ($null -ne $Ui.Pending -and $Ui.Pending.Wait(50)) {
            $line = $Ui.Pending.Result
            if ($null -eq $line) { $Ui.Pending = $null; break }
            $Ui.Lines.Add($line)
            $Ui.Pending = $Ui.Process.StandardOutput.ReadLineAsync()
        }
    }
    function Wait-AppLine {
        # The first line from -From on that matches; throws with everything seen when none comes.
        param($Ui, [string] $Pattern, [int] $From = 0, [int] $Seconds = 90)
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        while ([datetime]::UtcNow -lt $until) {
            Read-AppLines -Ui $Ui
            for ($i = $From; $i -lt $Ui.Lines.Count; $i++) { if ($Ui.Lines[$i] -match $Pattern) { return $Ui.Lines[$i] } }
            Start-Sleep -Milliseconds 100
        }
        throw "no line like $Pattern. Lines: $($Ui.Lines -join ' | ')"
    }
    function Send-App {
        param($Ui, [string] $Method = 'GET', [Parameter(Mandatory)][string] $Path, [string] $Body, [switch] $NoOrigin, [switch] $NoCookie)
        $m = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), "$($Ui.Origin)$Path")
        if ($Ui.Cookie -and -not $NoCookie) { $null = $m.Headers.TryAddWithoutValidation('Cookie', "$([string] $Data.security.cookie_name)=$($Ui.Cookie)") }
        if ($Method -ceq 'POST' -and -not $NoOrigin) { $null = $m.Headers.TryAddWithoutValidation('Origin', $Ui.Origin) }
        if ($PSBoundParameters.ContainsKey('Body')) { $m.Content = [System.Net.Http.StringContent]::new($Body, [Text.Encoding]::UTF8, 'application/json') }
        $r = $Ui.Client.SendAsync($m).GetAwaiter().GetResult()
        $text = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $json = $null
        try { $json = $text | ConvertFrom-Json -AsHashtable } catch { $json = $null }
        $cookie = $null
        $values = $null
        if ($r.Headers.TryGetValues('Set-Cookie', [ref] $values)) { $cookie = (([string] (@($values)[0])) -split ';')[0].Split('=', 2)[1] }
        return [pscustomobject]@{ Status = [int] $r.StatusCode; Text = $text; Json = $json; SetCookie = $cookie }
    }
    function Enter-AppUi {
        param($Ui, [string] $Address)
        $u = [uri] $Address
        $Ui.Origin = "http://$($u.Host):$($u.Port)"
        $r = Send-App -Ui $Ui -Path $u.PathAndQuery -NoCookie
        $r.Status | Should -Be 303
        $Ui.Cookie = $r.SetCookie
    }
    function Get-AppState { param($Ui) (Send-App -Ui $Ui -Path '/api/state').Json }
    function Start-AppAction { param($Ui, [string] $Action) Send-App -Ui $Ui -Method POST -Path '/api/run' -Body (@{ action = $Action } | ConvertTo-Json -Compress) }
    function Wait-AppState {
        param($Ui, [string[]] $State, [int] $Seconds = 180)
        $seen = [System.Collections.Generic.List[object]]::new()
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        while ([datetime]::UtcNow -lt $until) {
            $s = Get-AppState -Ui $Ui
            $seen.Add($s)
            if ([string] $s.state -in $State) { return @($seen.ToArray()) }   # one answer only comes back as itself: callers wrap in @()
            Start-Sleep -Milliseconds 80
        }
        throw "waited for $($State -join ', '); still $($seen[-1].state). Log: $((Send-App -Ui $Ui -Path '/api/log').Text)"
    }
    function Get-AppWorld {
        # The practice world's folder, from a read-back path in the log (the one place a path may show).
        param($Ui)
        $log = (Send-App -Ui $Ui -Path '/api/log').Json.lines -join "`n"
        if ($log -match 'read-back (?<root>.+?)[\\/]state[\\/]readback[\\/]') { return $Matches['root'] }
        throw 'no read-back path in the log yet'
    }
    function Step-AppToPlan {
        # Sign in and plan on the fakes; returns the world's folder.
        param($Ui)
        (Start-AppAction -Ui $Ui -Action 'signin').Status | Should -Be 202
        @(Wait-AppState -Ui $Ui -State 'nothing_built', 'problem')[-1].state | Should -Be 'nothing_built'
        (Start-AppAction -Ui $Ui -Action 'plan').Status | Should -Be 202
        @(Wait-AppState -Ui $Ui -State 'planned', 'problem')[-1].state | Should -Be 'planned'
        return (Get-AppWorld -Ui $Ui)
    }
    function Wait-AppGone {
        # Whether the process with this number has ended within the time. It may be nobody's child any more.
        param([int] $Id, [int] $Seconds = 240)
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        while ([datetime]::UtcNow -lt $until) {
            $p = Get-Process -Id $Id -ErrorAction SilentlyContinue
            if ($null -eq $p -or $p.HasExited) { return $true }
            Start-Sleep -Milliseconds 200
        }
        return $false
    }
    function Stop-AppUi {
        param($Ui)
        if ($null -eq $Ui) { return }
        try { $p = Get-Process -Id $Ui.Pid -ErrorAction SilentlyContinue; if ($null -ne $p) { $p.Kill($true) } } catch { Write-Debug 'already ended' }
        if ($null -ne $Ui.PSObject.Properties['Owner'] -and $null -ne $Ui.Owner) { try { $Ui.Owner.Kill($true) } catch { Write-Debug 'already ended' } }
        $Ui.Client.Dispose()
    }
    function Get-AppRecords {
        # What a run left in the world: the read-backs of a verb, the locks nobody holds, the files of a run in progress.
        param([string] $World, [string] $Verb)
        $state = Join-Path $World 'state'
        $held = @()
        foreach ($f in @(Get-ChildItem -LiteralPath $state -Recurse -File -Filter '*.lock' -ErrorAction SilentlyContinue)) {
            try { ([System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)).Dispose() } catch { $held += $f.Name }
        }
        return [pscustomobject]@{
            Readbacks = @(Get-ChildItem -LiteralPath (Join-Path $state 'readback') -Filter "readback-$Verb-*.json" -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json -AsHashtable -Depth 32 })
            Held      = @($held)
            ServerLock = (Test-Path -LiteralPath (Join-Path $state 'ui' ([string] $Data.app.server_lock)))
            Progress  = @(Get-ChildItem -LiteralPath (Join-Path $state 'ui') -Filter 'progress-*.jsonl' -ErrorAction SilentlyContinue).Count
            Current   = $(if (Test-Path -LiteralPath (Join-Path $state 'current.json')) { Get-Content -LiteralPath (Join-Path $state 'current.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 32 } else { $null })
        }
    }

    # The owner that gets killed: a process of its own that starts the server with pipes, as the app will, keeps the
    # server's lines in a file and then only waits. It is ended with Kill (never its tree): the server must go on alone.
    $script:OwnerScript = Join-Path $TestDrive 'owner.ps1'
    Set-Content -LiteralPath $OwnerScript -Value @'
param([string] $Config)
$c = Get-Content -LiteralPath $Config -Raw | ConvertFrom-Json
$si = [System.Diagnostics.ProcessStartInfo]::new([string] $c.program)
$si.UseShellExecute = $false; $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.CreateNoWindow = $true
$si.WorkingDirectory = [string] $c.root
foreach ($a in @($c.arguments)) { $si.ArgumentList.Add([string] $a) }
foreach ($k in @($c.remove)) { $null = $si.Environment.Remove([string] $k) }
foreach ($k in @($c.set.PSObject.Properties)) { $si.Environment[$k.Name] = [string] $k.Value }
$p = [System.Diagnostics.Process]::Start($si)
[System.IO.File]::WriteAllText([string] $c.pid_file, [string] $p.Id)
while ($null -ne ($line = $p.StandardOutput.ReadLine())) { [System.IO.File]::AppendAllText([string] $c.lines_file, "$line`n") }
Start-Sleep -Seconds 3600
'@
    function Start-OwnedUi {
        param([string[]] $Arguments = @('-App', '-Offline'), [int] $DelayMs = 40)
        $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $si = New-AppStartInfo -Arguments $Arguments -DelayMs $DelayMs
        $config = Join-Path $TestDrive "owner-$id.json"
        $lines = Join-Path $TestDrive "owner-$id.lines"
        $pidFile = Join-Path $TestDrive "owner-$id.pid"
        [ordered]@{ program = $Pwsh; root = $RepoRoot; arguments = @($si.ArgumentList); remove = @('STAMP_FAKE_CLIENTS', 'STAMP_FAKE_STATE_DIR'); set = [ordered]@{ STAMP_FAKE_EVENT_DELAY_MS = [string] $DelayMs; AZURE_CONFIG_DIR = [string] $si.Environment['AZURE_CONFIG_DIR'] }; pid_file = $pidFile; lines_file = $lines } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $config
        $osi = [System.Diagnostics.ProcessStartInfo]::new($Pwsh)
        $osi.UseShellExecute = $false; $osi.RedirectStandardInput = $true; $osi.RedirectStandardOutput = $true; $osi.RedirectStandardError = $true; $osi.CreateNoWindow = $true
        foreach ($a in @('-NoProfile', '-NonInteractive', '-File', $OwnerScript, $config)) { $osi.ArgumentList.Add($a) }
        $owner = [System.Diagnostics.Process]::Start($osi)
        $until = [datetime]::UtcNow.AddSeconds(60)
        while (-not (Test-Path -LiteralPath $pidFile) -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 100 }
        $ui = [pscustomobject]@{ Process = $null; Pid = [int] (Get-Content -LiteralPath $pidFile -Raw); Lines = [System.Collections.Generic.List[string]]::new(); Pending = $null; Origin = $null; Cookie = $null; Client = (New-AppHttp); LinesFile = $lines; Owner = $owner }
        Enter-AppUi -Ui $ui -Address (Wait-AppLine -Ui $ui -Pattern $AddressPattern)
        return $ui
    }
    function Stop-Owner {
        # The owner is KILLED: its process, alone. Not a polite end of input, and not its children.
        param($Ui)
        $Ui.Owner.Kill()
        $null = $Ui.Owner.WaitForExit(10000)
        $Ui.Owner.HasExited | Should -BeTrue
    }
    function New-AppValues {
        # A values file of the test's own, for a server that runs no verb: a state folder and nothing a tenant has.
        param([string] $Name, [hashtable] $More = @{})
        $dir = Join-Path $TestDrive $Name; $null = New-Item -ItemType Directory -Path (Join-Path $dir 'state' 'ui') -Force
        $v = @{ state_dir = (Join-Path $dir 'state') } + $More
        $path = Join-Path $dir 'values.json'
        $v | ConvertTo-Json | Set-Content -LiteralPath $path
        return [pscustomobject]@{ Path = $path; State = (Join-Path $dir 'state'); Ui = (Join-Path $dir 'state' 'ui'); Record = (Join-Path $dir 'state' ([string] (Get-StampData 'live-clients').releases.record_file)) }
    }
    function Set-SeenVersion {
        # What stamp new-version leaves in the state folder, written by hand.
        param([string] $StateDir, [string] $Tag, [datetime] $Looked = [datetime]::UtcNow, [hashtable] $More = @{})
        (@{ looked_utc = $Looked.ToUniversalTime().ToString('o'); tag = $Tag } + $More) | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $StateDir ([string] (Get-StampData 'live-clients').releases.record_file))
    }
    function New-ScriptedReleases {
        # The REAL live client set (New-StampClients with the fakes off, as stamp.ps1 builds it) on a transport that answers
        # what the test says and keeps every request as it was on the wire (the headers are copied at that moment: the
        # client blanks the token afterwards). -During runs inside the transport, while the question is out.
        param([int] $Status = 200, [string] $Body = '', [hashtable] $Headers = @{}, [switch] $Throws, [scriptblock] $During)
        $seen = [System.Collections.Generic.List[object]]::new()
        $answer = @{ status = $Status; body = $Body; headers = $Headers; throws = [bool] $Throws; seen = $seen; during = $During }
        $transport = { param($Request) $answer.seen.Add(@{ method = [string] $Request.method; url = [string] $Request.url; headers = @{} + $Request.headers }); if ($answer.during) { & $answer.during }; if ($answer.throws) { throw [System.Net.Http.HttpRequestException]::new('no network') }; return [ordered]@{ status = $answer.status; headers = $answer.headers; body = $answer.body } }.GetNewClosure()
        $saved = $env:STAMP_FAKE_CLIENTS
        try { $env:STAMP_FAKE_CLIENTS = $null; $clients = New-StampClients -Transport $transport } finally { $env:STAMP_FAKE_CLIENTS = $saved }
        $clients.kind | Should -Be 'live'
        return [pscustomobject]@{ Releases = $clients.releases; Seen = $seen }
    }
}

Describe 'A1 (unit): one write function, and it survives a dead output' {
    It 'a write to a broken pipe ends nothing; twin: the same writer, written to directly, throws' {
        $dead = [System.IO.StreamWriter]::new([System.IO.MemoryStream]::new()); $dead.Dispose()   # every write to it throws, as a broken pipe does
        { Write-UiLine -Text 'front' -Writer $dead } | Should -Not -Throw
        { Write-UiAppLine -Session @{ app = $true } -Name 'front' -Value $null -Writer $dead } | Should -Not -Throw
        { $dead.WriteLine('front') } | Should -Throw -Because 'twin: the writer is a dead one'
    }
    It 'no other write to the window is left in the server: every line goes through Write-UiLine' {
        $text = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'ui' 'Server.ps1') -Raw
        $text | Should -Not -Match 'Write-Information|Write-Host|Write-Output|\[Console\]::(Out\.)?Write'
        @([regex]::Matches($text, '\[Console\]::Out')).Count | Should -Be @([regex]::Matches($text, '\$Writer = \[Console\]::Out')).Count -Because 'the console is named only as the default writer'
    }
    It 'the lines for the owner are data''s words, and only a server with an owner writes them' {
        $w = [System.IO.StringWriter]::new()
        Write-UiAppLine -Session @{ app = $true } -Name 'front' -Value $null -Writer $w
        Write-UiAppLine -Session @{ app = $true } -Name 'ended' -Value ([ordered]@{ result = 'ok' }) -Writer $w
        @($w.ToString() -split "\r?\n" | Where-Object { $_ }) | Should -Be @('front', 'ended {"result":"ok"}')
        $none = [System.IO.StringWriter]::new()
        Write-UiAppLine -Session @{ app = $false } -Name 'front' -Value $null -Writer $none
        $none.ToString() | Should -BeNullOrEmpty -Because 'twin: without -App nothing is written'
    }
    It 'data marks the actions that open another program''s window: sign in and both ways to connect, and no other' {
        $actions = Get-UiActions
        @($actions.Keys | Where-Object { $actions[$_].ContainsKey('front') -and $actions[$_].front } | Sort-Object) | Should -Be @('connect', 'connect-web', 'signin')
        [string] $actions.signin.sentence_while | Should -Be 'Your browser has opened for the sign-in. Not there? Look for it in the taskbar.'
        @($actions.Keys | Where-Object { $actions[$_].ContainsKey('limit_seconds') }) | Should -Be @('signin') -Because 'only an action that writes nothing may be ended'
        $Data.refusals.known.ContainsKey('signin-not-finished') | Should -BeTrue
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'ui' 'Server.ps1') -Raw) | Should -Match "New-Refusal 'signin-not-finished'"
        $Data.refusals.known.ContainsKey('ui-already-running') | Should -BeTrue
    }
}

Describe 'A1 (end-to-end, a real ui.ps1 -App -Offline): close' {
    AfterEach { Stop-AppUi -Ui $script:ui; $script:ui = $null }
    It 'close while nothing runs: the server stops with 0 and leaves no lock; twin: any other line stops nothing' {
        $script:ui = Start-AppUi
        $world = Step-AppToPlan -Ui $ui
        (Get-AppRecords -World $world -Verb 'plan').ServerLock | Should -BeTrue -Because 'a living server holds its lock'
        $ui.Process.StandardInput.WriteLine('clos'); $ui.Process.StandardInput.WriteLine('close now'); $ui.Process.StandardInput.Flush()
        $ui.Process.WaitForExit(3000) | Should -BeFalse -Because 'twin: a line that is not close'
        (Get-AppState -Ui $ui).state | Should -Be 'planned'
        $ui.Process.StandardInput.WriteLine('close'); $ui.Process.StandardInput.Flush()
        $ui.Process.WaitForExit(30000) | Should -BeTrue
        $ui.Process.ExitCode | Should -Be 0
        $after = Get-AppRecords -World $world -Verb 'plan'
        $after.ServerLock | Should -BeFalse
        $after.Held | Should -BeNullOrEmpty
    }
    It 'an empty line is a new one-time address, and the old cookie stops working' {
        $script:ui = Start-AppUi
        $old = $ui.Cookie
        $from = $ui.Lines.Count
        $ui.Process.StandardInput.WriteLine(''); $ui.Process.StandardInput.Flush()
        $next = Wait-AppLine -Ui $ui -Pattern $AddressPattern -From $from
        (Get-AppState -Ui $ui) | Should -BeNullOrEmpty -Because 'the old cookie is dead'
        Enter-AppUi -Ui $ui -Address $next
        $ui.Cookie | Should -Not -Be $old
        (Get-AppState -Ui $ui).state | Should -Be 'sign_in_first'
    }
    It 'close while something runs: one line of data''s words, and the run goes on to its end; front comes before the sign-in and before nothing else' {
        $script:ui = Start-AppUi -DelayMs 120
        (Start-AppAction -Ui $ui -Action 'signin').Status | Should -Be 202
        $seen = @(Wait-AppState -Ui $ui -State 'nothing_built', 'problem')
        $seen[-1].state | Should -Be 'nothing_built'
        @($seen | Where-Object { $_.running } | ForEach-Object { [string] $_.sentence } | Select-Object -Unique) | Should -Be @('Your browser has opened for the sign-in. Not there? Look for it in the taskbar.')
        (Start-AppAction -Ui $ui -Action 'plan').Status | Should -Be 202
        $planning = @(Wait-AppState -Ui $ui -State 'planned', 'problem')
        @($planning | Where-Object { $_.running } | ForEach-Object { [string] $_.sentence } | Select-Object -Unique) | Should -Be @('Working on it.') -Because 'twin: an action without a sentence of its own'
        $world = Get-AppWorld -Ui $ui
        (Start-AppAction -Ui $ui -Action 'apply').Status | Should -Be 202
        $null = Wait-AppState -Ui $ui -State 'confirm', 'problem'
        (Send-App -Ui $ui -Method POST -Path '/api/confirm' -Body '{}').Status | Should -Be 200
        $null = Wait-AppState -Ui $ui -State 'building'
        $ui.Process.StandardInput.WriteLine('close'); $ui.Process.StandardInput.Flush()
        $line = Wait-AppLine -Ui $ui -Pattern '^running \{'
        $said = $line.Substring('running '.Length) | ConvertFrom-Json -AsHashtable
        $said.sentence | Should -Be ([string] $Data.app.close.sentence)
        $said.keep | Should -Be 'Keep the window'
        $said.leave | Should -Be 'Close the window, the work goes on'
        $said.action | Should -Be 'apply'
        $ui.Process.HasExited | Should -BeFalse
        $end = Wait-AppLine -Ui $ui -Pattern '^ended \{' -From ($ui.Lines.IndexOf($line) + 1) -Seconds 240
        $ended = $end.Substring('ended '.Length) | ConvertFrom-Json -AsHashtable
        $ended.result | Should -Be 'ok'
        $ended.sentence | Should -Be ([string] $Data.app.ended.ok)
        (Get-AppRecords -World $world -Verb 'apply').Current.state | Should -Be 'applied'
        Read-AppLines -Ui $ui
        @($ui.Lines | Where-Object { $_ -ceq 'front' }).Count | Should -Be 1 -Because 'the sign-in opens a window; plan and build open none'
        $ui.Lines.IndexOf('front') | Should -BeLessThan ($ui.Lines.IndexOf($line))
        $ui.Process.StandardInput.WriteLine('close'); $ui.Process.StandardInput.Flush()
        $ui.Process.WaitForExit(30000) | Should -BeTrue
        $ui.Process.ExitCode | Should -Be 0
    }
    It 'close at a question: the answer is no, the server waits for the run''s end and stops with 0' {
        $script:ui = Start-AppUi
        $world = Step-AppToPlan -Ui $ui
        (Start-AppAction -Ui $ui -Action 'apply').Status | Should -Be 202
        $null = Wait-AppState -Ui $ui -State 'confirm', 'problem'
        $ui.Process.HasExited | Should -BeFalse -Because 'twin: a question alone ends nothing'
        $asked = Wait-AppLine -Ui $ui -Pattern '^question \{' -Seconds 10
        ($asked.Substring('question '.Length) | ConvertFrom-Json -AsHashtable).sentence | Should -Be ([string] $Data.app.question)
        $ui.Process.StandardInput.WriteLine('close'); $ui.Process.StandardInput.Flush()
        $ui.Process.WaitForExit(60000) | Should -BeTrue
        $ui.Process.ExitCode | Should -Be 0
        Read-AppLines -Ui $ui
        @($ui.Lines | Where-Object { $_ -match '^running ' }) | Should -BeNullOrEmpty
        @($ui.Lines | Where-Object { $_ -match '^question ' }).Count | Should -Be 1 -Because 'said once for each question'
        $after = Get-AppRecords -World $world -Verb 'apply'
        $after.Readbacks.Count | Should -Be 1
        $after.Readbacks[0].result | Should -Be 'refused'
        $after.Readbacks[0].refusal | Should -Be 'confirm-phrase-empty'
        $after.Current | Should -BeNullOrEmpty -Because 'nothing was built'
        $after.Held | Should -BeNullOrEmpty
        $after.ServerLock | Should -BeFalse
        $after.Progress | Should -Be 0
    }
}

Describe 'A1 (end-to-end, a real ui.ps1 -App -Offline): the owner is KILLED' {
    AfterEach { Stop-AppUi -Ui $script:ui; $script:ui = $null }
    It 'during an apply: the run is finished, never killed; then a finished record, no lock and no process' {
        $script:ui = Start-OwnedUi -DelayMs 120
        $world = Step-AppToPlan -Ui $ui
        (Start-AppAction -Ui $ui -Action 'apply').Status | Should -Be 202
        $null = Wait-AppState -Ui $ui -State 'confirm', 'problem'
        (Send-App -Ui $ui -Method POST -Path '/api/confirm' -Body '{}').Status | Should -Be 200
        $until = [datetime]::UtcNow.AddSeconds(120)
        do { Start-Sleep -Milliseconds 100; $s = Get-AppState -Ui $ui } while ([datetime]::UtcNow -lt $until -and -not ($s.state -ceq 'building' -and $s.build -and [int] $s.build.done -ge 1))
        $s.state | Should -Be 'building'
        [int] $s.build.done | Should -BeLessThan ([int] $s.build.total) -Because 'the owner dies in the middle'
        Stop-Owner -Ui $ui
        # While it finishes, the page (still open somewhere) can start nothing new.
        $until = [datetime]::UtcNow.AddSeconds(10)
        do { $more = Start-AppAction -Ui $ui -Action 'readback'; $more.Status | Should -Be 409; Start-Sleep -Milliseconds 100 } while ($more.Json.name -cne 'closing' -and [datetime]::UtcNow -lt $until)
        $more.Json.name | Should -Be 'closing'
        (Wait-AppGone -Id $ui.Pid) | Should -BeTrue -Because 'the server ends by itself when the run has ended'
        $after = Get-AppRecords -World $world -Verb 'apply'
        $after.Readbacks.Count | Should -Be 1
        $after.Readbacks[0].result | Should -Be 'ok'
        $after.Current.state | Should -Be 'applied'
        $after.Held | Should -BeNullOrEmpty
        $after.ServerLock | Should -BeFalse
        $after.Progress | Should -Be 0 -Because 'the server saw the verb''s process end before it ended itself'
    }
    It 'at a question: it is answered with no at once; then a finished record, no lock and no process' {
        $script:ui = Start-OwnedUi
        $world = Step-AppToPlan -Ui $ui
        (Start-AppAction -Ui $ui -Action 'apply').Status | Should -Be 202
        @(Wait-AppState -Ui $ui -State 'confirm', 'problem')[-1].confirm.name | Should -Be 'apply'
        Stop-Owner -Ui $ui
        (Wait-AppGone -Id $ui.Pid -Seconds 60) | Should -BeTrue
        $after = Get-AppRecords -World $world -Verb 'apply'
        $after.Readbacks.Count | Should -Be 1
        $after.Readbacks[0].result | Should -Be 'refused'
        $after.Readbacks[0].refusal | Should -Be 'confirm-phrase-empty'
        $after.Current | Should -BeNullOrEmpty
        $after.Held | Should -BeNullOrEmpty
        $after.ServerLock | Should -BeFalse
        $after.Progress | Should -Be 0
    }
    It 'before a question comes: the question that comes later is answered with no at once; then a finished record, no lock and no process' {
        $script:ui = Start-OwnedUi
        $world = Step-AppToPlan -Ui $ui
        (Start-AppAction -Ui $ui -Action 'apply').Status | Should -Be 202
        $s = Get-AppState -Ui $ui
        $s.confirm | Should -BeNullOrEmpty -Because 'the verb has only just been started: it has asked nothing yet'
        $s.running.action | Should -Be 'apply'
        Stop-Owner -Ui $ui
        (Wait-AppGone -Id $ui.Pid -Seconds 60) | Should -BeTrue
        $after = Get-AppRecords -World $world -Verb 'apply'
        $after.Readbacks.Count | Should -Be 1
        $after.Readbacks[0].result | Should -Be 'refused'
        $after.Readbacks[0].refusal | Should -Be 'confirm-phrase-empty' -Because 'the run did reach its question, and got the no'
        $after.Current | Should -BeNullOrEmpty
        $after.Held | Should -BeNullOrEmpty
        $after.ServerLock | Should -BeFalse
        $after.Progress | Should -Be 0
    }
    It 'with nothing running the server ends at once' {
        $script:ui = Start-OwnedUi
        Stop-Owner -Ui $ui
        (Wait-AppGone -Id $ui.Pid -Seconds 30) | Should -BeTrue
    }
    It 'twin: a server that was not started with -App goes on waiting at the question for ever, and holds the run' {
        $script:ui = Start-OwnedUi -Arguments @('-NoBrowser', '-Offline')
        $world = Step-AppToPlan -Ui $ui
        (Start-AppAction -Ui $ui -Action 'apply').Status | Should -Be 202
        $null = Wait-AppState -Ui $ui -State 'confirm', 'problem'
        Stop-Owner -Ui $ui
        (Wait-AppGone -Id $ui.Pid -Seconds 12) | Should -BeFalse
        (Get-AppState -Ui $ui).state | Should -Be 'confirm'
        (Get-AppRecords -World $world -Verb 'apply').Readbacks.Count | Should -Be 0 -Because 'no record: the run is not finished'
    }
}

Describe 'A1: Sign in left alone ends after its limit (data actions.signin.limit_seconds)' {
    BeforeAll {
        # A copy of the stamp whose data has a limit no sign-in can meet, and a stand-in for the program that opens a browser.
        $script:Copy = Join-Path $TestDrive 'copy'; $null = New-Item -ItemType Directory -Path $Copy
        foreach ($n in 'data', 'lib', 'signers', 'ui', 'tests', 'stamp.ps1', 'ui.ps1', 'readback.schema.json') { Copy-Item -LiteralPath (Join-Path $RepoRoot $n) -Destination $Copy -Recurse }
        $j = Get-Content -LiteralPath (Join-Path $Copy 'data' 'ui.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 32
        $j.actions.signin.limit_seconds = 0.05
        $j | ConvertTo-Json -Depth 32 | Set-Content -LiteralPath (Join-Path $Copy 'data' 'ui.json')
    }
    AfterEach { Stop-AppUi -Ui $script:ui; $script:ui = $null }
    It 'under -App the sign-in is ended and the page says so in data''s words; nothing is left running' {
        $script:ui = Start-AppUi -Root $Copy
        (Start-AppAction -Ui $ui -Action 'signin').Status | Should -Be 202
        $s = @(Wait-AppState -Ui $ui -State 'problem', 'nothing_built')[-1]
        $s.state | Should -Be 'problem'
        $s.problem.name | Should -Be 'signin-not-finished'
        $s.problem.message | Should -Be 'The sign-in was not finished in time, so it was ended. Nothing was changed.'
        $s.problem.button.action | Should -Be 'signin'
        $s.running | Should -BeNullOrEmpty
        Wait-AppLine -Ui $ui -Pattern '^ended \{"result":"refused"' | Should -Not -BeNullOrEmpty
    }
    It 'twin: the same data without -App ends no sign-in' {
        $script:ui = Start-AppUi -Root $Copy -Arguments @('-NoBrowser', '-Offline')
        (Start-AppAction -Ui $ui -Action 'signin').Status | Should -Be 202
        @(Wait-AppState -Ui $ui -State 'problem', 'nothing_built')[-1].state | Should -Be 'nothing_built'
    }
    It 'unit: only a run past its limit is ended, only under -App, and only an action data gives a limit' {
        $sleeper = { $p = [System.Diagnostics.ProcessStartInfo]::new($Pwsh); $p.UseShellExecute = $false; $p.RedirectStandardOutput = $true; foreach ($a in '-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 120') { $p.ArgumentList.Add($a) }; [System.Diagnostics.Process]::Start($p) }
        $limit = [double] (Get-UiActions).signin.limit_seconds
        $limit | Should -BeGreaterThan 60
        $cases = @(
            @{ name = 'past the limit'; app = $true; action = 'signin'; seconds = $limit + 1; ended = $true }
            @{ name = 'within the limit'; app = $true; action = 'signin'; seconds = $limit - 30; ended = $false }
            @{ name = 'no owner'; app = $false; action = 'signin'; seconds = $limit + 1; ended = $false }
            @{ name = 'an action with no limit'; app = $true; action = 'apply'; seconds = 100000; ended = $false }
        )
        foreach ($c in $cases) {
            $p = & $sleeper
            try {
                $clock = [pscustomobject]@{ Elapsed = [timespan]::FromSeconds($c.seconds) }
                $session = @{ app = $c.app; log = [System.Collections.Generic.List[string]]::new(); run = @{ action = $c.action; finished = $false; process = $p; clock = $clock } }
                Stop-UiRunPastLimit -Session $session
                $p.WaitForExit($(if ($c.ended) { 10000 } else { 1000 })) | Should -Be $c.ended -Because $c.name
                [bool] $session.run['limit_hit'] | Should -Be $c.ended -Because $c.name
            } finally { try { $p.Kill($true) } catch { Write-Debug 'ended' }; $p.Dispose() }
        }
    }
}

Describe 'a sign-in is ended without the person''s browser' {
    BeforeAll {
        # A run as the server holds it: PowerShell > a shell (the stand-in for the Azure CLI, a name data lists) > another
        # program (the stand-in for the browser). All three hold the run's output open, as a browser may.
        function New-WaitingRun {
            param([string] $Action = 'signin', [bool] $App = $true)
            $v = New-AppValues -Name ('wait-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $s = New-UiSession -ValuesPath $v.Path
            $s.app = $App
            $si = [System.Diagnostics.ProcessStartInfo]::new($Pwsh)
            $si.UseShellExecute = $false; $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true
            $inner = $(if ($IsWindows) { 'cmd.exe /c "ping -n 300 127.0.0.1 & rem"' } else { "sh -c 'sleep 300; true'" })
            foreach ($a in '-NoProfile', '-NonInteractive', '-Command', $inner) { $si.ArgumentList.Add($a) }
            $p = [System.Diagnostics.Process]::Start($si)
            $a = (Get-UiActions)[$Action]
            $s.run = @{
                action = $Action; verb = [string] $a.verb; quiet = $false; view = ''; build_kind = 'build'; planned = @(); replaced = @(); process = $p; progress = (Join-Path $v.Ui 'none.jsonl')
                out = $p.StandardOutput.ReadLineAsync(); err = $p.StandardError.ReadLineAsync(); out_done = $false; err_done = $false; answered = 0; finished = $false; clock = [System.Diagnostics.Stopwatch]::StartNew()
            }
            $names = $(if ($IsWindows) { @{ az = 'cmd'; browser = 'PING' } } else { @{ az = @('sh', 'bash', 'dash'); browser = 'sleep' } })
            $child = { param([int] $Of, [string[]] $Name) Get-Process -Name $Name -ErrorAction SilentlyContinue | Where-Object { $null -ne $_.Parent -and $_.Parent.Id -eq $Of } | Select-Object -First 1 }
            $until = [datetime]::UtcNow.AddSeconds(60); $az = $browser = $null
            while ([datetime]::UtcNow -lt $until -and $null -eq $browser) {
                $az = & $child $p.Id $names.az
                if ($null -ne $az) { $browser = & $child $az.Id $names.browser }
                if ($null -eq $browser) { Start-Sleep -Milliseconds 100 }
            }
            $browser | Should -Not -BeNullOrEmpty -Because 'the stand-in for the browser has to run before the test says anything'
            $made = [pscustomobject]@{ Session = $s; Run = $p.Id; Az = $az.Id; Browser = $browser.Id }
            $script:made.Add($made)
            return $made
        }
        function Test-Alive { param([int] $Id) $x = Get-Process -Id $Id -ErrorAction SilentlyContinue; return ($null -ne $x -and -not $x.HasExited) }
        function Wait-RunFinished { param($Session) $until = [datetime]::UtcNow.AddSeconds(20); $run = $Session.run; while ([datetime]::UtcNow -lt $until -and -not $run.finished) { Update-UiRun -Session $Session; Start-Sleep -Milliseconds 50 }; return $run.finished }
    }
    BeforeEach { $script:made = [System.Collections.Generic.List[object]]::new() }
    AfterEach { foreach ($m in $made) { foreach ($id in $m.Browser, $m.Az, $m.Run) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue } } }
    It 'after the limit the run and the Azure CLI are gone, the other program lives, and the run counts as ended although that program holds its output' {
        $m = New-WaitingRun
        $m.Session.run.clock = [pscustomobject]@{ Elapsed = [timespan]::FromHours(1) }
        Wait-RunFinished $m.Session | Should -BeTrue
        $m.Session.last.result | Should -Be 'refused'
        $m.Session.last.refusal | Should -Be 'signin-not-finished'
        Test-Alive $m.Run | Should -BeFalse
        Test-Alive $m.Az | Should -BeFalse
        Test-Alive $m.Browser | Should -BeTrue
    }
    It 'twin: ending the run with everything below it ends the other program too' {
        $m = New-WaitingRun
        (Get-Process -Id $m.Run).Kill($true)
        Start-Sleep -Milliseconds 500
        Test-Alive $m.Browser | Should -BeFalse
    }
    It 'close, or an owner that is gone, ends a sign-in at once and lets the server stop: <by>' -ForEach @(@{ by = 'close' }, @{ by = 'gone' }) {
        $m = New-WaitingRun
        $heard = [System.IO.StringWriter]::new()
        if ($by -eq 'close') { Invoke-UiOwnerLine -Session $m.Session -Line 'close' -Writer $heard | Should -Be '' } else { Set-UiOwnerGone -Session $m.Session }
        Wait-RunFinished $m.Session | Should -BeTrue
        ($m.Session.closing -or $m.Session.owner_gone) | Should -BeTrue -Because 'the server stops with the run'
        $heard.ToString() | Should -BeNullOrEmpty -Because 'no "the work goes on" about a sign-in nobody will finish'
        Test-Alive $m.Az | Should -BeFalse
        Test-Alive $m.Browser | Should -BeTrue
    }
    It 'twin: any other run is never ended by them: <by>' -ForEach @(@{ by = 'close' }, @{ by = 'gone' }) {
        $m = New-WaitingRun -Action 'apply'
        $heard = [System.IO.StringWriter]::new()
        if ($by -eq 'close') { $null = Invoke-UiOwnerLine -Session $m.Session -Line 'close' -Writer $heard; $heard.ToString() | Should -Match '^running \{' } else { Set-UiOwnerGone -Session $m.Session }
        Start-Sleep -Milliseconds 800
        Update-UiRun -Session $m.Session
        $m.Session.run.finished | Should -BeFalse
        foreach ($id in $m.Run, $m.Az, $m.Browser) { Test-Alive $id | Should -BeTrue }
    }
    It 'the names data lists hold no browser' {
        foreach ($n in 'msedge', 'chrome', 'firefox', 'brave', 'opera', 'iexplore', 'explorer', 'xdg-open', 'open', 'Safari') { $n | Should -Not -Match ([string] $Data.app.end_with_run) }
        foreach ($n in 'pwsh', 'python', 'python3.12', 'cmd') { $n | Should -Match ([string] $Data.app.end_with_run) }
    }
}

Describe 'A2: one server for each state folder' {
    AfterEach { foreach ($u in @($script:first, $script:second, $script:third)) { Stop-AppUi -Ui $u }; $script:first = $script:second = $script:third = $null }
    It 'a second start on the same state folder is refused by name and the first goes on; twin: once the first has stopped, a start works' {
        $v = New-AppValues -Name 'one-server' -More @{ check_for_new_version = $false }
        $script:first = Start-AppUi -Arguments @('-App', '-Values', $v.Path)
        Test-Path -LiteralPath (Join-Path $v.Ui 'server.lock') | Should -BeTrue
        $script:second = Start-AppUi -Arguments @('-App', '-Values', $v.Path) -NoAddress
        $second.Process.WaitForExit(60000) | Should -BeTrue
        $second.Process.ExitCode | Should -Be 2
        Wait-AppLine -Ui $second -Pattern '^refused \{"name":"ui-already-running"\}$' -Seconds 10 | Should -Not -BeNullOrEmpty
        @($second.Lines | Where-Object { $_ -match $AddressPattern }) | Should -BeNullOrEmpty
        (Get-AppState -Ui $first).state | Should -Be 'sign_in_first'
        $first.Process.StandardInput.WriteLine('close'); $first.Process.StandardInput.Flush()
        $first.Process.WaitForExit(30000) | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $v.Ui 'server.lock') | Should -BeFalse
        $script:third = Start-AppUi -Arguments @('-NoBrowser', '-Values', $v.Path)
        (Get-AppState -Ui $third).state | Should -Be 'sign_in_first'
    }
    It 'unit: the lock is the refusal ui-already-running, and it is free again after Unlock-UiServer' {
        $dir = Join-Path $TestDrive 'lock-unit' 'ui'
        $a = @{ run_dir = $dir; lock = $null }; $b = @{ run_dir = $dir; lock = $null }
        Lock-UiServer -Session $a
        $e = { Lock-UiServer -Session $b } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'ui-already-running'
        Unlock-UiServer -Session $a
        { Lock-UiServer -Session $b } | Should -Not -Throw
        Unlock-UiServer -Session $b
        Test-Path -LiteralPath (Join-Path $dir 'server.lock') | Should -BeFalse
    }
}

Describe 'A3: the look for a new version' {
    Context 'the live client (stamp.ps1''s own client set, a scripted answer on the wire)' {
        # New-LiveReleasesClient and Get-LatestReleaseTag, reached the way stamp.ps1 reaches them: New-StampClients, then LatestTag().
        It 'a 200 gives the tag; the one request is a GET of data''s address with no token of ours' {
            $c = New-ScriptedReleases -Status 200 -Body '{"tag_name":"v1.2.3","html_url":"https://evil.example/","body":"<b>words</b>"}'
            $c.Releases.LatestTag() | Should -Be 'v1.2.3'
            $c.Seen.Count | Should -Be 1
            $c.Seen[0].method | Should -Be 'GET'
            $rules = (Get-StampData 'live-clients').releases
            $c.Seen[0].url | Should -Be "https://api.github.com/repos/$($rules.repository)/releases/latest"
            @($c.Seen[0].headers.Keys | Where-Object { $_ -ieq 'Authorization' }) | Should -BeNullOrEmpty -Because 'on the wire there is no Authorization header at all'
            $c.Seen[0].headers['Accept'] | Should -Be 'application/vnd.github+json'
        }
        It 'a <status> is "nothing known", not an error' -ForEach @(@{ status = 404; body = '{"message":"Not Found"}' }, @{ status = 403; body = '{"message":"API rate limit exceeded"}' }, @{ status = 429; body = '' }, @{ status = 302; body = '' }, @{ status = 503; body = '' }, @{ status = 500; body = 'oops' }) {
            $c = New-ScriptedReleases -Status $status -Body $body -Headers @{ Location = 'https://evil.example/' }
            $c.Releases.LatestTag() | Should -Be ''
            $c.Seen.Count | Should -Be 1 -Because 'one GET, never a second try and never a redirect followed'
        }
        It 'no answer at all, a body that is not JSON and a tag that is not text are "nothing known"' {
            (New-ScriptedReleases -Throws).Releases.LatestTag() | Should -Be ''
            (New-ScriptedReleases -Status 200 -Body '<html>').Releases.LatestTag() | Should -Be ''
            (New-ScriptedReleases -Status 200 -Body '{"tag_name":{"a":1}}').Releases.LatestTag() | Should -Be ''
            (New-ScriptedReleases -Status 200 -Body '{"name":"v9.9.9"}').Releases.LatestTag() | Should -Be ''
        }
        It 'the fake has the same method, and a live set and a fake set both carry the client' {
            $null = New-TestWorld
            $fake = [string[]] @((New-FakeClients).releases.PSObject.Methods | Where-Object MemberType -eq 'ScriptMethod' | ForEach-Object Name | Sort-Object)
            $live = [string[]] @((New-ScriptedReleases).Releases.PSObject.Methods | Where-Object MemberType -eq 'ScriptMethod' | ForEach-Object Name | Sort-Object)
            $live | Should -Be $fake
            $live | Should -Be @('LatestTag')
        }
    }
    Context 'the look itself (Invoke-NewVersionLook, the live client on a scripted wire)' {
        BeforeEach { $script:dir = Join-Path $TestDrive ("look-" + [guid]::NewGuid().ToString('N').Substring(0, 6)); $null = New-Item -ItemType Directory -Path $dir }
        It 'once a day at most: the first look asks and writes down what it saw; a second one within the day asks nobody; twin: a day later it asks again' {
            $c = New-ScriptedReleases -Status 200 -Body '{"tag_name":"v2.0.0"}'
            $now = [datetime]::UtcNow
            Invoke-NewVersionLook -Releases $c.Releases -StateDir $dir -Now $now | Should -BeTrue
            (Read-NewVersionRecord -StateDir $dir).tag | Should -Be 'v2.0.0'
            Invoke-NewVersionLook -Releases $c.Releases -StateDir $dir -Now $now.AddHours(23) | Should -BeFalse
            $c.Seen.Count | Should -Be 1
            Invoke-NewVersionLook -Releases $c.Releases -StateDir $dir -Now $now.AddHours(25) | Should -BeTrue
            $c.Seen.Count | Should -Be 2 -Because 'twin: the day is over'
        }
        It 'nothing answered: that is written down too, so the next look is a day away' {
            $c = New-ScriptedReleases -Status 404 -Body '{}'
            Invoke-NewVersionLook -Releases $c.Releases -StateDir $dir | Should -BeTrue
            $r = Read-NewVersionRecord -StateDir $dir
            $r.tag | Should -Be ''
            ([datetime]::UtcNow - $r.looked_utc).TotalMinutes | Should -BeLessThan 5
            Invoke-NewVersionLook -Releases $c.Releases -StateDir $dir | Should -BeFalse
            $c.Seen.Count | Should -Be 1
        }
        It 'the time is written down before the question goes out: a look that is broken off is still that day''s one' {
            $during = @{ text = $null }
            $file = Join-Path $dir ([string] (Get-StampData 'live-clients').releases.record_file)
            $c = New-ScriptedReleases -Status 200 -Body '{"tag_name":"v2.0.0"}' -During { $during.text = [System.IO.File]::ReadAllText($file) }.GetNewClosure()
            Invoke-NewVersionLook -Releases $c.Releases -StateDir $dir | Should -BeTrue
            $c.Seen.Count | Should -Be 1
            $while = $during.text | ConvertFrom-Json -AsHashtable
            $while.tag | Should -Be '' -Because 'while the question is out, the record says: looked, nothing known yet'
            ([datetime]::UtcNow - ([datetime] $while.looked_utc).ToUniversalTime()).TotalMinutes | Should -BeLessThan 5
            (Read-NewVersionRecord -StateDir $dir).tag | Should -Be 'v2.0.0'
        }
        It 'a record from the future does not stop the looks for ever' {
            Set-SeenVersion -StateDir $dir -Tag 'v1.0.0' -Looked ([datetime]::UtcNow.AddDays(400))
            $c = New-ScriptedReleases -Status 200 -Body '{"tag_name":"v2.0.0"}'
            Invoke-NewVersionLook -Releases $c.Releases -StateDir $dir | Should -BeTrue
        }
    }
    Context 'the verb (a real stamp.ps1 new-version on the fakes)' {
        It 'asks once, with no sign-in, and leaves the tag in the state folder; a second run the same day asks nobody' {
            $w = New-TestWorld
            Edit-FakeState { param($s) $s['latest_release_tag'] = 'v99.1.0'; $s.signed_out = $true }
            $first = Invoke-Stamp -Verb 'new-version' -Values $w.values
            $first.exit | Should -Be 0 -Because $first.output
            (Read-NewVersionRecord -StateDir $w.state).tag | Should -Be 'v99.1.0'
            $first.output | Should -Not -Match '99\.1\.0' -Because 'the tag is somebody else''s text and is not logged'
            $second = Invoke-Stamp -Verb 'new-version' -Values $w.values
            $second.exit | Should -Be 0 -Because $second.output
            @((Read-FakeState).calls | Where-Object { $_ -ceq 'GET latest release' }).Count | Should -Be 1
            @((Read-FakeState).calls | Where-Object { $_ -match '^az ' }) | Should -BeNullOrEmpty -Because 'the look needs no sign-in'
            Test-Path -LiteralPath (Join-Path $w.state 'bundles') | Should -BeFalse -Because 'nobody asked for this run, so it leaves no bundle'
            @(Get-ChildItem -LiteralPath (Join-Path $w.state 'readback') -Filter 'readback-new-version-*.json').Count | Should -Be 1 -Because 'only the newest is kept'
        }
    }
    Context 'what the page shows (unit)' {
        BeforeEach { $script:v = New-AppValues -Name ("ver-" + [guid]::NewGuid().ToString('N').Substring(0, 6)); $script:ours = [string] (Get-StampData 'version').version }
        It 'our own version is three numbers, in one place' { $ours | Should -Match '^\d+\.\d+\.\d+$' }
        It 'a higher version: data''s line with the three numbers, and data''s button' {
            Set-SeenVersion -StateDir $v.State -Tag 'v99.2.10'
            $s = New-UiSession -ValuesPath $v.Path
            $u = Get-UiNewVersion -Session $s
            $u.line | Should -Be "A new version of Stamp is there: 99.2.10. You have $ours."
            $u.button | Should -Be 'Open the download page'
            (Get-UiState -Session $s).update.line | Should -Be $u.line
        }
        It 'no line for <name>' -ForEach @(
            @{ name = 'a tag that is not a version'; tag = 'latest' }, @{ name = 'two numbers'; tag = '99.1' }, @{ name = 'four numbers'; tag = ('99.1.2' + '.3') }, @{ name = 'a version with a tail'; tag = 'v99.0.0-beta' },
            @{ name = 'markup around a version'; tag = '<b>99.0.0</b>' }, @{ name = 'a version with a line break'; tag = "99.0.0`nv" }, @{ name = 'a version with a line break at its end'; tag = "99.0.0`n" },
            @{ name = 'a lower one'; tag = 'v0.0.1' }, @{ name = 'an equal one'; tag = 'OURS' }, @{ name = 'an equal one with v'; tag = 'vOURS' }, @{ name = 'no answer'; tag = '' }
        ) {
            Set-SeenVersion -StateDir $v.State -Tag ($tag.Replace('OURS', $ours))
            $s = New-UiSession -ValuesPath $v.Path
            Get-UiNewVersion -Session $s | Should -BeNullOrEmpty
            (Get-UiState -Session $s).update | Should -BeNullOrEmpty
        }
        It 'no line without a look, and none from a record that cannot be read' {
            $s = New-UiSession -ValuesPath $v.Path
            Get-UiNewVersion -Session $s | Should -BeNullOrEmpty
            Set-Content -LiteralPath $v.Record -Value '{ not json'
            Get-UiNewVersion -Session $s | Should -BeNullOrEmpty
        }
        It 'practice mode never looks' {
            (New-UiSession -ValuesPath $v.Path -Practice).look_on | Should -BeFalse
            [bool] $Data.update.practice | Should -BeFalse
        }
        It 'the look is one of data''s actions, a quiet one, and a verb of stamp.ps1' {
            $a = (Get-UiActions)[[string] $Data.update.action]
            $a.verb | Should -Be 'new-version'
            [bool] $a.quiet | Should -BeTrue
            (Get-Content -LiteralPath $StampScript -Raw) | Should -Match "'new-version' \{"
        }
        It 'the server starts no look: <name>' -ForEach @(
            @{ name = 'in its first minutes'; set = { param($s) $s.up_clock = [pscustomobject]@{ Elapsed = [timespan]::FromSeconds(5) } } }
            @{ name = 'while the record is younger than a day'; set = { param($s) Set-SeenVersion -StateDir $s.state_dir -Tag '' -Looked ([datetime]::UtcNow.AddHours(-23)) } }
            @{ name = 'within the time after a try'; set = { param($s) $s.look_clock = [pscustomobject]@{ Elapsed = [timespan]::FromMinutes(5) } } }
            @{ name = 'while anything runs'; set = { param($s) $s.run = @{ finished = $false; quiet = $true } } }
            @{ name = 'when its owner is gone'; set = { param($s) $s.owner_gone = $true } }
            @{ name = 'when the values file switches it off'; set = { param($s) $s.look_on = $false } }
        ) {
            $s = New-UiSession -ValuesPath $v.Path
            $s.up_clock = [pscustomobject]@{ Elapsed = [timespan]::FromHours(1) }
            Set-SeenVersion -StateDir $s.state_dir -Tag '' -Looked ([datetime]::UtcNow.AddHours(-30))
            & $set $s
            Start-UiVersionLook -Session $s | Should -BeFalse
            $s.run_count | Should -Be 0 -Because 'no verb was started'
        }
        It 'one setting switches it off: no line and no look; twin: without the setting the line is there' {
            $off = New-AppValues -Name 'ver-off' -More @{ check_for_new_version = $false }
            Set-SeenVersion -StateDir $off.State -Tag 'v99.0.0' -Looked ([datetime]::UtcNow.AddDays(-3))
            $s = New-UiSession -ValuesPath $off.Path
            $s.look_on | Should -BeFalse
            Get-UiNewVersion -Session $s | Should -BeNullOrEmpty
            $s.up_clock = [pscustomobject]@{ Elapsed = [timespan]::FromHours(1) }
            Start-UiVersionLook -Session $s | Should -BeFalse
            Set-SeenVersion -StateDir $v.State -Tag 'v99.0.0' -Looked ([datetime]::UtcNow.AddDays(-3))
            $on = New-UiSession -ValuesPath $v.Path
            $on.look_on | Should -BeTrue
            Get-UiNewVersion -Session $on | Should -Not -BeNullOrEmpty
        }
        It 'twin: when it is due the server starts the verb, the verb writes the record, and the line is there (on the fakes)' {
            $w = New-TestWorld   # sets the fakes for this process, and so for the verb the server starts
            Edit-FakeState { param($s) $s['latest_release_tag'] = 'v99.3.0' }
            Set-SeenVersion -StateDir (New-Item -ItemType Directory -Path $w.state -Force).FullName -Tag '' -Looked ([datetime]::UtcNow.AddHours(-30))
            $s = New-UiSession -ValuesPath $w.values
            $s.up_clock = [pscustomobject]@{ Elapsed = [timespan]::FromHours(1) }
            Start-UiVersionLook -Session $s | Should -BeTrue
            $s.run.quiet | Should -BeTrue
            $s.run.verb | Should -Be 'new-version'
            $until = [datetime]::UtcNow.AddSeconds(120)
            while ($null -ne $s.run -and [datetime]::UtcNow -lt $until) { Update-UiRun -Session $s; Start-Sleep -Milliseconds 100 }
            $s.run | Should -BeNullOrEmpty
            $s.last | Should -BeNullOrEmpty -Because 'a quiet run is no news for the page'
            (Get-UiNewVersion -Session $s).line | Should -Match '^A new version of Stamp is there: 99\.3\.0\.'
            Start-UiVersionLook -Session $s | Should -BeFalse -Because 'the record is young now'
            @((Read-FakeState).calls | Where-Object { $_ -ceq 'GET latest release' }).Count | Should -Be 1
        }
        It 'the button opens data''s release page, never an address from the answer; twin: with nothing newer it opens nothing' {
            $rules = (Get-StampData 'live-clients').releases
            Set-SeenVersion -StateDir $v.State -Tag 'v99.0.0' -More @{ html_url = 'https://evil.example/'; release_page = 'https://evil.example/' }
            $s = New-UiSession -ValuesPath $v.Path
            $started = [System.Collections.Generic.List[object]]::new()
            $starter = { param($StartInfo) $started.Add($StartInfo) }.GetNewClosure()
            $s.app = $true; $heard = [System.IO.StringWriter]::new()
            (Open-UiReleasePage -Session $s -Starter $starter -Writer $heard).status | Should -Be 200
            $started.Count | Should -Be 1
            $heard.ToString().Trim() | Should -Be 'front' -Because 'the owner hands on the right to come to the front'
            $opened = $(if ($IsWindows) { [string] $started[0].FileName } else { [string] @($started[0].ArgumentList)[0] })
            $opened | Should -Be "https://github.com/$($rules.repository)/releases/latest"
            if (-not $IsWindows) { @($started[0].ArgumentList).Count | Should -Be 1; $started[0].UseShellExecute | Should -BeFalse }
            Set-SeenVersion -StateDir $v.State -Tag "v$ours"
            $r = Open-UiReleasePage -Session $s -Starter $starter -Writer $heard
            $r.status | Should -Be 409
            $r.body.name | Should -Be 'no-new-version'
            $started.Count | Should -Be 1
            $heard.ToString().Trim() | Should -Be 'front' -Because 'nothing was opened, so nothing more was said'
        }
        It 'the window and the release page are opened by ONE function' {
            $text = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'ui' 'Server.ps1') -Raw
            @([regex]::Matches($text, '\)\.launcher\.openers')).Count | Should -Be 1 -Because 'one place reads the program that opens a browser'
            @([regex]::Matches($text, 'UseShellExecute = \$true')).Count | Should -Be 1
        }
    }
    Context 'end-to-end, a real ui.ps1 -App with a values file and no verb' {
        AfterEach { Stop-AppUi -Ui $script:ui; $script:ui = $null }
        It 'the page''s answer has the line and the button; the button is the server''s route and keeps the page''s rules; twin: an equal version shows none' {
            $v = New-AppValues -Name 'ver-e2e'
            Set-SeenVersion -StateDir $v.State -Tag 'v99.0.0'
            $script:ui = Start-AppUi -Arguments @('-App', '-Values', $v.Path)
            $s = Get-AppState -Ui $ui
            $s.update.line | Should -Match '^A new version of Stamp is there: 99\.0\.0\. You have \d+\.\d+\.\d+\.$'
            $s.update.button | Should -Be 'Open the download page'
            (Send-App -Ui $ui -Path '/').Text | Should -Match '<section id="update"'
            (Send-App -Ui $ui -Path '/ui.js').Text | Should -Match "post\('/api/release', \{\}\)"
            (Send-App -Ui $ui -Method POST -Path '/api/release' -Body '{}' -NoOrigin).Status | Should -Be 403
            (Send-App -Ui $ui -Method POST -Path '/api/release' -Body '{"address":"https://evil.example/"}').Status | Should -Be 400 -Because 'the page can send no address'
            Set-SeenVersion -StateDir $v.State -Tag ('v' + [string] (Get-StampData 'version').version)
            (Get-AppState -Ui $ui).update | Should -BeNullOrEmpty
            $r = Send-App -Ui $ui -Method POST -Path '/api/release' -Body '{}'
            $r.Status | Should -Be 409
            $r.Json.message | Should -Be 'There is no newer version to open.'
        }
    }
}

Describe 'the running mark: a named mutex says to the whole PC that a Stamp runs (data/folder.json running, lib/Common.ps1 Enter-StampRunning)' {
    BeforeAll {
        function New-MarkName { return ([string] (Get-StampData 'folder').running.prefix + '{' + [guid]::NewGuid().ToString().ToUpperInvariant() + '}') }
        function Test-Mark {
            # What an installer asks: is it there? Only "it does not exist" means no; "may not be opened" counts as there.
            param([string] $Name)
            $m = $null
            try { if ([System.Threading.MutexAcl]::TryOpenExisting($Name, [System.Security.AccessControl.MutexRights]::Synchronize, [ref] $m)) { $m.Dispose(); return $true }; return $false }
            catch [System.UnauthorizedAccessException] { return $true }
        }
        function New-MarkCopy {
            # The stamp's own files (the list of data/folder.json) in a folder of the test's own, with a mark of its own
            # name, so that no other Stamp on this machine is seen. -Twin: the same without the verb's line in stamp.ps1,
            # so that only the server holds the mark.
            param([string] $Name, [switch] $Twin)
            $root = Join-Path $TestDrive $Name
            $null = New-StampCopy -To $root
            $file = Join-Path $root 'data' 'folder.json'
            $rules = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
            $rules.upgrade_code = '{' + [guid]::NewGuid().ToString().ToUpperInvariant() + '}'
            $rules | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $file
            if ($Twin) {
                $stamp = Join-Path $root 'stamp.ps1'
                $text = Get-Content -LiteralPath $stamp -Raw
                $line = 'try { $script:StampRunning = Enter-StampRunning } catch { Write-Error -Message $_.Exception.Message -ErrorAction Continue; exit 2 }'
                $text.Contains($line) | Should -BeTrue -Because 'the twin is the same script without this one line'
                Set-Content -LiteralPath $stamp -Value $text.Replace($line, '$script:StampRunning = $null') -NoNewline
            }
            return [pscustomobject]@{ Root = $root; Mark = ([string] $rules.running.prefix + [string] $rules.upgrade_code) }
        }
        function Start-MarkServerBuild {
            # A server in the copy, a build under way, and the verb's own process (the PowerShell below the server).
            param($Copy)
            $ui = Start-AppUi -Root $Copy.Root -DelayMs 700
            $null = Step-AppToPlan -Ui $ui
            (Start-AppAction -Ui $ui -Action 'apply').Status | Should -Be 202
            $null = Wait-AppState -Ui $ui -State 'confirm', 'problem'
            (Send-App -Ui $ui -Method POST -Path '/api/confirm' -Body '{}').Status | Should -Be 200
            $until = [datetime]::UtcNow.AddSeconds(120)
            do { Start-Sleep -Milliseconds 100; $s = Get-AppState -Ui $ui } while ([datetime]::UtcNow -lt $until -and -not ($s.state -ceq 'building' -and $s.build -and [int] $s.build.done -ge 1))
            $s.state | Should -Be 'building'
            $verb = @(Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $($ui.Pid)" | Where-Object { [string] $_.CommandLine -match 'stamp\.ps1' } | ForEach-Object { Get-Process -Id ([int] $_.ProcessId) -ErrorAction SilentlyContinue })
            $verb.Count | Should -Be 1 -Because 'the build is one stamp.ps1 below the server'
            return [pscustomobject]@{ Ui = $ui; Verb = $verb[0] }
        }
        function Get-MarkSamples {
            # After the server was killed: looks at the mark, then at the verb, again and again until the verb has ended.
            # A sample counts only when the verb was still alive AFTER the look at the mark.
            param([string] $Mark, $Verb)
            $samples = [System.Collections.Generic.List[bool]]::new()
            $until = [datetime]::UtcNow.AddSeconds(240)
            while ([datetime]::UtcNow -lt $until) {
                $there = Test-Mark -Name $Mark
                if ($Verb.HasExited) { break }
                $samples.Add($there)
                Start-Sleep -Milliseconds 20
            }
            return @($samples.ToArray())
        }
    }
    BeforeEach { $script:mui = $null }
    AfterEach { if ($script:mui) { Stop-AppUi -Ui $script:mui; $script:mui = $null } }

    It 'on macOS and Linux the function does nothing' -Skip:($IsWindows) {
        Enter-StampRunning | Should -BeNullOrEmpty
        Enter-StampRunning -Name 'Global\anything' | Should -BeNullOrEmpty
    }
    It 'the name is data''s: the prefix and the upgrade code, and both scripts call the one function and keep what it returns' {
        $rules = Get-StampData 'folder'
        foreach ($f in 'stamp.ps1', 'ui.ps1') {
            $text = Get-Content -LiteralPath (Join-Path $RepoRoot $f) -Raw
            [regex]::Matches($text, '\$script:StampRunning = Enter-StampRunning\b').Count | Should -Be 1 -Because $f
            $text | Should -Not -Match 'Mutex' -Because 'no second way to the mark'
        }
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'Common.ps1') -Raw) | Should -Match '\$Name = \[string\] \$rules\.running\.prefix \+ \[string\] \$rules\.upgrade_code'
        [string] $rules.running.refused | Should -Match '^refused: stamp-running-mark: '
        (Get-StampData 'ui').refusals.known.ContainsKey('stamp-running-mark') | Should -BeTrue
    }
    Context 'on Windows' -Skip:(-not $IsWindows) {
        It 'the first one makes it: every right for this account, SYNCHRONIZE for everybody else and no more, nothing inherited' {
            $name = New-MarkName
            Test-Mark -Name $name | Should -BeFalse
            $made = Enter-StampRunning -Name $name
            try {
                Test-Mark -Name $name | Should -BeTrue
                $rules = @([System.Threading.ThreadingAclExtensions]::GetAccessControl($made).GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
                $rules.Count | Should -Be 2
                $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
                (@($rules | Where-Object { $_.IdentityReference.Value -ceq $me })[0]).MutexRights | Should -Be ([System.Security.AccessControl.MutexRights]::FullControl)
                (@($rules | Where-Object { $_.IdentityReference.Value -ceq 'S-1-1-0' })[0]).MutexRights | Should -Be ([System.Security.AccessControl.MutexRights]::Synchronize)
                @($rules | Where-Object { $_.IsInherited -or $_.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow }) | Should -BeNullOrEmpty
            } finally { $made.Dispose() }
            Test-Mark -Name $name | Should -BeFalse -Because 'nobody holds it any more'
        }
        It 'several hold it at once: the second one opens the one that exists, asking for SYNCHRONIZE only, and a held handle keeps it alive after the first has gone' {
            $name = New-MarkName
            $first = Enter-StampRunning -Name $name
            $second = Enter-StampRunning -Name $name
            try {
                { [System.Threading.ThreadingAclExtensions]::GetAccessControl($second) } | Should -Throw -Because 'the second handle has SYNCHRONIZE and no more: it may not even read the rights'
                $first.Dispose()
                Test-Mark -Name $name | Should -BeTrue -Because 'the second one still holds it'
            } finally { $first.Dispose(); $second.Dispose() }
            Test-Mark -Name $name | Should -BeFalse
        }
        It 'a mark that can neither be opened nor made: refused by name, with the reason; and "may not be opened" counts as running' {
            # Somebody made the name with rights for nobody but the system: this account can't open it and can't make it.
            $name = New-MarkName
            $shut = [System.Security.AccessControl.MutexSecurity]::new()
            $shut.SetAccessRuleProtection($true, $false)
            $shut.AddAccessRule([System.Security.AccessControl.MutexAccessRule]::new([System.Security.Principal.SecurityIdentifier]::new('S-1-5-18'), [System.Security.AccessControl.MutexRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow))
            $new = $false
            $held = [System.Threading.MutexAcl]::Create($false, $name, [ref] $new, $shut)
            try {
                $new | Should -BeTrue
                Test-Mark -Name $name | Should -BeTrue -Because 'it may not be opened, and that counts as running'
                $e = $null
                try { $null = Enter-StampRunning -Name $name } catch { $e = $_.Exception }
                $e | Should -BeOfType ([StampRefusal])
                $e.Reason | Should -Be 'stamp-running-mark'
                $e.Message | Should -Match 'UnauthorizedAccessException'
            } finally { $held.Dispose() }
        }
        It 'a verb in a terminal: the mark is there until the verb has ended, and gone after it (twin, only the server holds it: never there)' {
            foreach ($kind in 'real', 'twin') {
                $copy = New-MarkCopy -Name "terminal-$kind" -Twin:($kind -ceq 'twin')
                $w = New-TestWorld
                $start = {
                    param([string] $Verb)
                    $si = [System.Diagnostics.ProcessStartInfo]::new($Pwsh)
                    $si.UseShellExecute = $false; $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.CreateNoWindow = $true
                    $si.WorkingDirectory = $copy.Root
                    foreach ($a in @('-NoProfile', '-NonInteractive', '-File', (Join-Path $copy.Root 'stamp.ps1'), $Verb, '-Values', $w.values)) { $si.ArgumentList.Add($a) }
                    $si.Environment['STAMP_FAKE_CLIENTS'] = Join-Path $copy.Root 'tests' 'pester' 'fakes' 'Clients.ps1'
                    $si.Environment['STAMP_FAKE_STATE_DIR'] = $w.fake
                    $started = [System.Diagnostics.Process]::Start($si)
                    $null = $started.StandardError.ReadToEndAsync()
                    return $started
                }
                # A plan first, so that apply has one and waits at its question for as long as the test wants.
                $plan = & $start 'plan'
                $planText = $plan.StandardOutput.ReadToEndAsync()
                $plan.StandardInput.Close()
                $plan.WaitForExit(180000) | Should -BeTrue
                $plan.ExitCode | Should -Be 0 -Because $planText.Result
                Test-Mark -Name $copy.Mark | Should -BeFalse -Because 'the plan has ended'
                $p = & $start 'apply'
                try {
                    $null = $p.StandardOutput.ReadToEndAsync()   # read, so that the verb never waits for a full pipe
                    $seen = $false
                    $until = [datetime]::UtcNow.AddSeconds($(if ($kind -ceq 'real') { 60 } else { 20 }))
                    while ([datetime]::UtcNow -lt $until -and -not $p.HasExited) { if (Test-Mark -Name $copy.Mark) { $seen = $true; break }; Start-Sleep -Milliseconds 100 }
                    if ($kind -ceq 'real') {
                        $seen | Should -BeTrue -Because 'the verb holds the mark from its start'
                        Start-Sleep -Seconds 5   # past its start and on its way to the question, or at it
                        $p.HasExited | Should -BeFalse -Because 'the verb waits for its answer'
                        Test-Mark -Name $copy.Mark | Should -BeTrue
                    } else {
                        $seen | Should -BeFalse -Because 'the twin''s verb never holds it; if it does, this test proves nothing'
                    }
                    $p.StandardInput.Close()   # no answer: the verb ends by its own refusal
                    $p.WaitForExit(120000) | Should -BeTrue
                    Test-Mark -Name $copy.Mark | Should -BeFalse -Because 'the verb has ended'
                } finally { if (-not $p.HasExited) { $p.Kill($true) } }
            }
        }
        It 'the server is killed during an apply: the mark is there for as long as the verb lives, and gone after it' {
            $copy = New-MarkCopy -Name 'killed-real'
            $run = Start-MarkServerBuild -Copy $copy; $script:mui = $run.Ui
            Test-Mark -Name $copy.Mark | Should -BeTrue
            (Get-Process -Id $run.Ui.Pid).Kill()   # the server alone, not the verb below it
            $samples = @(Get-MarkSamples -Mark $copy.Mark -Verb $run.Verb)
            $samples.Count | Should -BeGreaterThan 0 -Because 'the verb outlives the server at least for a moment; without a sample this test proves nothing'
            @($samples | Where-Object { -not $_ }).Count | Should -Be 0 -Because 'the verb holds the mark itself'
            $run.Verb.WaitForExit(240000) | Should -BeTrue
            $until = [datetime]::UtcNow.AddSeconds(15)
            while ((Test-Mark -Name $copy.Mark) -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 200 }
            Test-Mark -Name $copy.Mark | Should -BeFalse -Because 'server and verb have ended'
        }
        It 'twin: when only the server holds it, the mark is gone with the server while the verb still works' {
            $copy = New-MarkCopy -Name 'killed-twin' -Twin
            $run = Start-MarkServerBuild -Copy $copy; $script:mui = $run.Ui
            Test-Mark -Name $copy.Mark | Should -BeTrue -Because 'the server holds it'
            (Get-Process -Id $run.Ui.Pid).Kill()
            $samples = @(Get-MarkSamples -Mark $copy.Mark -Verb $run.Verb)
            @($samples | Where-Object { -not $_ }).Count | Should -BeGreaterThan 0 -Because 'the verb lives and the mark is gone: what the real one must never show'
        }
    }
}
