# Part D: the page (ui.ps1, lib/ui/Server.ps1, ui/, data/ui.json). Kinds: unit (the views the server builds from a verb's
# output, and the data rules), and end-to-end over HTTP against a REAL `ui.ps1 -Offline` process on the fakes: the security
# rules, then the whole offline round (sign in, plan, build, check, status, connect, remove). Pester sets Origin and Host
# by hand; the same round is clicked in a real browser from the job that built this (see the pull request). No tenant.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    . (Join-Path $RepoRoot 'lib' 'ui' 'Server.ps1')
    $script:Data = Get-StampData 'ui'
    $script:Private = @('11111111-2222-3333-4444-555555555555', '44444444-4444-4444-4444-444444444444', '77777777-7777-7777-7777-777777777777', 'operator@example.onmicrosoft.com', 'example.onmicrosoft.com', 'onmicrosoft', '99999999-0000-4000-8000-000000000009', '12121212-1212-1212-1212-121212121212', '22222222-2222-2222-2222-222222222222', '33333333-3333-3333-3333-333333333333', '55555555-5555-5555-5555-555555555555', 'rg-stamp-example', 'ststampexample')

    function Start-TestUi {
        # A real ui.ps1 -Offline -NoBrowser process; its window's lines are read here and Enter is a line on its stdin.
        param([int] $DelayMs = 40, [string] $Root = $RepoRoot, [switch] $Window)
        $si = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        $si.UseShellExecute = $false; $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.CreateNoWindow = $true
        $si.WorkingDirectory = $Root
        foreach ($a in @('-NoProfile', '-NonInteractive', '-File', (Join-Path $Root 'ui.ps1'), '-Offline') + @($(if (-not $Window) { '-NoBrowser' }))) { $si.ArgumentList.Add($a) }
        $si.Environment['STAMP_FAKE_EVENT_DELAY_MS'] = [string] $DelayMs
        foreach ($k in 'STAMP_FAKE_CLIENTS', 'STAMP_FAKE_STATE_DIR', 'AZURE_CONFIG_DIR') { $null = $si.Environment.Remove($k) }   # the last one is set on GitHub's Windows runner, and there the page offers no sign-out
        $p = [System.Diagnostics.Process]::new(); $p.StartInfo = $si
        $null = $p.Start()
        $handler = [System.Net.Http.HttpClientHandler]::new(); $handler.AllowAutoRedirect = $false; $handler.UseCookies = $false; $handler.UseProxy = $false
        $ui = [pscustomobject]@{ Process = $p; Lines = [System.Collections.Generic.List[string]]::new(); Pending = $p.StandardOutput.ReadLineAsync(); Address = $null; Origin = $null; Port = 0; Cookie = $null; Client = [System.Net.Http.HttpClient]::new($handler); Bodies = [System.Collections.Generic.List[string]]::new() }
        $ui.Client.Timeout = [timespan]::FromSeconds(30)
        $ui.Address = Read-UiAddress -Ui $ui
        $u = [uri] $ui.Address
        $ui.Port = $u.Port; $ui.Origin = "http://$($u.Host):$($u.Port)"
        return $ui
    }
    function Read-UiAddress {
        # The next one-time address the window prints.
        param($Ui, [int] $Seconds = 90)
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        while ([datetime]::UtcNow -lt $until) {
            if ($Ui.Pending.Wait(250)) {
                $line = $Ui.Pending.Result
                if ($null -eq $line) { break }
                $Ui.Lines.Add($line)
                $Ui.Pending = $Ui.Process.StandardOutput.ReadLineAsync()
                if ($line -match '^http://127\.0\.0\.1:\d+/\?t=\S+$') { return $line }
            }
        }
        # stderr is read only when the window has ended: reading to the end of a living process would wait for ever
        $more = if ($Ui.Process.HasExited) { $Ui.Process.StandardError.ReadToEnd() } else { '(the window is still open)' }
        throw "ui.ps1 printed no address. Lines: $($Ui.Lines -join ' | ') $more"
    }
    function Stop-TestUi { param($Ui) if ($null -ne $Ui) { try { $Ui.Process.Kill($true) } catch { Write-Debug 'already ended' }; $Ui.Client.Dispose() } }
    function Send-Ui {
        # One HTTP request with every header set by hand. -Cookie '' sends none; the default is the session's cookie.
        param($Ui, [string] $Method = 'GET', [Parameter(Mandatory)][string] $Path, [string] $Body, [AllowNull()][string] $Cookie = $Ui.Cookie, [AllowNull()][string] $Origin, [string] $HostHeader, [switch] $NoRecord)
        $m = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), "$($Ui.Origin)$Path")
        if ($Cookie) { $null = $m.Headers.TryAddWithoutValidation('Cookie', "$($Ui.CookieName)=$Cookie") }
        if ($Origin) { $null = $m.Headers.TryAddWithoutValidation('Origin', $Origin) }
        if ($HostHeader) { $m.Headers.Host = $HostHeader }
        if ($PSBoundParameters.ContainsKey('Body')) { $m.Content = [System.Net.Http.StringContent]::new($Body, [Text.Encoding]::UTF8, 'application/json') }
        $r = $Ui.Client.SendAsync($m).GetAwaiter().GetResult()
        $text = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if (-not $NoRecord) { $Ui.Bodies.Add($text) }
        $headers = @{}
        foreach ($h in $r.Headers) { $headers[$h.Key] = ($h.Value -join ', ') }
        foreach ($h in $r.Content.Headers) { $headers[$h.Key] = ($h.Value -join ', ') }
        $json = $null
        try { $json = $text | ConvertFrom-Json -AsHashtable } catch { $json = $null }
        return [pscustomobject]@{ Status = [int] $r.StatusCode; Text = $text; Json = $json; Headers = $headers }
    }
    function Enter-Ui {
        # Redeems the one-time address for the cookie.
        param($Ui, [string] $Address = $Ui.Address)
        $r = Send-Ui -Ui $Ui -Path ($Address.Substring($Ui.Origin.Length)) -Cookie ''
        if ($r.Status -eq 303) { $Ui.Cookie = ([string] $r.Headers['Set-Cookie'] -split ';')[0].Split('=', 2)[1] }
        return $r
    }
    function Get-UiNow { param($Ui) (Send-Ui -Ui $Ui -Path '/api/state').Json }
    function Start-UiAction { param($Ui, [string] $Action) Send-Ui -Ui $Ui -Method POST -Path '/api/run' -Body (@{ action = $Action } | ConvertTo-Json -Compress) -Origin $Ui.Origin }
    function Wait-UiState {
        # Polls the state until it is one of -State; returns every answer seen on the way (the last one is the match).
        param($Ui, [string[]] $State, [int] $Seconds = 120)
        $seen = [System.Collections.Generic.List[object]]::new()
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        while ([datetime]::UtcNow -lt $until) {
            $s = Get-UiNow -Ui $Ui
            $seen.Add($s)
            if ([string] $s.state -in $State) { return @($seen.ToArray()) }   # one answer only comes back as itself: callers wrap in @()
            Start-Sleep -Milliseconds 80
        }
        throw "waited for $($State -join ', '); still $($seen[-1].state). Log: $((Send-Ui -Ui $Ui -Path '/api/log' -NoRecord).Text)"
    }
    function Get-UiWorldRoot {
        # The practice world's directory, from a read-back path in the log (the log is the one place a path may show).
        param($Ui)
        $log = (Send-Ui -Ui $Ui -Path '/api/log' -NoRecord).Json.lines -join "`n"
        if ($log -match 'read-back (?<root>.+?)[\\/]state[\\/]readback[\\/]') { return $Matches['root'] }
        throw 'no read-back path in the log yet'
    }
    function Start-TestBrowser {
        # A real browser without a window on the page, driven through its own debugging port: what a click does, what is in
        # view and what has the focus can't be seen over HTTP. $null when this PC has none (never in CI: there it must exist).
        param($Ui)
        $found = @(
            @($env:STAMP_TEST_BROWSER) + @('google-chrome', 'chromium', 'chromium-browser', 'msedge' | ForEach-Object { Get-Command $_ -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object Source }) +
            @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome') | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) })
        if ($found.Count -eq 0) { if ($env:CI) { throw 'no browser on this runner: the page cannot be tested' }; return $null }
        $folder = Join-Path ([System.IO.Path]::GetTempPath()) ('stamp-browser-' + [guid]::NewGuid().ToString('N'))
        $si = [System.Diagnostics.ProcessStartInfo]::new($found[0]); $si.UseShellExecute = $false; $si.RedirectStandardError = $true; $si.RedirectStandardOutput = $true
        foreach ($a in '--headless=new', '--no-sandbox', '--no-first-run', '--remote-debugging-port=0', "--user-data-dir=$folder", '--window-size=1000,700', $Ui.Address) { $si.ArgumentList.Add($a) }
        $b = [pscustomobject]@{ Process = [System.Diagnostics.Process]::Start($si); Folder = $folder; Socket = [System.Net.WebSockets.ClientWebSocket]::new(); Id = 0 }
        $b.Process.BeginErrorReadLine(); $b.Process.BeginOutputReadLine()
        $until = [datetime]::UtcNow.AddSeconds(60); $page = $null
        while ($null -eq $page -and [datetime]::UtcNow -lt $until) {
            Start-Sleep -Milliseconds 200
            try {
                $port = @(Get-Content -LiteralPath (Join-Path $folder 'DevToolsActivePort') -ErrorAction Stop)[0]
                $page = @($Ui.Client.GetStringAsync("http://127.0.0.1:$port/json/list").GetAwaiter().GetResult() | ConvertFrom-Json | Where-Object { $_.type -eq 'page' -and $_.url -like "$($Ui.Origin)*" -and $_.url -notlike '*?t=*' })[0]
            } catch { $page = $null }
        }
        if ($null -eq $page) { throw 'the browser did not show the page' }
        $null = $b.Socket.ConnectAsync([uri] $page.webSocketDebuggerUrl, [Threading.CancellationToken]::None).GetAwaiter().GetResult()
        return $b
    }
    function Stop-TestBrowser { param($Browser) if ($null -ne $Browser) { $Browser.Socket.Dispose(); try { $Browser.Process.Kill($true); $null = $Browser.Process.WaitForExit(5000) } catch { Write-Debug 'already ended' }; Remove-Item -LiteralPath $Browser.Folder -Recurse -Force -ErrorAction SilentlyContinue } }
    function Invoke-Page {
        # Runs one expression in the page and returns its value.
        param($Browser, [Parameter(Mandatory)][string] $Js)
        $Browser.Id++
        $none = [Threading.CancellationToken]::None
        $ask = @{ id = $Browser.Id; method = 'Runtime.evaluate'; params = @{ expression = $Js; returnByValue = $true; awaitPromise = $true; userGesture = $true } } | ConvertTo-Json -Depth 5 -Compress
        $null = $Browser.Socket.SendAsync([ArraySegment[byte]]::new([Text.Encoding]::UTF8.GetBytes($ask)), 'Text', $true, $none).GetAwaiter().GetResult()
        $buffer = [byte[]]::new(65536)
        while ($true) {
            $all = [System.IO.MemoryStream]::new()
            do { $r = $Browser.Socket.ReceiveAsync([ArraySegment[byte]]::new($buffer), $none).GetAwaiter().GetResult(); $all.Write($buffer, 0, $r.Count) } until ($r.EndOfMessage)
            $answer = [Text.Encoding]::UTF8.GetString($all.ToArray()) | ConvertFrom-Json -AsHashtable
            if ($answer['id'] -ne $Browser.Id) { continue }
            if ($answer.result.ContainsKey('exceptionDetails')) { throw "the page: $($answer.result.exceptionDetails | ConvertTo-Json -Depth 5 -Compress)" }
            return $answer.result.result['value']
        }
    }
    function Wait-Page {
        param($Browser, [Parameter(Mandatory)][string] $Js, [int] $Seconds = 60)
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        $said = ''
        while ([datetime]::UtcNow -lt $until) {
            # A page that isn't drawn yet answers with an error of its own ("textContent of null"): look again, and say it at the end.
            try { if (Invoke-Page -Browser $Browser -Js "!!($Js)") { return }; $said = '' }
            catch { if ($_.Exception.Message -notlike 'the page: *') { throw }; $said = " Last answer: $($_.Exception.Message)" }
            Start-Sleep -Milliseconds 150
        }
        throw "waited for: $Js.$said The page: $((Invoke-Page -Browser $Browser -Js 'document.body.innerText') -replace '\s*\n\s*', ' | ')"
    }
    function Edit-UiFakeState { param($Ui, [scriptblock] $Edit) $f = Join-Path (Get-UiWorldRoot -Ui $Ui) 'fake' 'fake-state.json'; $s = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable -Depth 16; & $Edit $s; Write-WholeFile -Path $f -Text ($s | ConvertTo-Json -Depth 16) }
}

Describe 'D (unit): data/ui.json is the page''s only source of words, actions and rules' {
    It 'every action names a verb stamp.ps1 has; enforce, bootstrap and breakglass are on the never list and under no action' {
        $text = Get-Content -LiteralPath $StampScript -Raw
        $text -match '(?m)^\$Verbs = @\((?<list>[^)]*)\)' | Should -BeTrue
        $verbs = @([regex]::Matches($Matches['list'], "'([a-z-]+)'") | ForEach-Object { $_.Groups[1].Value })
        $actions = Get-UiActions
        $actions.Count | Should -BeGreaterThan 5
        foreach ($name in @($actions.Keys)) { [string] $actions[$name].verb | Should -BeIn $verbs -Because "action $name" }
        @($Data.never.verbs | Sort-Object) | Should -Be @('bootstrap', 'breakglass', 'enforce', 'key')
        foreach ($name in @($actions.Keys)) { [string] $actions[$name].verb | Should -Not -BeIn @($Data.never.verbs); $name | Should -Not -BeIn @($Data.never.verbs) }
        { Assert-UiData } | Should -Not -Throw
    }
    It 'twin: <verb> added to the page''s list stops the server before it listens, by name' -ForEach @(@{ verb = 'enforce' }, @{ verb = 'bootstrap' }, @{ verb = 'breakglass' }, @{ verb = 'key' }) {
        $rows = (Get-UiData).actions
        try {
            $rows["do-$verb"] = @{ verb = $verb; arguments = @(); title = 'x'; state_while = 'working' }
            $e = { Assert-UiData } | Should -Throw -PassThru
            $e.Exception.Reason | Should -Be 'ui-verb-never'
        } finally { $rows.Remove("do-$verb") }
    }
    It 'only the words of apply, stop and the question of a sign-out may be sent by a button: undo and the extra phrases are never under confirm.buttons' {
        @($Data.confirm.buttons.Keys | Sort-Object) | Should -Be @('apply', 'signout_desktop_on', 'stop', 'stop_open_session', 'stop_sessions_unread')
        (Get-StampData 'confirmations').phrases.apply | Should -Be 'yes'
    }
    It 'the page never says "compliant" or "certified", and the device row says "Meets the device rules" only from the verb' {
        $raw = Get-Content -LiteralPath (Join-Path $RepoRoot 'data' 'ui.json') -Raw
        $raw | Should -Not -Match '(?i)\bcompliant\b|\bcertified\b'
        $raw | Should -Not -Match 'Meets the device rules'
        foreach ($f in 'index.html', 'ui.js', 'ui.css') { (Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' $f) -Raw) | Should -Not -Match '(?i)\bcompliant\b|\bcertified\b' }
    }
    It 'the practice banner and the headers are the brief''s: the banner text, same-origin referrer, no-store, own files only, no framing' {
        $Data.practice.banner | Should -Be 'Practice mode: made-up data. Nothing here touches a tenant'
        $Data.security.headers.'Referrer-Policy' | Should -Be 'same-origin'
        $Data.security.headers.'Cache-Control' | Should -Be 'no-store'
        $csp = [string] $Data.security.headers.'Content-Security-Policy'
        $csp | Should -Match "default-src 'none'"
        $csp | Should -Match "script-src 'self'(;|$)"
        $csp | Should -Match "frame-ancestors 'none'"
        $csp | Should -Not -Match 'unsafe-inline|unsafe-eval|https?:|\*'
    }
    It 'R1: the page''s code starts stamp.ps1 and calls nothing else: no gate, undo or client code, no Graph, ARM or Terraform call' {
        $files = @((Join-Path $RepoRoot 'ui.ps1')) + @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'lib' 'ui') -Filter '*.ps1' | ForEach-Object FullName)
        foreach ($f in $files) {
            $code = (Get-Content -LiteralPath $f | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
            $code | Should -Not -MatchExactly "'(gates|undo|clients)'|(gates|undo|clients)/|'lib',? 'Clients" -Because $f
            $code | Should -Not -Match 'Invoke-RestMethod|Invoke-WebRequest|graph\.microsoft|management\.azure|Invoke-Terraform|New-StampClients|az login' -Because $f
        }
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'ui' 'Server.ps1') -Raw) | Should -Match "'stamp\.ps1'"
    }
    It 'nothing is loaded from the internet and nothing is inline: one HTML, one CSS, one JS file and the icon, own addresses only' {
        @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'ui') -File | ForEach-Object Name | Sort-Object) | Should -Be @('icon.png', 'index.html', 'ui.css', 'ui.js')
        $html = Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' 'index.html') -Raw
        foreach ($f in 'index.html', 'ui.css', 'ui.js') { (Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' $f) -Raw) | Should -Not -Match '(?i)https?://|//cdn|@import|url\(' -Because $f }
        $html | Should -Not -Match '(?i)\son[a-z]+\s*=|\sstyle\s*=|<style|<iframe|<script(?![^>]*\ssrc="/ui\.js")'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' 'ui.js') -Raw) | Should -Not -Match 'innerHTML|outerHTML|insertAdjacentHTML|document\.write|eval\(|new Function'
    }
    It 'D3: Ctrl+C in the window during a run warns once first; the second one stops; with no run it stops' {
        Get-UiInterruptAction -Running $true -Warned $false | Should -Be 'warn'
        Get-UiInterruptAction -Running $true -Warned $true | Should -Be 'stop'
        Get-UiInterruptAction -Running $false -Warned $false | Should -Be 'stop'
    }
}

Describe 'The page opens in a window of its own (data/ui.json window)' {
    BeforeAll {
        # A stand-in for Edge: pwsh itself, running a script that writes down what it was given and then waits.
        $script:System = $(if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' })
        $script:StandIn = Join-Path $TestDrive 'standin.ps1'
        Set-Content -LiteralPath $StandIn -Value 'param($Address, $Folder, [int] $Seconds) Set-Content -LiteralPath (Join-Path (Split-Path $PSCommandPath) "seen-$PID.txt") -Value @($Address, $Folder); Start-Sleep -Seconds $Seconds'
        $script:RealWindow = (Get-UiData).window
        function Set-StandIn { param([int] $Seconds, [double] $Arrive = 60)
            $script:UiData.window = @{ programs = @{ $System = @((Join-Path $TestDrive 'not-here.exe'), (Get-Process -Id $PID).Path) }; arguments = @('-NoProfile', '-NonInteractive', '-File', $StandIn, '{address}', '{profile}', "$Seconds"); arrive_seconds = $Arrive; close_wait_ms = 500 }
        }
        function Get-Seen { param($Process) $f = Join-Path $TestDrive "seen-$($Process.Id).txt"; $until = [datetime]::UtcNow.AddSeconds(30); while (-not (Test-Path $f) -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 100 }; Start-Sleep -Milliseconds 100; @(Get-Content -LiteralPath $f) }
    }
    BeforeEach { $script:Own = @{ token = 'one'; window = $null; window_clock = $null; window_state = ''; run_dir = (Join-Path $TestDrive 'ui'); profile_dir = (Join-Path $TestDrive 'ui' 'window-1') } }
    AfterEach { Close-UiWindow -Session $Own }
    AfterAll { $script:UiData.window = $RealWindow }
    It 'on Windows it is Edge as an app: one window, no other account, no cookie on the disk, a folder of its own; no other system names a program' {
        $w = $RealWindow
        @($w.programs.Keys) | Should -Be @('windows')
        @($w.programs.windows | Where-Object { $_ -notmatch '\\msedge\.exe$' }).Count | Should -Be 0
        foreach ($a in '--app={address}', '--user-data-dir={profile}', '--inprivate') { $w.arguments | Should -Contain $a }
    }
    It 'starts the first program that exists, with the address and the folder in its arguments; closing it ends that process' {
        Set-StandIn -Seconds 60
        Open-UiPage -Session $Own -Address 'http://127.0.0.1:1/?t=one' | Should -Be 'window'
        $p = [System.Diagnostics.Process]::GetProcessById($Own.window.Id)
        Get-Seen $p | Should -Be @('http://127.0.0.1:1/?t=one', $Own.profile_dir)
        Close-UiWindow -Session $Own
        $p.WaitForExit(10000) | Should -BeTrue
        $Own.window | Should -BeNullOrEmpty
        Test-Path -LiteralPath $Own.profile_dir | Should -BeTrue -Because 'the folder is made for this person only, before the program starts'
    }
    It 'opened again, the old window goes first: there is never a second one' {
        Set-StandIn -Seconds 60
        $null = Open-UiPage -Session $Own -Address 'http://127.0.0.1:1/?t=one'
        $old = [System.Diagnostics.Process]::GetProcessById($Own.window.Id)
        $null = Open-UiPage -Session $Own -Address 'http://127.0.0.1:1/?t=two'
        $old.WaitForExit(10000) | Should -BeTrue
        $Own.window.HasExited | Should -BeFalse
    }
    It 'the page arrives, then the person closes the window: each is said once' {
        Set-StandIn -Seconds 60
        $null = Open-UiPage -Session $Own -Address 'http://127.0.0.1:1/?t=one'
        Get-UiWindowNews -Session $Own | Should -Be ''
        $Own.token = $null   # the server clears it when the address is used
        Get-UiWindowNews -Session $Own | Should -Be 'arrived'
        Get-UiWindowNews -Session $Own | Should -Be ''
        $Own.window.Kill($true); $Own.window.WaitForExit(30000) | Should -BeTrue
        Get-UiWindowNews -Session $Own | Should -Be 'closed'
        Get-UiWindowNews -Session $Own | Should -Be ''
    }
    It 'the program handed the page to another process and ended: the window is open, and never called closed' {
        Set-StandIn -Seconds 0
        $null = Open-UiPage -Session $Own -Address 'http://127.0.0.1:1/?t=one'
        $Own.window.WaitForExit(30000) | Should -BeTrue
        Get-UiWindowNews -Session $Own | Should -Be ''
        $Own.token = $null
        Get-UiWindowNews -Session $Own | Should -Be 'arrived'
        Get-UiWindowNews -Session $Own | Should -Be ''
    }
    It 'a window that never opens is said, once, and never called open; twin: before the time limit nothing is said' {
        Set-StandIn -Seconds 0 -Arrive 600
        $null = Open-UiPage -Session $Own -Address 'http://127.0.0.1:1/?t=one'
        Get-UiWindowNews -Session $Own | Should -Be ''
        $script:UiData.window.arrive_seconds = 0
        Get-UiWindowNews -Session $Own | Should -Be 'missing'
        Get-UiWindowNews -Session $Own | Should -Be ''
    }
    It 'end to end, a program that fails at once: the console says that the window did not open and prints a working address' {
        $copy = Join-Path $TestDrive 'repo'
        $null = New-Item -ItemType Directory -Path $copy
        foreach ($n in 'data', 'lib', 'signers', 'ui', 'tests', 'stamp.ps1', 'ui.ps1', 'readback.schema.json') { Copy-Item -LiteralPath (Join-Path $RepoRoot $n) -Destination $copy -Recurse }
        $file = Join-Path $copy 'data' 'ui.json'; $json = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
        $json.window = @{ programs = @{ $System = @((Get-Process -Id $PID).Path) }; arguments = @('-NoProfile', '-Command', 'exit 1'); arrive_seconds = 2; close_wait_ms = 500 }
        Set-Content -LiteralPath $file -Value ($json | ConvertTo-Json -Depth 20)
        $ui = $null
        try {
            $ui = Start-TestUi -Root $copy -Window
            $ui.Lines | Should -Contain ([string] $Data.messages.window_missing)
            $ui.Lines | Should -Not -Contain ([string] $Data.messages.window_opened)
            (Send-Ui -Ui $ui -Path ($ui.Address.Substring($ui.Origin.Length)) -Cookie '').Status | Should -Be 303
        } finally { Stop-TestUi $ui }
    }
    It 'without a program that exists there is no own window: the default browser is used' {
        $script:UiData.window = @{ programs = @{ $System = @((Join-Path $TestDrive 'not-here.exe')) }; arguments = @() }
        Get-UiWindowProgram | Should -BeNullOrEmpty
        $script:UiData.window = @{ programs = @{ other = @((Get-Process -Id $PID).Path) }; arguments = @() }
        Get-UiWindowProgram | Should -BeNullOrEmpty
    }
    It 'the window''s folder is deleted at the end, and only that one' {
        $null = New-Item -ItemType Directory -Path (Join-Path $Own.profile_dir 'Default') -Force
        $other = Join-Path (Split-Path $Own.profile_dir) 'window-2'; $null = New-Item -ItemType Directory -Path $other -Force
        Remove-UiProfile -Session $Own
        Test-Path -LiteralPath $Own.profile_dir | Should -BeFalse
        Test-Path -LiteralPath $other | Should -BeTrue
    }
    It 'a folder an earlier start left behind is deleted at the next start; twin: not one whose process is alive, and nothing else' {
        $gone = [System.Diagnostics.Process]::Start([System.Diagnostics.ProcessStartInfo]@{ FileName = (Get-Process -Id $PID).Path; Arguments = '-NoProfile -Command exit'; UseShellExecute = $false }); $gone.WaitForExit()
        $parent = (Get-Process -Id $PID).Parent.Id
        foreach ($n in "window-$($gone.Id)", "window-$parent", "window-$PID", 'window-x', 'other') { $null = New-Item -ItemType Directory -Path (Join-Path $Own.run_dir $n) -Force }
        Remove-UiOldProfile -Session $Own
        foreach ($n in "window-$parent", "window-$PID", 'window-x', 'other') { Test-Path -LiteralPath (Join-Path $Own.run_dir $n) | Should -BeTrue -Because $n }
        Test-Path -LiteralPath (Join-Path $Own.run_dir "window-$($gone.Id)") | Should -BeFalse
    }
    It 'live on Windows: the real Edge shows the page in a window titled Stamp; closing it is said; Enter opens it again' -Skip:(-not $IsWindows) {
        $script:UiData.window = $RealWindow
        $si = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        $si.UseShellExecute = $false; $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.CreateNoWindow = $true; $si.WorkingDirectory = $RepoRoot
        foreach ($a in '-NoProfile', '-NonInteractive', '-File', (Join-Path $RepoRoot 'ui.ps1'), '-Offline') { $si.ArgumentList.Add($a) }
        foreach ($k in 'STAMP_FAKE_CLIENTS', 'STAMP_FAKE_STATE_DIR', 'AZURE_CONFIG_DIR') { $null = $si.Environment.Remove($k) }   # the last one is set on GitHub's Windows runner, and there the page offers no sign-out
        $p = [System.Diagnostics.Process]::Start($si)
        $lines = [System.Collections.Generic.List[string]]::new()
        $read = @{ task = $p.StandardOutput.ReadLineAsync() }
        $wait = { param([scriptblock] $Until, [string] $What)
            $end = [datetime]::UtcNow.AddSeconds(90)
            while ([datetime]::UtcNow -lt $end) {
                if ($read.task.Wait(200) -and $null -ne $read.task.Result) { $lines.Add($read.task.Result); $read.task = $p.StandardOutput.ReadLineAsync() }
                $got = & $Until
                if ($got) { return $got }
            }
            throw "waited for $What. Lines: $($lines -join ' | '). Edge windows: $(@(Get-Process msedge -ErrorAction SilentlyContinue | Where-Object MainWindowTitle | ForEach-Object MainWindowTitle) -join ' | ')"
        }
        $edge = { Get-Process msedge -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle -match 'PRACTICE MODE: Stamp' } | Select-Object -First 1 }
        try {
            $w = & $wait $edge 'the window'
            $null = & $wait { $lines -contains [string] $Data.messages.window_opened } 'the line that says it is open'
            ($lines -join ' ') | Should -Not -Match '\?t=' -Because 'the one-time address is not printed when the page has its own window'
            $w.Kill($true)
            $null = & $wait { $lines -contains [string] $Data.messages.window_closed } 'the line that says it is closed'
            $p.StandardInput.WriteLine('')
            $again = & $wait $edge 'the window again'
            $again.Id | Should -Not -Be $w.Id
        } finally { try { $p.Kill($true) } catch { Write-Debug 'already ended' } }
    }
}

Describe 'D5 (unit): a refusal is shown by its name, from data, never by the stamp''s own sentence' {
    BeforeAll {
        $script:Names = @(Get-ChildItem -Path (Join-Path $RepoRoot 'lib'), (Join-Path $RepoRoot 'signers') -Recurse -Filter '*.ps1' | ForEach-Object FullName) + @($StampScript, (Join-Path $RepoRoot 'ui.ps1')) |
            ForEach-Object { [regex]::Matches((Get-Content -LiteralPath $_ -Raw), "New-Refusal '([a-z0-9-]+)'") | ForEach-Object { $_.Groups[1].Value } } | Sort-Object -Unique
    }
    It 'every New-Refusal name in the code has a row in data, or gets the fixed sentence, its name and "see the log"' {
        $Names.Count | Should -BeGreaterThan 150
        $known = 0
        foreach ($name in $Names) {
            $v = Get-UiProblemView -Last @{ result = 'refused'; refusal = $name }
            $v.name | Should -Be $name
            if ($Data.refusals.known.ContainsKey($name)) { $known++; $v.known | Should -BeTrue; $v.message | Should -Be ([string] $Data.refusals.known[$name].message); $v.next | Should -Be ([string] $Data.refusals.known[$name].next) }
            else { $v.known | Should -BeFalse; $v.message | Should -Be 'The stamp refused to go on.' }
            "$($v.message) $($v.next)" | Should -Not -Match '(?i)refused:|\{|\}|[0-9a-f]{8}-[0-9a-f]{4}'
        }
        $known | Should -BeGreaterThan 25
    }
    It 'every row in data is a name the code can throw (no row for a refusal that does not exist)' {
        foreach ($name in @($Data.refusals.known.Keys)) { $name | Should -BeIn $Names }
        foreach ($name in @($Data.signin.refusals.Keys)) { $name | Should -BeIn $Names }
    }
    It 'tenant-mismatch has its own row: the stamp''s sentence for it holds the domain and both ids' {
        $v = Get-UiProblemView -Last @{ result = 'refused'; refusal = 'tenant-mismatch' }
        $v.known | Should -BeTrue
        $v.message | Should -Be 'You are signed in to a different tenant than the values file names.'
    }
    It 'an error that is not a refusal gets the error sentence and "see the log"' {
        $v = Get-UiProblemView -Last @{ result = 'failed'; refusal = '' }
        $v.message | Should -Be ([string] $Data.messages.error)
        $v.next | Should -Be ([string] $Data.messages.see_log)
    }
}

Describe 'D4 (unit): the views are built from what a verb wrote, through data' {
    It 'the owner''s line: "12 of 33 done", the plain name of the item it is on and how long it has run; of several at once, the one that has run longest' {
        $planned = @(1..33 | ForEach-Object { "module.avd.azurerm_subnet.s$_" })
        $t0 = [datetime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        $events = @(@{ utc = $t0.ToString('o'); kind = 'stage'; id = 'apply'; state = 'started'; seconds = 0 })
        foreach ($i in 1..12) { $events += @{ utc = $t0.AddSeconds($i).ToString('o'); kind = 'resource'; id = "module.avd.azurerm_subnet.s$i"; state = 'started'; seconds = 0; action = 'create' }; $events += @{ utc = $t0.AddSeconds($i + 1).ToString('o'); kind = 'resource'; id = "module.avd.azurerm_subnet.s$i"; state = 'done'; seconds = 1; action = 'create' } }
        $events += @{ utc = $t0.AddSeconds(20).ToString('o'); kind = 'resource'; id = 'module.avd.azurerm_subnet.s13'; state = 'started'; seconds = 0; action = 'create' }
        $events += @{ utc = $t0.AddSeconds(50).ToString('o'); kind = 'resource'; id = 'module.avd.azurerm_subnet.s14'; state = 'started'; seconds = 0; action = 'create' }
        $v = Get-UiBuildView -Build @{ kind = 'build'; running = $true; result = $null; planned = $planned; events = $events } -Now $t0.AddSeconds(95)
        $v.count | Should -Be '12 of 33 done'
        $v.total | Should -Be 33
        $v.now | Should -Be 'Now: Subnet 13, for 1 min 15 s'
        @($v.items | Where-Object { $_.state -eq 'working' }).Count | Should -Be 2
        @($v.items | Where-Object { $_.state -eq 'waiting' }).Count | Should -Be 19
        ($v | ConvertTo-Json -Depth 6) | Should -Not -Match 'azurerm|module\.'   # no raw Terraform outside the log
    }
    It 'after the last event, with nothing in flight: the step in plain words, "still working" and a running clock' {
        $t0 = [datetime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        $events = @(@{ utc = $t0.ToString('o'); kind = 'stage'; id = 'apply'; state = 'started'; seconds = 0 }, @{ utc = $t0.AddSeconds(5).ToString('o'); kind = 'stage'; id = 'terraform apply (all)'; state = 'started'; seconds = 0 })
        $v = Get-UiBuildView -Build @{ kind = 'build'; running = $true; result = $null; planned = @('azurerm_resource_group.this'); events = $events } -Now $t0.AddSeconds(47)
        $v.count | Should -Be '0 of 1 done'
        $v.now | Should -Be 'Making the changes. Still working, for 42 s'
    }
    It 'a resource type data does not know is counted under Other and shown as "Other item"; a known one by its plain name' {
        (Get-UiPlainName -Address 'module.x.some_new_thing.a[0]').group | Should -Be 'other'
        (Get-UiPlainName -Address 'module.x.some_new_thing.a[0]').name | Should -Be 'Other item'
        (Get-UiPlainName -Address 'module.ca.azuread_conditional_access_policy.this["mfa-all-users"]').name | Should -Be 'Sign-in rule'
        (Get-UiPlainName -Address 'module.intune.msgraph_resource.compliance').group | Should -Be 'device_rules'
        (Get-UiPlainName -Address 'module.authstrength.msgraph_resource.strength').group | Should -Be 'signin_rules'
    }
    It 'every resource type the modules declare has plain words in data (none falls to Other today)' {
        $types = @(Get-ChildItem -Path (Join-Path $RepoRoot 'modules') -Recurse -Filter '*.tf' | ForEach-Object { [regex]::Matches((Get-Content -LiteralPath $_.FullName -Raw), '(?m)^resource "([a-z0-9_]+)" "([a-z0-9_]+)"') | ForEach-Object { "$($_.Groups[1].Value).$($_.Groups[2].Value)" } } | Sort-Object -Unique)
        $types.Count | Should -BeGreaterThan 20
        foreach ($t in $types) { (Get-UiPlainName -Address "module.m.$t").group | Should -Not -Be 'other' -Because $t }
    }
    It 'the card: a row the page does not know is shown by its own label; only the fields data names are passed on' {
        $rb = @{ card = @{ stamped = $true; connect_ready = @{ ready = $false; reasons = @('the desktop is not assigned') }; rows = @(
                    @{ id = 'power'; label = 'Power'; value = 'running'; text = 'Running'; read_utc = '2026-01-01T00:00:00Z'; reason = $null },
                    @{ id = 'redirections'; label = 'What crosses between the PC and the desktop'; value = 'as-stamped'; text = 'As stamped'; read_utc = '2026-01-01T00:00:00Z'; reason = $null; upn = 'someone@example.onmicrosoft.com'; object_id = '77777777-7777-7777-7777-777777777777' },
                    @{ id = 'disk'; label = 'Disk'; value = 'no-evidence'; text = ''; read_utc = $null; reason = 'the read failed (403)' }) } }
        $v = Get-UiCardView -Readback $rb
        @($v.rows | ForEach-Object { $_.label }) | Should -Be @('Power', 'What crosses between the PC and the desktop', 'Disk')
        $v.rows[1].tone | Should -Be 'info'
        $v.rows[2].tone | Should -Be 'unknown'
        foreach ($r in $v.rows) { @($r.Keys | Where-Object { $_ -notin @($Data.desktop.pass_on) + @('tone') }).Count | Should -Be 0 }
        ($v | ConvertTo-Json -Depth 6) | Should -Not -Match 'onmicrosoft|77777777'
        $v.ready | Should -BeFalse
    }
    It 'after the last resource, while the policies are put on: the count stays full and the line says what it waits for' {
        $t = [datetime]::UtcNow
        $events = @(
            @{ utc = $t.AddSeconds(-90).ToString('o'); kind = 'resource'; id = 'module.avd.azurerm_subnet.x'; state = 'started'; seconds = 0 }
            @{ utc = $t.AddSeconds(-80).ToString('o'); kind = 'resource'; id = 'module.avd.azurerm_subnet.x'; state = 'done'; seconds = 10 }
            @{ utc = $t.AddSeconds(-70).ToString('o'); kind = 'stage'; id = [string] (Get-StampData 'terraform').progress.workstation_stage; state = 'started'; seconds = 0 }
        )
        $v = Get-UiBuildView -Build @{ kind = 'build'; running = $true; result = $null; planned = @('module.avd.azurerm_subnet.x'); events = $events } -Now $t
        $v.count | Should -Be '1 of 1 done'
        $v.now | Should -Match '^Everything is made\. Putting the policies on the desktop, up to 15 minutes\. Still working, for 1 min 10 s$'
    }
    It 'every row value stamp status can write has its own icon in data, and every kind the read-back writes for the desktop has plain words' {
        $card = (Get-StampData 'connect').card
        foreach ($part in 'desktop_ready', 'redirections', 'disk', 'policies', 'assigned', 'device_rules', 'remote_sign_in') {
            foreach ($k in @($card[$part].Keys)) { if ($card[$part][$k] -is [System.Collections.IDictionary]) { $Data.desktop.value_tones.ContainsKey([string] $card[$part][$k].value) | Should -BeTrue -Because "$part $k" } }
        }
        $text = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'Workstation.ps1') -Raw
        $types = @([regex]::Matches($text, "type = '([a-z-]+)'") | ForEach-Object { $_.Groups[1].Value })
        $types.Count | Should -Be 3
        foreach ($type in $types) { $Data.check.kinds.ContainsKey($type) | Should -BeTrue -Because $type }
    }
    It 'after a change the page asks for the status every 15 seconds for some minutes, then every minute again' {
        $s = @{ soon = $null }
        Get-UiReadSeconds -Session $s | Should -Be 60
        $s.soon = [pscustomobject]@{ Elapsed = [timespan]::FromMinutes(4) }
        Get-UiReadSeconds -Session $s | Should -Be 15
        $s.soon = [pscustomobject]@{ Elapsed = [timespan]::FromMinutes(6) }
        Get-UiReadSeconds -Session $s | Should -Be 60
    }
    It 'the line about the sign-in: <why>' -ForEach @(
        @{ why = 'nothing read yet'; state = 'unknown'; account = $null; line = 'Not checked yet who is signed in'; tone = '' }
        @{ why = 'the right account'; state = 'in'; account = @{ user = 'a@b.example'; tenant = 'B'; desktop_user = '' }; line = 'Signed in as a@b.example, B'; tone = '' }
        @{ why = 'an older Azure CLI without the tenant''s name'; state = 'in'; account = @{ user = 'a@b.example'; tenant = ''; desktop_user = '' }; line = 'Signed in as a@b.example'; tone = '' }
        @{ why = 'not the desktop''s user'; state = 'in'; account = @{ user = 'a@b.example'; tenant = 'B'; desktop_user = 'c@b.example' }; line = 'Signed in as a@b.example, B. The desktop belongs to c@b.example.'; tone = '' }
        @{ why = 'another tenant'; state = 'wrong'; account = @{ user = 'a@c.example'; tenant = 'C'; desktop_user = 'c@b.example' }; line = 'Signed in as a@c.example, C. That is not the tenant or subscription this desktop belongs to'; tone = 'warn' }
        @{ why = 'nobody'; state = 'out'; account = @{ user = ''; tenant = ''; desktop_user = '' }; line = 'Not signed in'; tone = '' }
        @{ why = 'signed out since: the old name is gone'; state = 'out'; account = @{ user = 'a@b.example'; tenant = 'B'; desktop_user = '' }; line = 'Not signed in'; tone = '' }
    ) {
        $v = Get-UiAccountView -Session @{ signin = $state; account = $account }
        $v.line | Should -BeExactly $line
        $v.tone | Should -BeExactly $tone
    }
    It 'a timed read that is stopped, and a start that was killed, leave no file with the name; twins: a living start''s file and any other file stay' {
        $dir = Join-Path $TestDrive 'ui-run'; $null = New-Item -ItemType Directory -Path $dir -Force
        $child = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -PassThru
        $mine = Join-Path $dir "progress-$PID-1.jsonl"; 'you@practice.example' | Set-Content -LiteralPath $mine
        $s = @{ run_dir = $dir; run = @{ finished = $false; quiet = $true; process = $child; progress = $mine } }
        Stop-UiQuietRun -Session $s
        Test-Path -LiteralPath $mine | Should -BeFalse
        $s.run | Should -BeNullOrEmpty
        $gone = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-Command', 'exit' -PassThru; $gone.WaitForExit()
        $alive = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -PassThru
        try {
            foreach ($n in "progress-$($gone.Id)-3.jsonl", "progress-$($alive.Id)-3.jsonl", "progress-$PID-2.jsonl", 'progress-notes.jsonl') { 'x' | Set-Content -LiteralPath (Join-Path $dir $n) }
            Remove-UiOldProgress -Session $s
            @(Get-ChildItem -LiteralPath $dir -File | ForEach-Object Name | Sort-Object) | Should -Be (@("progress-$($alive.Id)-3.jsonl", "progress-$PID-2.jsonl", 'progress-notes.jsonl') | Sort-Object)
        } finally { $alive.Kill() }
    }
    It 'once the sign-in has run out, a read that still finds the account does not bring it back; twin: an action that needed the sign-in does' {
        $dir = Join-Path $TestDrive 'ui-signin'; $null = New-Item -ItemType Directory -Path $dir -Force
        $end = { param($S, [string] $Action, [int] $Exit, [string[]] $Lines)
            $f = Join-Path $dir 'p.jsonl'; $Lines | Set-Content -LiteralPath $f
            $row = (Get-UiActions)[$Action]
            Complete-UiRun -Session $S -Run @{ action = $Action; verb = $row.verb; quiet = $row.Contains('quiet'); view = $(if ($row.Contains('view') -and $row.view -eq 'card') { 'card' } else { '' }); build_kind = ''; planned = @(); replaced = @(); progress = $f } -Exit $Exit }
        $account = '{"utc":"2026-01-01T00:00:00Z","kind":"account","id":"operator","state":"in","seconds":0,"user":"a@b.example","tenant":"B","desktop_user":""}'
        $s = @{ state_dir = $dir; run_dir = $dir; practice = $false; signin = 'unknown'; account = $null; last = $null; notice = $null; notice_for = ''; card = $null; soon = $null; run = $null; plan = $null; build = $null }
        & $end $s 'status-timed' 0 @($account)
        $s.signin | Should -Be 'in'
        $s.read_once | Should -BeTrue
        & $end $s 'plan' 2 @($account, '{"utc":"2026-01-01T00:00:00Z","kind":"end","id":"plan","state":"failed","seconds":1,"reason":"operator-not-signed-in"}')
        $s.signin | Should -Be 'out'
        & $end $s 'status-timed' 0 @($account)
        "$($s.signin): $((Get-UiAccountView -Session $s).line)" | Should -Be 'out: Not signed in'
        & $end $s 'signin' 0 @($account)
        "$($s.signin): $((Get-UiAccountView -Session $s).line)" | Should -Be 'in: Signed in as a@b.example, B'
    }
    It 'the power word picks the words on the Connect button and whether Stop is there; a word the page does not know gets the default' {
        $view = { param($Value) (Get-UiCardView -Readback @{ card = @{ stamped = $true; connect_ready = @{ ready = $true; reasons = @() }; rows = @([ordered]@{ id = 'power'; label = 'x'; value = $Value; text = 'y'; read_utc = $null; reason = $null }) } }).power }
        foreach ($row in @('running', 'Connect', $true), @('stopped', 'Start and connect', $true), @('deallocated', 'Start and connect', $false), @('no-evidence', 'Connect', $false)) {
            $p = & $view $row[0]
            "$($p.connect) $($p.stop)" | Should -Be "$($row[1]) $($row[2])" -Because $row[0]
        }
    }
    It 'policies that are not on the desktop have a button that puts them on; twin: policies that are on have none' {
        $view = { param($Value) (Get-UiCardView -Readback @{ card = @{ stamped = $true; connect_ready = @{ ready = $true; reasons = @() }; rows = @([ordered]@{ id = 'policies'; label = 'x'; value = $Value; text = 'y'; read_utc = $null; reason = $null }) } }).rows[0] }
        (& $view 'not-on').button.action | Should -Be 'workstation'
        (& $view 'not-on').text | Should -Be 'Not on this desktop yet' -Because 'the button is there, so the command is not'
        (& $view 'on').Contains('button') | Should -BeFalse
    }
    It 'under Connect stands who opens the desktop, and that the page''s sign-in is only for changes; twin: a values file without a name has no such line' {
        $dir = Join-Path $TestDrive 'opens'; $null = New-Item -ItemType Directory -Path (Join-Path $dir 'state' 'ui') -Force
        $values = Join-Path $dir 'values.json'
        @{ state_dir = (Join-Path $dir 'state'); desktop_user_upn = 'c@b.example' } | ConvertTo-Json | Set-Content -LiteralPath $values
        (Get-UiState -Session (New-UiSession -ValuesPath $values)).texts.desktop.opens_as | Should -Be "The desktop always opens for c@b.example, with the account Windows App remembers. If Windows App asks, use that account. The sign-in on this page doesn't change that: it is only for changes to the desktop."
        # Seen on a real PC: signed in on the page as somebody else, and the desktop still opened for its own user.
        $other = New-UiSession -ValuesPath $values; $other.signin = 'in'; $other.account = @{ user = 'a@b.example'; tenant = 'B'; desktop_user = ''; shared_folder = $false }
        (Get-UiState -Session $other).texts.desktop.opens_as | Should -Match 'always opens for c@b\.example'
        @{ state_dir = (Join-Path $dir 'state') } | ConvertTo-Json | Set-Content -LiteralPath $values
        (Get-UiState -Session (New-UiSession -ValuesPath $values)).texts.desktop.opens_as | Should -Be ''
        Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' 'ui.js') -Raw | Should -Match 'if \(d\.opens_as\)'
    }
    It 'a row that waits for the sign-in is calm on the page, with its words and no reason; twin: a failed read is "not known"' {
        $view = { param($Row) (Get-UiCardView -Readback @{ card = @{ stamped = $true; connect_ready = @{ ready = $true; reasons = @() }; rows = @($Row) } }).rows[0] }
        $r = & $view ([ordered]@{ id = 'remote_sign_in'; label = 'x'; value = 'sign-in'; text = 'Sign in to see this'; read_utc = $null; reason = $null })
        "$($r.tone) $($r.text) $($r.reason)" | Should -Be 'info Sign in to see this '
        (& $view ([ordered]@{ id = 'remote_sign_in'; label = 'x'; value = 'no-evidence'; text = $null; read_utc = $null; reason = 'y' })).tone | Should -Be 'unknown'
    }
    It 'the page never calls the desktop secure: the sign-in rules may still be in test mode' {
        foreach ($k in @($Data.states.Keys)) { if ($Data.states[$k] -is [System.Collections.IDictionary]) { [string] $Data.states[$k].sentence | Should -Not -Match '(?i)secure' } }
        $Data.title | Should -Not -Match '(?i)secure'
    }
    It 'what a person should know before the yes stands with the plan AND in the question; twin: a plan without it, and another question, say nothing' {
        $dir = Join-Path $TestDrive 'notes'; $null = New-Item -ItemType Directory -Path (Join-Path $dir 'state' 'ui') -Force
        $values = Join-Path $dir 'values.json'; @{ state_dir = (Join-Path $dir 'state') } | ConvertTo-Json | Set-Content -LiteralPath $values
        $line = [string] (Get-StampData 'terraform').summary.size_line
        $line | Should -Match 'turns the desktop off, changes it, and starts it again if it was running\. Anyone signed in is cut off'
        $progress = Join-Path $dir 'p.jsonl'
        $ask = { param([string] $Name, [string[]] $Notes)
            @{ utc = '2026-12-24T00:00:00Z'; kind = 'confirm'; id = $Name; state = 'started' } | ConvertTo-Json -Compress | Set-Content -LiteralPath $progress
            $s = New-UiSession -ValuesPath $values
            $s.plan = @{ run_id = 'x'; shown = $false; desktop_lost = $false; notes = $Notes; changes = @(@{ address = 'module.avd.azurerm_windows_virtual_machine.session_host'; action = 'update' }) }
            $s.run = @{ action = $(if ($Name -eq 'stop') { 'stop' } else { 'apply' }); verb = 'x'; quiet = $false; view = ''; build_kind = 'build'; planned = @(); replaced = @(); progress = $progress; answered = 0; finished = $false; clock = [System.Diagnostics.Stopwatch]::StartNew() }
            Get-UiState -Session $s
        }
        $s = & $ask 'apply' @($line)
        @($s.plan.notes) | Should -Be @($line)
        $s.confirm.about | Should -Contain $line
        (& $ask 'apply' @()).confirm.about | Should -Not -Contain $line
        @((& $ask 'apply' @()).plan.notes).Count | Should -Be 0
        (& $ask 'stop' @($line)).confirm.about | Should -Not -Contain $line
        Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' 'ui.js') -Raw | Should -Match 'S\.plan\.notes'
    }
    It 'the plan: a delete or a replace is a line of its own, never inside the number; one that loses the desktop has its own line and no normal Build button' {
        $view = { param($Changes, [bool] $Lost) Get-UiPlanView -Session @{ values_path = '/none'; plan = @{ run_id = 'x'; shown = $false; desktop_lost = $Lost; changes = @($Changes) } } }
        $vm = 'module.avd.azurerm_windows_virtual_machine.session_host'
        $v = & $view @(@{ address = $vm; action = 'replace' }, @{ address = 'module.avd.azurerm_subnet.x'; action = 'create' }) $true
        $v.line | Should -Be 'This plan will make 1 new thing.'
        (@($v.groups | ForEach-Object { [int] $_.count }) | Measure-Object -Sum).Sum | Should -Be 1 -Because 'the groups add up to the number'
        $v.warning | Should -Be 'This replaces your desktop. Everything on it is deleted.'
        $v.build_label | Should -Be 'Go on without this desktop'
        "$($v.removals[0].label): $($v.removals[0].word), $($v.removals[0].tone)" | Should -Be 'The desktop (virtual machine): Deleted and made again, warn'
        # the normal update of an existing stamp: nothing alarming
        $u = & $view @(@{ address = 'module.avd.azurerm_virtual_desktop_host_pool.this'; action = 'update' }, @{ address = 'module.intune.msgraph_resource.compliance["old"]'; action = 'delete' }, @{ address = 'module.intune.msgraph_resource.compliance["new"]'; action = 'create' }) $false
        $u.line | Should -Be 'This plan will make 1 new thing and change 1 thing.'
        @($u.named | ForEach-Object { "$($_.label): $($_.word)" }) | Should -Be @('Desktop pool: Changes', 'Device rule set 2: New')
        $u.warning | Should -Be ''
        $u.build_label | Should -Be 'Build it'
        @($u.removals | ForEach-Object { "$($_.word), $($_.tone)" }) | Should -Be @('Swapped for a new one, info')
        # three sign-in rules go and one other comes: three deletes, no swap
        $ca = 'module.ca.azuread_conditional_access_policy.this'
        $r = & $view @(@{ address = "$ca[`"a`"]"; action = 'delete' }, @{ address = "$ca[`"b`"]"; action = 'delete' }, @{ address = "$ca[`"c`"]"; action = 'delete' }, @{ address = "$ca[`"d`"]"; action = 'create' }) $false
        @($r.removals | ForEach-Object { "$($_.word), $($_.tone)" }) | Should -Be @('Deleted, warn', 'Deleted, warn', 'Deleted, warn')
        # a rule that goes is named by what it does; every rule has such a name
        $n = & $view @(@{ address = "$ca[`"mfa-all-users`"]"; action = 'delete' }) $false
        $n.removals[0].label | Should -Be 'Sign-in rule: everyone needs MFA'
        foreach ($t in (Get-StampData 'ca-templates').templates.Values) { [string] $t.plain_name | Should -Not -BeNullOrEmpty }
        # a delete that nothing makes again
        @((& $view @(@{ address = 'module.ca.azuread_conditional_access_policy.x'; action = 'delete' }) $false).removals)[0].tone | Should -Be 'warn'
    }
    It 'a replaced item is done only when the new one is made: the count never goes down' {
        $t = [datetime]::UtcNow
        $id = 'module.avd.azurerm_windows_virtual_machine.session_host'
        $row = { param($State, $Action, $Ago) @{ utc = $t.AddSeconds(-$Ago).ToString('o'); kind = 'resource'; id = $id; state = $State; seconds = 5; action = $Action } }
        $events = @((& $row 'started' 'delete' 60), (& $row 'done' 'delete' 50))
        $build = { param($Events, $Replaced) Get-UiBuildView -Build @{ kind = 'build'; running = $true; result = $null; planned = @($id); replaced = @($Replaced); events = @($Events) } -Now $t }
        (& $build $events $id).done | Should -Be 0
        (& $build $events @()).done | Should -Be 1 -Because 'a plain delete is done when it is deleted'
        (& $build ($events + @((& $row 'started' 'create' 49), (& $row 'done' 'create' 5))) $id).done | Should -Be 1
    }
    It 'the checklist: OK or missing per kind, a kind data does not know by its own name, and no id' {
        $rb = @{ finished_utc = '2026-01-01T00:00:00Z'; counts = @{ ca_policies_report_only = 2; ca_policies_enabled = 0 }; objects = @(@{ id = 'cccccccc-0000-0000-0000-000000000001'; type = 'ca-policy'; state = 'OK' }, @{ id = 'cccccccc-0000-0000-0000-000000000002'; type = 'ca-policy'; state = 'MISSING' }, @{ id = 'x'; type = 'new-kind'; state = 'OK' }) }
        $v = Get-UiCheckView -Readback $rb
        "$($v.rows[0].label): $($v.rows[0].line) $($v.rows[0].word)" | Should -Be 'Sign-in rules: 1 of 2 OK Missing'
        "$($v.rows[1].label): $($v.rows[1].line) $($v.rows[1].word)" | Should -Be 'new-kind: 1 of 1 OK OK'
        $v.mode_line | Should -Be 'Sign-in rules: test mode. They report what they would do and block nothing yet.'
        ($v | ConvertTo-Json -Depth 6) | Should -Not -Match 'cccccccc'
    }
}

Describe 'D4 (end-to-end on the fakes, stamp.ps1): the two rules the page relies on live in the verb' {
    BeforeEach { $script:w = New-TestWorld }
    It 'apply -ExpectPlan refuses plan-not-shown when the newest plan on file is another one, and builds the one that was shown' {
        (Invoke-Stamp -Verb 'plan' -Values $w.values).exit | Should -Be 0
        $first = (Get-LatestReadback -World $w).run_id
        Start-Sleep -Milliseconds 1100
        (Invoke-Stamp -Verb 'plan' -Values $w.values).exit | Should -Be 0
        $second = (Get-LatestReadback -World $w).run_id
        $r = Invoke-Stamp -Verb 'apply' -Values $w.values -Typed @($Typed.apply) -ExtraArgs @('-ExpectPlan', $first)
        $r.exit | Should -Be 2
        (Get-LatestReadback -World $w).refusal | Should -Be 'plan-not-shown'
        @((Read-FakeState).calls | Where-Object { $_ -like 'apply:*' }).Count | Should -Be 0
        (Invoke-Stamp -Verb 'apply' -Values $w.values -Typed @($Typed.apply) -ExtraArgs @('-ExpectPlan', $second)).exit | Should -Be 0
    }
    It 'status -Timed makes no run bundle and keeps only the newest status read-back; a plain status keeps both' {
        (Invoke-Stamp -Verb 'status' -Values $w.values).exit | Should -Be 0
        $bundles = Join-Path $w.state ([string] (Get-StampData 'gates').bundle.dir)
        $before = @(Get-ChildItem -LiteralPath $bundles -Directory).Count
        foreach ($i in 1..3) { (Invoke-Stamp -Verb 'status' -Values $w.values -ExtraArgs @('-Timed')).exit | Should -Be 0 }
        @(Get-ChildItem -LiteralPath (Join-Path $w.state 'readback') -Filter 'readback-status-*.json').Count | Should -Be 1
        @(Get-ChildItem -LiteralPath $bundles -Directory).Count | Should -Be $before
        (Get-LatestReadback -World $w).verb | Should -Be 'status'
    }
    It 'the offline world is one function: cycle.ps1 and the practice page both call New-OfflineStampWorld, and neither writes a values file of its own' {
        $cycle = Get-Content -LiteralPath (Join-Path $RepoRoot 'cycle.ps1') -Raw
        $cycle | Should -Match 'New-OfflineStampWorld'
        $cycle | Should -Not -Match 'Add-FakeStampTenant|desktop_user_upn'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'tests' 'pester' 'fakes' 'New-PracticeWorld.ps1') -Raw) | Should -Match 'New-OfflineStampWorld'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'ui.ps1') -Raw) | Should -Not -Match 'Add-FakeStampTenant|desktop_user_upn|tenant_id'
    }
}

Describe 'D2 and D3 (end-to-end over HTTP, a real ui.ps1 -Offline): who may talk to the page' {
    BeforeAll {
        $script:ui = Start-TestUi
        $script:ui | Add-Member -NotePropertyName CookieName -NotePropertyValue ([string] $Data.security.cookie_name)
    }
    AfterAll { Stop-TestUi -Ui $script:ui }
    It 'the window says practice mode, prints a 127.0.0.1 address with a token, and listens on 127.0.0.1 only' {
        $ui.Lines[0] | Should -Be 'Practice mode: made-up data. Nothing here touches a tenant'
        $ui.Address | Should -Match '^http://127\.0\.0\.1:\d+/\?t=[A-Za-z0-9_-]{40,}$'
        # 127.0.0.1 answers; the same port on every other address of this machine does not
        $reach = { param([System.Net.IPAddress] $Address) $c = [System.Net.Sockets.TcpClient]::new($Address.AddressFamily); try { $t = $c.ConnectAsync($Address, $ui.Port); return ($t.Wait(1500) -and $c.Connected) } catch { return $false } finally { $c.Dispose() } }
        & $reach ([System.Net.IPAddress]::Loopback) | Should -BeTrue
        $others = @([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | ForEach-Object { $_.GetIPProperties().UnicastAddresses } | Where-Object { $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and -not [System.Net.IPAddress]::IsLoopback($_.Address) } | ForEach-Object { $_.Address })
        foreach ($a in $others) { & $reach $a | Should -BeFalse -Because "the page must not answer on $a" }
    }
    It 'without the cookie every route answers 403: <method> <path>' -ForEach @(@{ method = 'GET'; path = '/' }, @{ method = 'GET'; path = '/ui.js' }, @{ method = 'GET'; path = '/ui.css' }, @{ method = 'GET'; path = '/api/state' }, @{ method = 'GET'; path = '/api/log' }, @{ method = 'POST'; path = '/api/run' }, @{ method = 'POST'; path = '/api/typed' }, @{ method = 'GET'; path = '/nothing' }) {
        $a = @{ Ui = $ui; Method = $method; Path = $path; Cookie = ''; Origin = $ui.Origin }
        if ($method -eq 'POST') { $a['Body'] = '{"action":"plan"}' }
        $r = Send-Ui @a
        $r.Status | Should -Be 403
        $r.Text | Should -Not -Match 'Your desktop|"state"'
    }
    It 'a wrong token is refused; the right one is swapped for a cookie (HttpOnly, SameSite=Strict) and sends the browser to / with no token in the address' {
        (Send-Ui -Ui $ui -Path '/?t=not-the-token' -Cookie '').Status | Should -Be 403
        $r = Enter-Ui -Ui $ui
        $r.Status | Should -Be 303
        $r.Headers['Location'] | Should -Be '/'
        $r.Headers['Set-Cookie'] | Should -Match '^stamp_ui=[A-Za-z0-9_-]{40,}; HttpOnly; SameSite=Strict; Path=/$'
        (Send-Ui -Ui $ui -Path '/api/state').Status | Should -Be 200
    }
    It 'twin: the token used twice is refused the second time' {
        $r = Send-Ui -Ui $ui -Path ($ui.Address.Substring($ui.Origin.Length)) -Cookie ''
        $r.Status | Should -Be 403
        $r.Headers.ContainsKey('Set-Cookie') | Should -BeFalse
    }
    It 'a made-up cookie is refused' {
        (Send-Ui -Ui $ui -Path '/api/state' -Cookie ('A' * 43)).Status | Should -Be 403
    }
    It 'every answer carries the headers: own files only, no inline script, no framing, no-store, Referrer-Policy same-origin (<path>)' -ForEach @(@{ path = '/' }, @{ path = '/ui.js' }, @{ path = '/ui.css' }, @{ path = '/api/state' }) {
        $r = Send-Ui -Ui $ui -Path $path
        $r.Status | Should -Be 200
        $r.Headers['Content-Security-Policy'] | Should -Be ([string] $Data.security.headers.'Content-Security-Policy')
        $r.Headers['Cache-Control'] | Should -Match 'no-store'
        $r.Headers['Referrer-Policy'] | Should -Be 'same-origin'
        $r.Headers['X-Content-Type-Options'] | Should -Be 'nosniff'
    }
    It 'twin: a wrong Host is refused even with the cookie (<name>)' -ForEach @(@{ name = 'evil.example' }, @{ name = 'localhost:{port}' }, @{ name = '127.0.0.1' }, @{ name = '127.0.0.1:1' }) {
        $r = Send-Ui -Ui $ui -Path '/api/state' -HostHeader $name.Replace('{port}', [string] $ui.Port)
        $r.Status | Should -BeIn @(400, 403, 404)
        $r.Text | Should -Not -Match '"state"'
    }
    It 'twin: a POST with <name> is refused and starts nothing' -ForEach @(@{ name = 'no Origin'; origin = $null }, @{ name = 'another site''s Origin'; origin = 'http://evil.example' }, @{ name = 'Origin: null (what a browser sends under no-referrer)'; origin = 'null' }, @{ name = 'our host on another port'; origin = 'http://127.0.0.1:1' }) {
        $r = Send-Ui -Ui $ui -Method POST -Path '/api/run' -Body '{"action":"plan"}' -Origin $origin
        $r.Status | Should -Be 403
        (Get-UiNow -Ui $ui).running | Should -BeNullOrEmpty
    }
    It 'the only input is an action name from data''s list: <name> is refused' -ForEach @(
        @{ name = 'an extra key'; body = '{"action":"plan","values":"/tmp/x"}'; status = 400 }
        @{ name = 'a verb key'; body = '{"verb":"plan"}'; status = 400 }
        @{ name = 'an argument in the name'; body = '{"action":"plan -Values x"}'; status = 400 }
        @{ name = 'a path'; body = '{"action":"../stamp.ps1"}'; status = 400 }
        @{ name = 'a list'; body = '["plan"]'; status = 400 }
        @{ name = 'not JSON'; body = 'action=plan'; status = 400 }
        @{ name = 'a number'; body = '{"action":5}'; status = 400 }
        @{ name = 'an unknown action'; body = '{"action":"format-disk"}'; status = 400 }
    ) {
        $r = Send-Ui -Ui $ui -Method POST -Path '/api/run' -Body $body -Origin $ui.Origin
        $r.Status | Should -Be $status
        (Get-UiNow -Ui $ui).running | Should -BeNullOrEmpty
    }
    It 'R3: <verb> is refused by name and nothing starts' -ForEach @(@{ verb = 'enforce' }, @{ verb = 'bootstrap' }, @{ verb = 'breakglass' }) {
        $r = Send-Ui -Ui $ui -Method POST -Path '/api/run' -Body "{`"action`":`"$verb`"}" -Origin $ui.Origin
        $r.Status | Should -Be 403
        $r.Json.name | Should -Be 'never'
        $r.Json.message | Should -Be "This page never does that. ($verb)"
        (Get-UiNow -Ui $ui).running | Should -BeNullOrEmpty
    }
    It 'no file but the page''s own is served: <path>' -ForEach @(@{ path = '/data/ui.json' }, @{ path = '/stamp.ps1' }, @{ path = '/..%2Fstamp.ps1' }, @{ path = '/ui/../stamp.ps1' }, @{ path = '/index.html' }) {
        $r = Send-Ui -Ui $ui -Path $path
        # 403 too: on Windows the escaped path '/..%2Fstamp.ps1' is answered 403, not 400 or 404. What matters is the next line: no file comes back.
        if ($r.Status -eq 403) { Write-Information -MessageData "note: $path was answered 403 with: $($r.Text)" -InformationAction Continue }
        $r.Status | Should -BeIn @(400, 403, 404)
        $r.Text | Should -Not -Match 'param\(|schema_version'
    }
    It 'a typed line with nothing waiting for one is refused in words; a body over the limit is refused' {
        $r = Send-Ui -Ui $ui -Method POST -Path '/api/typed' -Body '{"line":"yes"}' -Origin $ui.Origin
        $r.Status | Should -Be 409
        $r.Json.message | Should -Be 'Nothing is waiting for typed words.'
        (Send-Ui -Ui $ui -Method POST -Path '/api/run' -Body ('{"action":"' + ('p' * 4000) + '"}') -Origin $ui.Origin).Status | Should -Be 400
    }
    It 'D3: one run at a time: a second start is refused in words, and the first goes on' {
        (Start-UiAction -Ui $ui -Action 'plan').Status | Should -Be 202
        $second = Start-UiAction -Ui $ui -Action 'signin'
        $second.Status | Should -Be 409
        $second.Json.message | Should -Be 'Something is already running. Wait for it to finish.'
        $seen = @(Wait-UiState -Ui $ui -State 'planned', 'problem')
        $seen[-1].state | Should -Be 'planned'
    }
    It 'D4: a click never loses to a timed read (the click stops it), and a timed read is skipped while something runs' {
        (Start-UiAction -Ui $ui -Action 'status-timed').Status | Should -Be 202
        $click = Start-UiAction -Ui $ui -Action 'signin'
        $click.Status | Should -Be 202 -Because 'the timed read must give way to the click'
        $timed = Start-UiAction -Ui $ui -Action 'status-timed'
        $timed.Status | Should -Be 200
        $timed.Json.skipped | Should -BeTrue
        $seen = @(Wait-UiState -Ui $ui -State 'planned', 'nothing_built', 'problem')
        $seen[-1].state | Should -Not -Be 'problem'
        $seen[-1].signin.state | Should -Be 'in'
    }
    It 'D3: Enter in the window makes a new one-time address; the old cookie stops working; the page shows the run in progress' {
        (Start-UiAction -Ui $ui -Action 'plan').Status | Should -Be 202
        $old = $ui.Cookie
        $ui.Process.StandardInput.WriteLine('')
        $ui.Process.StandardInput.Flush()
        $second = Read-UiAddress -Ui $ui
        $second | Should -Not -Be $ui.Address
        (Send-Ui -Ui $ui -Path '/api/state' -Cookie $old).Status | Should -Be 403 -Because 'twin: with no second address the old cookie would still work'
        (Enter-Ui -Ui $ui -Address $second).Status | Should -Be 303
        $ui.Cookie | Should -Not -Be $old
        $now = Get-UiNow -Ui $ui
        if ($now.running) { $now.running.action | Should -Be 'plan' } else { $now.state | Should -Be 'planned' }
        @(Wait-UiState -Ui $ui -State 'planned', 'problem')[-1].state | Should -Be 'planned'
    }
}

Describe 'D4 and D8 (end-to-end over HTTP, a real ui.ps1 -Offline): the whole offline round' {
    BeforeAll {
        $script:ui = Start-TestUi -DelayMs 120
        $script:ui | Add-Member -NotePropertyName CookieName -NotePropertyValue ([string] $Data.security.cookie_name)
        $null = Enter-Ui -Ui $script:ui
    }
    AfterAll { Stop-TestUi -Ui $script:ui }
    It 'opens in practice mode: the banner, the title, one big sentence and one main button' {
        $s = Get-UiNow -Ui $ui
        $s.practice | Should -BeTrue
        $s.banner | Should -Be 'Practice mode: made-up data. Nothing here touches a tenant'
        $s.title | Should -Be 'PRACTICE MODE: Stamp'
        $s.state | Should -Be 'sign_in_first'
        $s.sentence | Should -Be 'Start by signing in.'
        $s.button.action | Should -Be 'signin'
        @($s.screens | ForEach-Object { $_.title }) | Should -Be @('Sign in', 'Plan', 'Build', 'Check', 'Your desktop', 'Remove')
        (Send-Ui -Ui $ui -Path '/').Text | Should -Match '<div id="banner" class="banner"'
    }
    It 'Build is not offered before a plan this page has shown' {
        $r = Start-UiAction -Ui $ui -Action 'apply'
        $r.Status | Should -Be 409
        $r.Json.message | Should -Be 'Make a plan and look at it first.'
    }
    It 'sign in: signed in, right tenant; the top line says who and where, the log does not' {
        (Start-UiAction -Ui $ui -Action 'signin').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'nothing_built', 'problem')[-1]
        $s.state | Should -Be 'nothing_built'
        $s.signin.text | Should -Be 'Signed in, to the right tenant.'
        $s.account.line | Should -Be 'Signed in as you@practice.example, Practice Company'
        (Send-Ui -Ui $ui -Path '/api/log' -NoRecord).Text | Should -Not -Match 'practice\.example|Practice Company'
        $s.button.action | Should -Be 'plan'
    }
    It 'plan: how many things, grouped in plain words, and the settings used' {
        (Start-UiAction -Ui $ui -Action 'plan').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'planned', 'problem')[-1]
        $s.state | Should -Be 'planned'
        $s.plan.made | Should -BeTrue
        $s.plan.total | Should -BeGreaterThan 10
        $s.plan.line | Should -Be "This plan will make $($s.plan.total) new things."
        @($s.plan.named).Count | Should -Be 0 -Because 'so many are shown by group'
        (@($s.plan.groups | ForEach-Object { [int] $_.count }) | Measure-Object -Sum).Sum | Should -Be $s.plan.total
        @($s.plan.groups | ForEach-Object { $_.label }) | Should -Be @('Desktop', 'Sign-in rules', 'Device rules')
        @($s.plan.settings | ForEach-Object { "$($_.label)=$($_.value)" }) | Should -Be @('Region=eastus', "Desktop size=$((Get-StampData 'avd').built.vm.size), the stamp's standard size", 'Profile=personal-research')
        @((Send-Ui -Ui $ui -Path '/api/log' -NoRecord).Json.lines | Where-Object { $_ -like '--- *' })[-1] | Should -Match '^--- Making the plan, [A-Z][a-z]{2} [A-Z][a-z]{2} \d+, \d+:\d\d:\d\d( [AP]M)? ---$'
        $script:total = [int] $s.plan.total
    }
    It 'saying no at the confirmation is not a problem: the page stays where it was, with one line' {
        (Start-UiAction -Ui $ui -Action 'apply').Status | Should -Be 202
        @(Wait-UiState -Ui $ui -State 'confirm', 'problem')[-1].state | Should -Be 'confirm'
        (Send-Ui -Ui $ui -Method POST -Path '/api/typed' -Body '{"line":""}' -Origin $ui.Origin).Status | Should -Be 200
        $s = @(Wait-UiState -Ui $ui -State 'planned', 'problem')[-1]
        $s.state | Should -Be 'planned'
        $s.note | Should -Be 'Nothing was confirmed, so nothing was done.'
        $s.problem | Should -BeNullOrEmpty
        $s.build | Should -BeNullOrEmpty -Because 'nothing was built, so the Build screen offers the plan again'
        $s.can_build | Should -BeTrue
    }
    It 'build: "Yes, build it" is a button for apply only; then the count from the plan''s list, the item it is on and its time, filling in to the end' {
        (Start-UiAction -Ui $ui -Action 'apply').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'confirm', 'problem')[-1]
        $s.state | Should -Be 'confirm'
        $s.confirm.name | Should -Be 'apply'
        $s.confirm.button | Should -Be 'Yes, build it'
        $s.confirm.words | Should -Be ''
        @($s.confirm.about) | Should -Be @('This builds what the plan lists, in the tenant you are signed in to.')   # one sentence, not the terminal's prompt too
        (Send-Ui -Ui $ui -Method POST -Path '/api/confirm' -Body '{}' -Origin $ui.Origin).Status | Should -Be 200
        $seen = @(Wait-UiState -Ui $ui -State 'built', 'ready', 'problem')
        $seen[-1].state | Should -Be 'built'
        $during = @($seen | Where-Object { $_.state -eq 'building' -and $null -ne $_.build })
        $during.Count | Should -BeGreaterThan 3
        foreach ($d in $during) { $d.build.count | Should -Match "^\d+ of $total done$"; $d.build.total | Should -Be $total }
        @($during | Where-Object { $_.build.done -gt 0 -and $_.build.done -lt $total }).Count | Should -BeGreaterThan 0 -Because 'the list fills in while it runs'
        @($during | Where-Object { $_.build.now -match '^Now: .+, for \d+ s$' }).Count | Should -BeGreaterThan 0 -Because 'the item it is on and how long it has been running'
        $done = @($during | ForEach-Object { [int] $_.build.done })
        ($done -join ',') | Should -Be (($done | Sort-Object) -join ',')
        $seen[-1].build.count | Should -Be "$total of $total done"
        $seen[-1].build.now | Should -Be "Finished: $total of $total done."
        @($seen[-1].build.items | Where-Object { $_.word -ne 'Done' }).Count | Should -Be 0
        ($seen[-1].build | ConvertTo-Json -Depth 6) | Should -Not -Match 'azurerm|module\.|msgraph'
        $seen[-1].sentence | Should -Be 'Your desktop is built.'
        $seen[-1].note | Should -Be 'The sign-in rules are in test mode: they block nothing yet.'
    }
    It 'check: the read-back as a checklist, OK or missing, and "Sign-in rules: test mode" from the read-back' {
        (Start-UiAction -Ui $ui -Action 'readback').Status | Should -Be 202
        $null = Wait-UiState -Ui $ui -State 'working'
        $s = @(Wait-UiState -Ui $ui -State 'built', 'ready', 'problem')[-1]
        $s.state | Should -Be 'built'
        $s.check.rows.Count | Should -BeGreaterThan 4
        @($s.check.rows | Where-Object { $_.word -ne 'OK' }).Count | Should -Be 0
        @($s.check.rows | ForEach-Object { $_.label }) | Should -Contain 'Sign-in rules'
        @($s.check.rows | Where-Object { $_.label -cmatch 'Microsoft\.|^[a-z-]+$' }).Count | Should -Be 0 -Because 'every kind has plain words'
        $s.check.mode_line | Should -Match '^Sign-in rules: test mode'
    }
    It 'your desktop: the card from stamp status, row by row, the device row saying whose device it is about; ready to connect' {
        (Start-UiAction -Ui $ui -Action 'status').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'ready', 'problem')[-1]
        $s.state | Should -Be 'ready'
        $s.sentence | Should -Be 'Your desktop is ready.'
        $s.button.action | Should -Be 'connect'
        $s.desktop.ready | Should -BeTrue
        $s.desktop.rows.Count | Should -Be @((Get-StampData 'connect').card.rows).Count
        @($s.desktop.rows | Where-Object { $_.id -eq 'policies' })[0].value | Should -Be 'on'   # stamp apply's last step put them on
        @($s.desktop.rows | Where-Object { $_.label -match 'about the desktop, not the PC in front of you' }).Count | Should -Be 1
        @($s.desktop.rows | Where-Object { $_.id -eq 'device_rules' })[0].tone | Should -Be 'unknown'   # the fake device holds no answer; the policies are assigned, so it is not 'not checked yet'
        $s.texts.desktop.device_rules_note | Should -Match '^Device rules are about the stamped desktop, not the PC in front of you\. If the desktop doesn''t meet them, Windows on it most often needs its updates'
    }
    It 'a plan that replaces the desktop: nothing has changed yet, the groups add up to the number, and the desktop has its own line' {
        Edit-UiFakeState -Ui $ui -Edit { param($s) $s.tf_replace = @('module.avd.azurerm_windows_virtual_machine.session_host') }
        (Start-UiAction -Ui $ui -Action 'plan').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'planned_change', 'problem')[-1]
        $s.state | Should -Be 'planned_change'
        $s.sentence | Should -Be 'The plan is ready. Nothing has changed yet.'
        $s.plan.desktop_lost | Should -BeTrue
        $s.plan.removals.Count | Should -Be 1
        $s.plan.line | Should -Be '' -Because 'nothing is made or changed besides'
        @($s.plan.groups).Count | Should -Be 0
        Edit-UiFakeState -Ui $ui -Edit { param($s) $s.tf_replace = @() }
        (Start-UiAction -Ui $ui -Action 'plan').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'ready', 'problem')[-1]
        $s.plan.line | Should -Be 'This plan changes nothing: everything is already built.'
        $s.build | Should -BeNullOrEmpty
    }
    It 'connect (<action>): says what it would open and opens nothing' -ForEach @(@{ action = 'connect'; calls = 1 }, @{ action = 'connect-web'; calls = 2 }) {
        (Start-UiAction -Ui $ui -Action $action).Status | Should -Be 202
        $null = Wait-UiState -Ui $ui -State 'working'
        $s = @(Wait-UiState -Ui $ui -State 'ready', 'problem')[-1]
        $s.state | Should -Be 'ready'
        $s.notice | Should -Be 'Practice mode: this would open the desktop now. Nothing was opened.'
        $f = Join-Path (Get-UiWorldRoot -Ui $ui) 'fake' 'fake-state.json'
        @((Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable -Depth 16).launcher_calls).Count | Should -Be $calls   # the fake launcher records the address and opens nothing
    }
    It 'stop: asks once with a button, says what it is doing, then the desktop is off and the button says Start and connect; that starts it and opens it' {
        Edit-UiFakeState -Ui $ui -Edit { param($s) $s.user_sessions = @('Disconnected'); $s.power_reads = 6; $s.host_reads = 6 }
        (Get-UiNow -Ui $ui).desktop.power.stop | Should -BeTrue
        (Start-UiAction -Ui $ui -Action 'stop').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'confirm', 'problem')[-1]
        "$($s.sentence) $($s.running.title)" | Should -Be 'Waiting for your answer. Nothing has changed yet. The question is below'
        $s.confirm.button | Should -Be 'Yes, turn it off'
        ($s.confirm.about -join ' ') | Should -Match '^Someone is signed in to the desktop, or left programs open on it\.'
        (Send-Ui -Ui $ui -Path '/api/confirm' -Method 'POST' -Body '{}' -Origin $ui.Origin).Status | Should -Be 200
        $all = @(Wait-UiState -Ui $ui -State 'off', 'problem')
        $all[-1].state | Should -Be 'off'
        @($all | ForEach-Object { if ($_.running) { $_.running.title } }) | Should -Contain 'Turning the desktop off. This takes a few minutes'
        $all[-1].notice | Should -Match '^The desktop was turned off\.'
        "$($all[-1].button.label) $($all[-1].desktop.power.stop)" | Should -Be 'Start and connect False'
        $all[-1].read_seconds | Should -Be 15
        $all[-1].checked | Should -Match '^Checked \d+ s ago$'
        @($all[-1].desktop.rows)[0].when | Should -Match '^read .*\d:\d\d:\d\d( [AP]M)?$'
        # A quiet read that finds the same desktop leaves the line; one that finds another desktop takes it away.
        $quiet = { $null = Start-UiAction -Ui $ui -Action 'status-timed'; $until = [datetime]::UtcNow.AddSeconds(60); $sawIt = $false; do { $n = Get-UiNow -Ui $ui; if ($n.checked -eq 'Checking now') { $sawIt = $true }; Start-Sleep -Milliseconds 50 } until (($sawIt -and $n.checked -ne 'Checking now') -or [datetime]::UtcNow -gt $until); $n }
        (& $quiet).notice | Should -Match '^The desktop was turned off\.'
        Edit-UiFakeState -Ui $ui -Edit { param($s) $s.vm.power_state = 'running' }
        (& $quiet).notice | Should -BeNullOrEmpty
        Edit-UiFakeState -Ui $ui -Edit { param($s) $s.vm.power_state = 'deallocated' }
        $null = & $quiet
        (Start-UiAction -Ui $ui -Action 'connect').Status | Should -Be 202
        $all = @(Wait-UiState -Ui $ui -State 'ready', 'problem')
        $all[-1].state | Should -Be 'ready'
        $titles = @($all | ForEach-Object { if ($_.running) { $_.running.title } })
        $titles | Should -Contain 'Starting the desktop. This takes a few minutes'
        $titles | Should -Contain 'The desktop is on. Waiting until it is ready for you'
        $all[-1].button.label | Should -Be 'Connect'
        Edit-UiFakeState -Ui $ui -Edit { param($s) $s.user_sessions = @() }
    }
    It 'sign out: signed out first, then one question about the running desktop; Leave it on leaves it on, and the words say that Windows App still remembers' {
        (Start-UiAction -Ui $ui -Action 'signout').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'confirm', 'problem')[-1]
        "$($s.running.title) | $($s.confirm.button) | $($s.confirm.no)" | Should -Be 'You are signed out. One question is left below | Stop it too | Leave it on'
        (Send-Ui -Ui $ui -Path '/api/typed' -Method 'POST' -Body '{"line":""}' -Origin $ui.Origin).Status | Should -Be 200
        $s = @(Wait-UiState -Ui $ui -State 'ready', 'problem')[-1]
        $s.state | Should -Be 'ready' -Because 'leaving it on is an answer, not a problem'
        $s.account.line | Should -Be 'Not signed in'
        $s.signin.text | Should -Be 'Stamp is signed out. You can still start, stop and connect. Windows App still remembers you: open it, click your picture at the top right, then Sign out.'
        $s.desktop.power.stop | Should -BeTrue
    }
    It 'connect works while nobody is signed in: it runs with the stamp''s own key and asks for no sign-in' {
        (Start-UiAction -Ui $ui -Action 'connect').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'ready', 'problem')[-1]
        $s.state | Should -Be 'ready'
        $s.account.line | Should -Be 'Not signed in' -Because 'opening the desktop proves nothing about this sign-in'
        (Start-UiAction -Ui $ui -Action 'signin').Status | Should -Be 202
        @(Wait-UiState -Ui $ui -State 'ready', 'problem')[-1].account.line | Should -Be 'Signed in as you@practice.example, Practice Company'
    }
    It 'sign out and Stop it too: one question, and the desktop is off' {
        (Start-UiAction -Ui $ui -Action 'signout').Status | Should -Be 202
        @(Wait-UiState -Ui $ui -State 'confirm', 'problem')[-1].confirm.name | Should -Be 'signout_desktop_on'
        (Send-Ui -Ui $ui -Path '/api/confirm' -Method 'POST' -Body '{}' -Origin $ui.Origin).Status | Should -Be 200
        $seen = @(Wait-UiState -Ui $ui -State 'off', 'problem')
        $seen[-1].state | Should -Be 'off'
        @($seen | Where-Object { $null -ne $_.confirm -and $_.confirm.name -ne 'signout_desktop_on' }).Count | Should -Be 0 -Because 'the stop does not ask a second time'
        (Start-UiAction -Ui $ui -Action 'connect').Status | Should -Be 202   # on again and signed in again, for what follows
        @(Wait-UiState -Ui $ui -State 'ready', 'problem')[-1].state | Should -Be 'ready'
        (Start-UiAction -Ui $ui -Action 'signin').Status | Should -Be 202
        @(Wait-UiState -Ui $ui -State 'ready', 'problem')[-1].signin.state | Should -Be 'in'
    }
    It 'Connect is greyed out with the reason while the desktop is not ready' {
        Edit-UiFakeState -Ui $ui -Edit { param($s) $s.session_host.status = 'Unavailable' }
        (Start-UiAction -Ui $ui -Action 'status').Status | Should -Be 202
        $null = Wait-UiState -Ui $ui -State 'working'
        $s = @(Wait-UiState -Ui $ui -State 'built', 'ready', 'problem')[-1]
        $s.state | Should -Be 'built'
        $s.desktop.ready | Should -BeFalse
        ($s.desktop.reasons -join ' ') | Should -Match 'Unavailable'
        (Start-UiAction -Ui $ui -Action 'connect').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'problem')[-1]
        "$($s.problem.name): $($s.problem.message)" | Should -Be 'connect-not-ready: The desktop is not ready to connect yet.'
        Edit-UiFakeState -Ui $ui -Edit { param($s) $s.session_host.status = 'Available' }
    }
    It 'remove, when Security Defaults was changed since the first build: the question itself says what happens to everybody' {
        $url = '/policies/identitySecurityDefaultsEnforcementPolicy'
        Edit-UiFakeState -Ui $ui -Edit { param($s) $s.singletons[$url].isEnabled = $false }
        try {
            (Start-UiAction -Ui $ui -Action 'undo').Status | Should -Be 202
            $s = @(Wait-UiState -Ui $ui -State 'confirm', 'problem')[-1]
            $s.confirm.name | Should -Be 'undo'
            @($s.confirm.about | Where-Object { $_ -match 'sets it back to on, for EVERYBODY in this tenant\. Everybody then has to set up MFA' }).Count | Should -Be 1
            (Send-Ui -Ui $ui -Method POST -Path '/api/typed' -Body '{"line":"no"}' -Origin $ui.Origin).Status | Should -Be 200
            $null = Wait-UiState -Ui $ui -State 'ready', 'built', 'off', 'problem'
        } finally { Edit-UiFakeState -Ui $ui -Edit { param($s) $s.singletons[$url].isEnabled = $true } }
    }
    It 'remove: what goes and what stays, then the typed words; twin: a button cannot send the undo phrase; then verify-clean by itself' {
        $before = Get-UiNow -Ui $ui
        $before.remove.about | Should -Be ([string] (Get-StampData 'confirmations').prompts.undo)
        (Start-UiAction -Ui $ui -Action 'undo').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'confirm', 'problem')[-1]
        $s.confirm.name | Should -Be 'undo'
        $s.confirm.button | Should -BeNullOrEmpty
        $s.confirm.words | Should -Be 'undo this stamp'
        ($s.confirm.about -join ' ') | Should -Not -Match 'EVERYBODY' -Because 'nothing changes for the other people'
        $button = Send-Ui -Ui $ui -Method POST -Path '/api/confirm' -Body '{}' -Origin $ui.Origin
        $button.Status | Should -Be 403
        $button.Json.name | Should -Be 'must-be-typed'
        (Get-UiNow -Ui $ui).state | Should -Be 'confirm' -Because 'nothing was sent to the verb'
        (Send-Ui -Ui $ui -Method POST -Path '/api/typed' -Body '{"line":"undo this stamp","more":1}' -Origin $ui.Origin).Status | Should -Be 400
        (Send-Ui -Ui $ui -Method POST -Path '/api/typed' -Body '{"line":"undo this stamp"}' -Origin $ui.Origin).Status | Should -Be 200
        $seen = @(Wait-UiState -Ui $ui -State 'removed', 'problem' -Seconds 180)
        $seen[-1].state | Should -Be 'removed'
        @($seen | Where-Object { $_.running -and $_.running.action -eq 'verify-clean' }).Count | Should -BeGreaterThan 0 -Because 'verify-clean starts by itself after undo'
        $seen[-1].remove.verify.ok | Should -BeTrue
        $seen[-1].remove.verify.text | Should -Be 'Checked: everything the stamp built is gone.'
        $seen[-1].build.kind | Should -Be 'remove'
        $seen[-1].build.now | Should -Match '^Removed \d+ things\.$'
        $seen[-1].built | Should -BeFalse
    }
    It 'a known refusal shows its plain message and what to do next, from data by its name' {
        (Start-UiAction -Ui $ui -Action 'plan').Status | Should -Be 202
        $s = @(Wait-UiState -Ui $ui -State 'problem', 'planned')[-1]
        $s.state | Should -Be 'problem'
        $s.problem.name | Should -Be 'vm-name-device-exists'
        $s.problem.known | Should -BeTrue
        $s.problem.message | Should -Be ([string] $Data.refusals.known.'vm-name-device-exists'.message)
        $s.problem.next | Should -Be ([string] $Data.refusals.known.'vm-name-device-exists'.next)
        $s.button.action | Should -Be 'plan'
    }
    It 'twin: tenant-mismatch never shows the stamp''s sentence: the page has no domain and no id, while the log (the one exception) has both' {
        $root = Get-UiWorldRoot -Ui $ui
        Edit-UiFakeState -Ui $ui -Edit { param($s) $null = Remove-FakeDevicesNamed -State $s -Name ([string] (Get-StampData 'avd').session_host.vm_name) }
        (Start-UiAction -Ui $ui -Action 'plan').Status | Should -Be 202
        @(Wait-UiState -Ui $ui -State 'planned', 'problem')[-1].state | Should -Be 'planned'
        $valuesFile = Join-Path $root 'values.json'
        $saved = Get-Content -LiteralPath $valuesFile -Raw
        try {
            $v = $saved | ConvertFrom-Json -AsHashtable; $v['tenant_id'] = '99999999-2222-3333-4444-555555555555'; $v | ConvertTo-Json | Set-Content -LiteralPath $valuesFile -Encoding utf8
            (Start-UiAction -Ui $ui -Action 'apply').Status | Should -Be 202
            $s = @(Wait-UiState -Ui $ui -State 'problem', 'confirm')[-1]
            $s.state | Should -Be 'problem'
            $s.problem.name | Should -BeIn @('tenant-mismatch', 'wrong-tenant')
            $s.signin.text | Should -Be 'Signed in, but to the wrong tenant or subscription.'
            ($s | ConvertTo-Json -Depth 12) | Should -Not -Match 'onmicrosoft|11111111-2222|99999999-2222|refused:'
            $log = (Send-Ui -Ui $ui -Path '/api/log' -NoRecord).Text
            $log | Should -Match '99999999-2222-3333-4444-555555555555' -Because 'the stamp''s own sentence, with the ids, is in the log and only there'
        } finally { [System.IO.File]::WriteAllText($valuesFile, $saved) }
    }
    It 'a refusal data does not know shows the fixed sentence, its name and "see the log"' {
        $valuesFile = Join-Path (Get-UiWorldRoot -Ui $ui) 'values.json'
        $saved = Get-Content -LiteralPath $valuesFile -Raw
        try {
            $v = $saved | ConvertFrom-Json -AsHashtable; $v['mode'] = 'NOT-A-MODE'; $v | ConvertTo-Json | Set-Content -LiteralPath $valuesFile -Encoding utf8
            (Start-UiAction -Ui $ui -Action 'plan').Status | Should -Be 202
            $null = Wait-UiState -Ui $ui -State 'working', 'problem'
            $s = @(Wait-UiState -Ui $ui -State 'problem', 'planned')[-1]
            $s.state | Should -Be 'problem'
            $s.problem.known | Should -BeFalse
            $s.problem.name | Should -Be 'mode-not-allowed'
            $s.problem.message | Should -Be 'The stamp refused to go on.'
            $s.texts.see_log | Should -Be 'See the log.'
            ($s | ConvertTo-Json -Depth 12) | Should -Not -Match 'NOT-A-MODE'
        } finally { [System.IO.File]::WriteAllText($valuesFile, $saved) }
    }
    It 'R4: a scan of every answer of the round finds none of the fake tenant''s ids, domain or user names; the log is the one exception' {
        $ui.Bodies.Count | Should -BeGreaterThan 100
        $all = $ui.Bodies -join "`n"
        foreach ($p in $Private) { $all | Should -Not -Match ([regex]::Escape($p)) -Because "no answer may hold '$p'" }
        $all | Should -Not -Match '[\\/]tmp[\\/]|stamp-practice-|AppData' -Because 'no path leaves either'
        $log = (Send-Ui -Ui $ui -Path '/api/log' -NoRecord).Text
        $log | Should -Match 'example\.onmicrosoft\.com' -Because 'the scan can find it: the log holds the fake tenant''s domain'
    }
}

Describe 'the page in a real browser' {
    BeforeAll {
        $script:ui = Start-TestUi -DelayMs 20
        $script:ui | Add-Member -NotePropertyName CookieName -NotePropertyValue ([string] $Data.security.cookie_name)
        $script:web = Start-TestBrowser -Ui $ui
        function Invoke-Here { param([string] $Js) Invoke-Page -Browser $web -Js $Js }
        function Wait-Here { param([string] $Js, [int] $Seconds = 60) Wait-Page -Browser $web -Js $Js -Seconds $Seconds }
        $script:Sentence = "document.getElementById('sentence').textContent"
        $script:Press = { param([string] $Label) Wait-Here "Array.from(document.querySelectorAll('button')).some(b => b.textContent.trim() === '$Label' && b.getAttribute('aria-disabled') !== 'true')"; $null = Invoke-Here "Array.from(document.querySelectorAll('button')).filter(b => b.textContent.trim() === '$Label' && b.getAttribute('aria-disabled') !== 'true')[0].click()" }
    }
    AfterAll { Stop-TestBrowser -Browser $script:web; Stop-TestUi -Ui $script:ui }
    BeforeEach { if ($null -eq $web) { Set-ItResult -Skipped -Because 'this PC has no browser the test knows' } }
    It 'on the first screen, before anything is pressed: who is signed in' {
        Wait-Here "document.getElementById('account').textContent === 'Signed in as you@practice.example, Practice Company'"
    }
    It 'the log: nothing new, nothing touched; the end is followed; a person who scrolled up stays there, and a marked text stays marked' {
        & $Press 'Make a plan'
        Wait-Here "$Sentence.startsWith('The plan is ready')"
        $null = Invoke-Here "Array.from(document.querySelectorAll('nav button'))[1].click(); document.getElementById('log').open = true"
        Wait-Here "document.getElementById('logtext').textContent.includes('Making the plan')"
        $box = "document.getElementById('logtext')"
        $gap = "$box.scrollHeight - $box.scrollTop - $box.clientHeight"
        Invoke-Here "$box.scrollHeight - $box.clientHeight" | Should -BeGreaterThan 100 -Because 'the box is longer than what it shows, or this test proves nothing'
        Invoke-Here $gap | Should -BeLessThan 12
        Invoke-Here "new Promise(done => { let n = 0; const o = new MutationObserver(m => { n += m.length; }); o.observe($box, { childList: true, characterData: true, subtree: true }); setTimeout(() => { o.disconnect(); done(n); }, 3500); })" | Should -Be 0 -Because 'three draws came and nothing was new'
        $before = [int] (Invoke-Here "$box.textContent.length")
        & $Press 'Make a new plan'
        Wait-Here "$box.textContent.length > $before && $Sentence.startsWith('The plan is ready')"
        Start-Sleep -Milliseconds 1500
        Invoke-Here $gap | Should -BeLessThan 12 -Because 'the box was at the end, so it follows'
        $null = Invoke-Here "$box.scrollTop = 40; const r = document.createRange(); r.setStart($box.firstChild, 0); r.setEnd($box.firstChild, 9); getSelection().removeAllRanges(); getSelection().addRange(r);"
        $marked = Invoke-Here 'getSelection().toString()'
        $before = [int] (Invoke-Here "$box.textContent.length")
        $null = Invoke-Here "fetch('/api/run', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ action: 'plan' }) })"
        Wait-Here "$box.textContent.length > $before && $Sentence.startsWith('The plan is ready')"
        Invoke-Here "$box.scrollTop" | Should -Be 40
        Invoke-Here 'getSelection().toString()' | Should -Be $marked
    }
    It 'Copy says that it copied' {
        & $Press 'Copy'
        Wait-Here "document.getElementById('logcopy').textContent === 'Copied'" -Seconds 2
        Wait-Here "document.getElementById('logcopy').textContent === 'Copy'" -Seconds 10
    }
    It 'a question comes up at the button that asked it, in view, with the focus on its answer, and that button looks pressed' {
        $null = Invoke-Here "document.getElementById('log').open = false"
        $null = Invoke-Here "Array.from(document.querySelectorAll('nav button'))[2].click()"
        & $Press 'Build it'
        Wait-Here "$Sentence === 'Waiting for your answer.'"
        & $Press 'Yes, build it'
        Wait-Here "$Sentence.startsWith('Your desktop is')" -Seconds 120
        $null = Invoke-Here "Array.from(document.querySelectorAll('nav button'))[4].click()"
        Wait-Here "document.querySelector('[data-action=stop]') && document.querySelector('[data-action=stop]').getAttribute('aria-disabled') !== 'true'"
        Wait-Here "/^Checked \d+ s ago$/.test(document.getElementById('checked').textContent)"
        $null = Invoke-Here "document.body.style.paddingBottom = '1500px'; window.scrollTo(0, 1200); document.querySelector('[data-action=stop]').click()"
        Wait-Here "$Sentence === 'Waiting for your answer.' && !document.getElementById('confirm').hidden"
        $c = "document.getElementById('confirm')"
        Invoke-Here "$c.contains(document.activeElement) && document.activeElement.textContent" | Should -Be 'Yes, turn it off'
        Invoke-Here "$c.getBoundingClientRect().top >= 0 && $c.getBoundingClientRect().bottom <= innerHeight" | Should -BeTrue
        Invoke-Here "$c.previousElementSibling.querySelector('.pressed').textContent" | Should -Be 'Stop'
        & $Press 'Not now'
        Wait-Here "$c.hidden"
    }
    It 'back at the window the status is read at once; twin: not twice within five seconds' {
        Wait-Here "$Sentence.startsWith('Your desktop is')"
        $null = Invoke-Here "window.asked = []; const old = window.fetch; window.fetch = (a, b) => { if (b && b.body) { asked.push(b.body); } return old(a, b); }"
        # A timed read of its own may have gone out just before, so it tries until the five seconds are over; two events each time.
        Wait-Here "(window.dispatchEvent(new Event('focus')), window.dispatchEvent(new Event('focus')), asked.filter(a => a.includes('status-front')).length > 0)" -Seconds 30
        Invoke-Here "asked.filter(a => a.includes('status-front')).join()" | Should -Be '{"action":"status-front"}'
    }
}
