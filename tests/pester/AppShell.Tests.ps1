# The Windows app (app/, data/ui.json shell): one window around the page of ui.ps1 -App.
# Kinds: static (the code and the data, on every system) and, on Windows only, the REAL program: it is published here,
# self-contained, with warnings as errors, and started as a person would start it, in practice mode (ui.ps1 -App -Offline)
# or around a stand-in server that speaks the server's lines and serves a page of the test's own. The window, its buttons
# and the page inside are driven through Windows' UI Automation. The twin is the same program built with StampTwin=true
# (app/Twin.cs): without the lines under test. No tenant, no sign-in, and nothing here reaches the network but the build's
# package restore. Pictures (practice mode and stand-in pages only) go to a folder outside the repo.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Data = Get-StampData 'ui'
    $script:AppDir = Join-Path $RepoRoot 'app'
    $script:Sources = @(Get-ChildItem -LiteralPath $AppDir -Filter '*.cs' -File)

    function Get-AppCode {
        # The C# code without its comment lines, one string for each file.
        param([string] $Dir = $AppDir)
        foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Filter '*.cs' -File)) {
            [pscustomobject]@{ Name = $f.Name; Text = ((Get-Content -LiteralPath $f.FullName | Where-Object { $_ -notmatch '^\s*//' }) -join "`n") }
        }
    }
    function Get-AppSentences {
        # R6: text in the C# code that reads like a sentence (two words in a row inside a string). The log's own words
        # (Log.Write lines) and attributes are not shown to anybody and do not count.
        param([string] $Dir = $AppDir)
        foreach ($file in @(Get-AppCode -Dir $Dir)) {
            foreach ($line in ($file.Text -split "`n")) {
                if ($line -match 'Log\.Write\(' -or $line -match '^\s*\[') { continue }
                foreach ($m in [regex]::Matches($line, '"(?:[^"\\]|\\.)*"')) { if ($m.Value -match '[A-Za-z]{2,} [a-z]{2,}') { "$($file.Name): $($m.Value)" } }
            }
        }
    }
    function Get-AppWordPaths {
        # Every place the code asks data/ui.json for a word: the keys, in order.
        param([string] $Dir = $AppDir)
        foreach ($file in @(Get-AppCode -Dir $Dir)) {
            foreach ($m in [regex]::Matches($file.Text, 'words\.(?:Text|Numbers)\((?<a>(?:"[a-z_]+"(?:, )?)+)\)|words\.Number\(\d+, (?<a>(?:"[a-z_]+"(?:, )?)+)\)')) {
                , @([regex]::Matches($m.Groups['a'].Value, '"([a-z_]+)"') | ForEach-Object { $_.Groups[1].Value })
            }
        }
    }
    function Test-UiWord {
        param($Root, [string[]] $Path)
        $at = $Root
        foreach ($k in $Path) { if ($at -isnot [System.Collections.IDictionary] -or -not $at.ContainsKey($k)) { return $false }; $at = $at[$k] }
        return ($null -ne $at -and "$at".Length -gt 0)
    }
    function Get-PersonReads {
        # B7: every place under a folder's stamp.ps1 and lib/ (the verbs; lib/ui is the page's server, not a verb) that reads
        # an answer from a person, outside the one function that may (Read-TypedLine in lib/Confirm.ps1), and every call of
        # that function from anywhere but Confirm-TypedPhrase, which writes the phrase's name for the page first.
        param([string] $Root)
        $files = @(Get-ChildItem -LiteralPath (Join-Path $Root 'lib') -Recurse -File -Filter '*.ps1' | Where-Object { $_.Directory.Name -cne 'ui' }) + @(Get-Item -LiteralPath (Join-Path $Root 'stamp.ps1'))
        foreach ($f in $files) {
            $tokens = $null; $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref] $tokens, [ref] $errors)
            foreach ($n in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -or $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true))) {
                $own = ''
                for ($up = $n.Parent; $null -ne $up; $up = $up.Parent) { if ($up -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $own = [string] $up.Name; break } }
                if ($n -is [System.Management.Automation.Language.CommandAst]) {
                    $name = [string] $n.GetCommandName()
                    if ($name -in 'Read-Host', 'Get-Credential' -and $own -cne 'Read-TypedLine') { "$($f.Name): $name in '$own'" }
                    if ($name -ceq 'Read-TypedLine' -and $own -cne 'Confirm-TypedPhrase') { "$($f.Name): Read-TypedLine called from '$own'" }
                } else {
                    $member = [string] $n.Member.Extent.Text
                    if ($member -in 'ReadLine', 'ReadKey', 'Prompt', 'PromptForChoice', 'PromptForCredential', 'ReadLineAsSecureString' -and $own -cne 'Read-TypedLine' -and [string] $n.Expression.Extent.Text -match 'Console|Host') { "$($f.Name): $member in '$own'" }
                }
            }
        }
    }

    # ---- from here on: the real program, on Windows ------------------------------------------------------------------
    $script:Pictures = $(if ($env:STAMP_PICTURES) { $env:STAMP_PICTURES } elseif ($env:RUNNER_TEMP) { Join-Path $env:RUNNER_TEMP 'stamp-pictures' } else { Join-Path ([System.IO.Path]::GetTempPath()) 'stamp-pictures' })
    $script:Apps = [System.Collections.Generic.List[object]]::new()
    $script:Built = @{}

    function Publish-App {
        # dotnet publish, self-contained, warnings as errors, into a folder of the test's own; nothing is written into app/.
        param([ValidateSet('real', 'twin')][string] $Kind)
        if ($Built.ContainsKey($Kind)) { return $Built[$Kind] }
        $out = Join-Path $TestDrive "app-$Kind"
        $arguments = @('publish', (Join-Path $AppDir 'Stamp.csproj'), '-c', 'Release', '--artifacts-path', (Join-Path $TestDrive "art-$Kind"), '-o', $out, '-warnaserror', '-nodeReuse:false', '-p:UseSharedCompilation=false', '--nologo')
        if ($Kind -ceq 'twin') { $arguments += '-p:StampTwin=true' }
        Push-Location -LiteralPath $AppDir   # app/global.json names the SDK
        try { $text = (& dotnet @arguments 2>&1 | Out-String); $code = $LASTEXITCODE } finally { Pop-Location }
        if ($code -ne 0) { throw "dotnet publish ($Kind) ended with $code`n$text" }
        $null = New-Item -ItemType Junction -Path (Join-Path $out 'pwsh') -Target $PSHOME
        $Built[$Kind] = $out
        return $out
    }
    function Set-AppStamp {
        # Which stamp the program finds beside itself: this checkout, or a folder with a stand-in server.
        param([string] $Kind, [string] $Target = $RepoRoot)
        $link = Join-Path (Publish-App -Kind $Kind) 'stamp'
        if (Test-Path -LiteralPath $link) { (Get-Item -LiteralPath $link).Delete() }
        $null = New-Item -ItemType Junction -Path $link -Target $Target
    }
    function Start-App {
        param([ValidateSet('real', 'twin')][string] $Kind = 'real', [string] $DataDir, [int] $DelayMs = 40, [string] $Stamp = $RepoRoot, [switch] $Again)
        if (-not $Again) { Set-AppStamp -Kind $Kind -Target $Stamp }
        if (-not $DataDir) { $DataDir = Join-Path $TestDrive ('data-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
        $temp = Join-Path $DataDir 'temp'; $azure = Join-Path $DataDir 'no-azure'
        foreach ($d in $DataDir, $temp, $azure) { $null = New-Item -ItemType Directory -Path $d -Force }
        $si = [System.Diagnostics.ProcessStartInfo]::new((Join-Path (Publish-App -Kind $Kind) 'Stamp.exe'))
        $si.UseShellExecute = $false
        $si.Environment['STAMP_APP_DATA'] = $DataDir
        $si.Environment['TEMP'] = $temp; $si.Environment['TMP'] = $temp
        $si.Environment['AZURE_CONFIG_DIR'] = $azure   # an empty folder: nothing here can find a sign-in
        $si.Environment['STAMP_FAKE_EVENT_DELAY_MS'] = [string] $DelayMs
        foreach ($k in 'STAMP_FAKE_CLIENTS', 'STAMP_FAKE_STATE_DIR') { $null = $si.Environment.Remove($k) }
        $p = [System.Diagnostics.Process]::Start($si)
        $app = [pscustomobject]@{ Process = $p; Id = $p.Id; DataDir = $DataDir; Temp = $temp; Log = (Join-Path $DataDir 'app.log'); Kind = $Kind }
        if (-not $Again) { $Apps.Add($app) }
        return $app
    }
    function Get-AppLog { param($App) if (Test-Path -LiteralPath $App.Log) { return @(Get-Content -LiteralPath $App.Log | ForEach-Object { ($_ -split ' ', 2)[1] }) }; return @() }
    function Get-AppLogCount { param($App, [string] $Pattern) return @(Get-AppLog -App $App | Where-Object { $_ -match $Pattern }).Count }
    function Wait-AppLog {
        # Waits until the log holds Count lines like Pattern; returns the last of them. Throws with the whole log otherwise.
        param($App, [string] $Pattern, [int] $Count = 1, [int] $Seconds = 120)
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        while ([datetime]::UtcNow -lt $until) {
            $hits = @(Get-AppLog -App $App | Where-Object { $_ -match $Pattern })
            if ($hits.Count -ge $Count) { return $hits[-1] }
            Start-Sleep -Milliseconds 200
        }
        throw "the app's log has no $Count line(s) like '$Pattern'. Log: $((Get-AppLog -App $App) -join ' | ')"
    }
    function Get-ServerId { param($App) $line = Wait-AppLog -App $App -Pattern '^server started pid=\d+'; return [int] ([regex]::Match($line, 'pid=(\d+)').Groups[1].Value) }
    function Test-Alive { param([int] $Id) $x = Get-Process -Id $Id -ErrorAction SilentlyContinue; return ($null -ne $x -and -not $x.HasExited) }
    function Wait-Gone {
        param([int] $Id, [int] $Seconds = 120)
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        while ([datetime]::UtcNow -lt $until) { if (-not (Test-Alive -Id $Id)) { return $true }; Start-Sleep -Milliseconds 200 }
        return $false
    }
    function Get-ChildIds { param([int] $Id) return @(Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $Id" | ForEach-Object { [int] $_.ProcessId }) }
    function Stop-Apps {
        foreach ($a in @($Apps.ToArray())) {
            $ids = @($a.Id) + @(Get-AppLog -App $a | ForEach-Object { if ($_ -match '^server started pid=(\d+)') { [int] $Matches[1] } })
            foreach ($id in $ids) { try { $p = Get-Process -Id $id -ErrorAction SilentlyContinue; if ($null -ne $p) { $p.Kill($true); $null = $p.WaitForExit(15000) } } catch { Write-Debug 'already ended' } }
        }
        $Apps.Clear()
    }

    # Windows' UI Automation: what a screen reader sees is what the tests see and press.
    function Get-AppWindow {
        param($App, [int] $Seconds = 60, [switch] $Optional)
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        do {
            $all = [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ProcessIdProperty, [int] $App.Id))
            foreach ($w in @($all)) { if ([string] $w.Current.AutomationId -ceq 'stamp') { return $w } }
            if ($Optional) { return $null }
            Start-Sleep -Milliseconds 300
        } while ([datetime]::UtcNow -lt $until)
        throw "the app shows no window. Log: $((Get-AppLog -App $App) -join ' | ')"
    }
    function Find-AppElement {
        # The first element with this name or this id in any window of the app (its own, a question's, a menu's, the file
        # dialog's). -Optional: $null when it is not there now.
        param($App, [string] $Name, [string] $Id, [int] $Seconds = 60, [switch] $Optional, [switch] $Soft, [switch] $Menu)
        $condition = $(if ($Id) { [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id) } else { [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, $Name) })
        # -Menu: an entry of the window's menu. The top entry has the window's own name, so the kind is asked for too.
        if ($Menu) { $condition = [System.Windows.Automation.AndCondition]::new($condition, [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::MenuItem)) }
        $mine = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ProcessIdProperty, [int] $App.Id)
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        do {
            try {
                foreach ($w in @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $mine))) {
                    $e = $w.FindFirst([System.Windows.Automation.TreeScope]::Subtree, $condition)
                    if ($null -ne $e) { return $e }
                }
            } catch [System.Windows.Automation.ElementNotAvailableException] { Write-Debug 'the window changed while it was read' }
            if ($Optional) { return $null }
            Start-Sleep -Milliseconds 300
        } while ([datetime]::UtcNow -lt $until)
        if ($Soft) { return $null }
        throw "nothing named '$Name$Id' in the app's windows. Log: $((Get-AppLog -App $App) -join ' | ')"
    }
    function Push-AppElement {
        # Presses it as a screen reader would. The page draws itself again at any time, so an element that has just gone is looked for again.
        param($App, [string] $Name, [string] $Id, [int] $Seconds = 60, [switch] $Menu)
        $last = $null
        foreach ($try in 1..5) {
            $e = Find-AppElement -App $App -Name $Name -Id $Id -Seconds $Seconds -Menu:$Menu
            try {
                $pattern = $null
                if ($e.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref] $pattern)) { $pattern.Invoke(); return }
                if ($e.TryGetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern, [ref] $pattern)) { $pattern.Expand(); return }
                $last = 'it has no way to be pressed'
            } catch [System.Windows.Automation.ElementNotAvailableException], [System.InvalidOperationException] { $last = $_.Exception.GetType().Name }
            Start-Sleep -Milliseconds 400
        }
        throw "'$Name$Id' can't be pressed: $last"
    }
    function Wait-PageSentence {
        # The page's big sentence (the element with the id 'sentence') is one of these.
        param($App, [string[]] $Text, [int] $Seconds = 180)
        $until = [datetime]::UtcNow.AddSeconds($Seconds); $seen = ''
        while ([datetime]::UtcNow -lt $until) {
            $e = Find-AppElement -App $App -Id 'sentence' -Optional
            if ($null -ne $e) { try { $seen = [string] $e.Current.Name } catch { $seen = '' }; if ($seen -in $Text) { return $seen } }
            Start-Sleep -Milliseconds 300
        }
        throw "the page never said one of: $($Text -join ' / '). It says '$seen'. Log: $((Get-AppLog -App $App) -join ' | ')"
    }
    function Step-PageToBuild {
        # Practice mode, from the first page to a build that runs: sign in, plan, look at the plan, build, say yes.
        param($App)
        $s = $Data.states
        $null = Wait-PageSentence -App $App -Text ([string] $s.sign_in_first.sentence)
        Push-AppElement -App $App -Id 'main'
        $null = Wait-PageSentence -App $App -Text ([string] $s.nothing_built.sentence)
        Push-AppElement -App $App -Id 'main'
        $null = Wait-PageSentence -App $App -Text ([string] $s.planned.sentence), ([string] $s.planned_change.sentence)
        Push-AppElement -App $App -Id 'main'
        # Build is offered once the server knows that this window has shown the plan; until then the button does nothing.
        $until = [datetime]::UtcNow.AddSeconds(120); $yes = $null
        while ($null -eq $yes -and [datetime]::UtcNow -lt $until) {
            Push-AppElement -App $App -Name ([string] $Data.build.button)
            $yes = Find-AppElement -App $App -Name ([string] $Data.confirm.buttons.apply) -Seconds 5 -Soft
        }
        Push-AppElement -App $App -Name ([string] $Data.confirm.buttons.apply)
        $null = Wait-PageSentence -App $App -Text ([string] $s.building.sentence)
    }
    function Save-AppPicture {
        # A picture of the app's window as the screen shows it. Practice mode and stand-in pages only; never into the repo.
        param($App, [string] $Name)
        $null = New-Item -ItemType Directory -Path $Pictures -Force
        $w = Get-AppWindow -App $App
        $r = $w.Current.BoundingRectangle
        $bitmap = [System.Drawing.Bitmap]::new([int] $r.Width, [int] $r.Height)
        $g = [System.Drawing.Graphics]::FromImage($bitmap)
        try { $g.CopyFromScreen([int] $r.X, [int] $r.Y, 0, 0, $bitmap.Size); $bitmap.Save((Join-Path $Pictures "$Name.png"), [System.Drawing.Imaging.ImageFormat]::Png) } finally { $g.Dispose(); $bitmap.Dispose() }
    }
    function Get-AppHandle { param($App) return [IntPtr] [int] (Get-AppWindow -App $App).Current.NativeWindowHandle }
    function Close-AppWindow { param($App) $null = [StampTest.Win]::PostMessage((Get-AppHandle -App $App), 0x0112, [IntPtr] 0xF060, [IntPtr]::Zero) }   # WM_SYSCOMMAND with SC_CLOSE: what the window's own X sends
    function Send-AppMessage {
        # A message Windows itself would send (0x0011: may the session end? 0x0016: it ends, or it does not). Returns the window's answer.
        param($App, [int] $Message, [int] $W = 0)
        $answer = [IntPtr]::Zero
        $sent = [StampTest.Win]::SendMessageTimeout((Get-AppHandle -App $App), [uint32] $Message, [IntPtr] $W, [IntPtr]::Zero, 0, 20000, [ref] $answer)
        if ($sent -eq [IntPtr]::Zero) { throw 'the window did not answer the message' }
        return [int] $answer
    }
    function New-StandIn {
        # A folder that looks like a stamp to the app: this checkout's data/ui.json and icon, and a server of the test's own
        # that speaks the lines of ui.ps1 -App. What it does is in standin.json; what happened is in the folder 'out'.
        param([string] $Name, [hashtable] $Config = @{})
        $dir = Join-Path $TestDrive "standin-$Name"; $out = Join-Path $dir 'out'
        foreach ($d in (Join-Path $dir 'data'), (Join-Path $dir 'ui'), $out) { $null = New-Item -ItemType Directory -Path $d -Force }
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'data' 'ui.json') -Destination (Join-Path $dir 'data' 'ui.json')
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'ui' 'icon.png') -Destination (Join-Path $dir 'ui' 'icon.png')
        $all = @{ out = $out; page = 'plain'; refuse_first = 0; exit_after_ms = 0 }
        foreach ($k in @($Config.Keys)) { $all[$k] = $Config[$k] }
        $all | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $dir 'standin.json')
        Set-Content -LiteralPath (Join-Path $dir 'ui.ps1') -Value $StandInServer
        Set-Content -LiteralPath (Join-Path $dir 'window.ps1') -Value $StandInWindow
        return [pscustomobject]@{ Dir = $dir; Out = $out; Did = (Join-Path $out 'did.txt') }
    }
    function Get-StandInDid { param($StandIn) if (Test-Path -LiteralPath $StandIn.Did) { return @(Get-Content -LiteralPath $StandIn.Did) }; return @() }
    function Wait-StandInDid {
        param($StandIn, [string] $Pattern, [int] $Seconds = 90)
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        while ([datetime]::UtcNow -lt $until) { $hit = @(Get-StandInDid -StandIn $StandIn | Where-Object { $_ -match $Pattern }); if ($hit.Count -gt 0) { return $hit[-1] }; Start-Sleep -Milliseconds 200 }
        throw "the stand-in never noted '$Pattern'. It noted: $((Get-StandInDid -StandIn $StandIn) -join ' | ')"
    }

    # The stand-in server: the lines of ui.ps1 -App (an address alone on a line; an empty line asks for a new one; 'close'
    # ends it), one page, and a second port that notes every request that should never arrive.
    $script:StandInServer = @'
param([switch] $App, [string] $Values, [switch] $Offline)
$cfg = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'standin.json') -Raw | ConvertFrom-Json
$out = [string] $cfg.out
function Say([string] $t) { [Console]::Out.WriteLine($t); [Console]::Out.Flush() }
function Note([string] $t) { [System.IO.File]::AppendAllText((Join-Path $out 'did.txt'), "$t`n") }
Note ("start:" + $(if ($Offline) { 'practice' } elseif ($Values) { 'values' } else { 'none' }))
$starts = @(Get-Content -LiteralPath (Join-Path $out 'did.txt') | Where-Object { $_ -like 'start:*' }).Count
if ($starts -le [int] $cfg.refuse_first) { Say 'refused {"name":"ui-already-running"}'; exit 2 }
function Get-FreePort { $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); return $p }
$port = Get-FreePort; $other = Get-FreePort
$listener = [System.Net.HttpListener]::new(); $listener.Prefixes.Add("http://127.0.0.1:$port/"); $listener.Prefixes.Add("http://127.0.0.1:$other/"); $listener.Start()
Say 'a line for people: example.invalid'
Say "http://127.0.0.1:$port/?t=one"
$hostile = @"
<!doctype html><html><head><meta charset="utf-8"><title>stand-in</title></head><body><h1 id="sentence">stand-in page</h1><script>
(async function () {
  var did = function (w) { return fetch('/did?what=' + encodeURIComponent(w)).catch(function () {}); };
  var wait = function (ms) { return new Promise(function (r) { setTimeout(r, ms); }); };
  var w = null; try { w = window.open('/?popup=1'); } catch (e) { w = null; }
  await did('open:' + (w ? 'opened' : 'none'));
  var ask = async function (name, make) {
    var answer = 'refused';
    try { answer = await Promise.race([make().then(function () { return 'granted'; }, function () { return 'refused'; }), wait(5000).then(function () { return 'unanswered'; })]); } catch (e) { answer = 'refused'; }
    await did(name + ':' + answer);
  };
  await ask('geo', function () { return new Promise(function (ok, no) { navigator.geolocation.getCurrentPosition(ok, no); }); });
  await ask('media', function () { return navigator.mediaDevices.getUserMedia({ video: true, audio: true }); });
  await ask('clip', function () { return navigator.clipboard.readText(); });
  var a = document.createElement('a'); a.href = '/file.bin'; a.download = 'file.bin'; document.body.appendChild(a); a.click();
  await wait(1500);
  var f = document.createElement('iframe'); f.src = 'http://127.0.0.1:$other/frame'; document.body.appendChild(f);
  await wait(1500);
  await did('before-navigation');
  location.href = 'http://127.0.0.1:$other/away';
  await wait(2500);
  await did('still-here');
})();
</script></body></html>
"@
$plain = '<!doctype html><html><head><meta charset="utf-8"><title>stand-in</title></head><body><h1 id="sentence">stand-in page</h1></body></html>'
$stdin = [System.IO.StreamReader]::new([Console]::OpenStandardInput())
$line = $stdin.ReadLineAsync(); $next = $listener.GetContextAsync()
$began = [datetime]::UtcNow; $front = $false
while ($true) {
    if ($line.Wait(15)) {
        $text = $line.Result
        if ($null -eq $text) { Note 'input-ended'; break }
        if ($text -ceq 'close') { Note 'close'; break }
        if ($text -ceq '') { Note 'new-address'; Say "http://127.0.0.1:$port/?t=again" }
        $line = $stdin.ReadLineAsync()
    }
    if ($next.Wait(15)) {
        $c = $next.Result; $next = $listener.GetContextAsync()
        $path = $c.Request.Url.AbsolutePath; $body = ''; $type = 'text/html; charset=utf-8'
        if ($c.Request.Url.Port -eq $other) { Note "other:$path"; $body = '<!doctype html><title>elsewhere</title><h1 id="sentence">elsewhere</h1>' }
        elseif ($path -ceq '/did') { Note ([string] $c.Request.QueryString['what']) }
        elseif ($path -ceq '/file.bin') { Note 'file-asked'; $c.Response.AddHeader('Content-Disposition', 'attachment; filename="file.bin"'); $type = 'application/octet-stream'; $body = 'example' }
        elseif ($path -ceq '/') { Note 'page'; $body = $(if ([string] $cfg.page -ceq 'hostile') { $hostile } else { $plain }) }
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
        $c.Response.ContentType = $type; $c.Response.ContentLength64 = $bytes.Length
        try { $c.Response.OutputStream.Write($bytes, 0, $bytes.Length); $c.Response.Close() } catch { Note 'answer-not-taken' }
    }
    if (-not $front -and (Test-Path -LiteralPath (Join-Path $out 'go-front'))) {
        # What a sign-in does: the server says 'front', then a program below it opens a window of its own.
        $front = $true
        Say 'front'
        Start-Sleep -Milliseconds 300
        $si = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path); $si.UseShellExecute = $false; $si.CreateNoWindow = $true
        foreach ($a in '-NoProfile', '-NonInteractive', '-File', (Join-Path $PSScriptRoot 'window.ps1'), '-Out', (Join-Path $out 'window.txt')) { $si.ArgumentList.Add($a) }
        $null = [System.Diagnostics.Process]::Start($si)
    }
    if ([int] $cfg.exit_after_ms -gt 0 -and ([datetime]::UtcNow - $began).TotalMilliseconds -gt [int] $cfg.exit_after_ms) { Note 'ends-by-itself'; exit 1 }
}
$listener.Stop()
exit 0
'@
    # The stand-in for the Azure CLI's browser: a window of its own that asks Windows to be in front, as a browser does,
    # and notes whether it then is.
    $script:StandInWindow = @'
param([string] $Out)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -Namespace StandIn -Name Win -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h); [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();'
$form = [System.Windows.Forms.Form]::new(); $form.Text = 'stand-in sign-in window'; $form.Width = 520; $form.Height = 320
$form.Add_Shown({
    $asked = [StandIn.Win]::SetForegroundWindow($form.Handle)
    $until = [datetime]::UtcNow.AddMilliseconds(1500)
    while ([datetime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 50 }
    $front = ([StandIn.Win]::GetForegroundWindow() -eq $form.Handle)
    Set-Content -LiteralPath $Out -Value "asked=$asked front=$front"
    $form.Close()
})
[System.Windows.Forms.Application]::Run($form)
'@

    if ($IsWindows) {
        Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing
        if (-not ('StampTest.Win' -as [type])) {
            Add-Type -Namespace StampTest -Name Win -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
[DllImport("user32.dll")] public static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint flags, uint ms, out IntPtr result);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint id);
[DllImport("user32.dll")] public static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);
'@
        }
    }
}

Describe 'The app''s code and words (static)' {
    It 'R6: no sentence stands in the C# code; every word the app shows is asked from data/ui.json' {
        @(Get-AppSentences) | Should -Be @()
        $paths = @(Get-AppWordPaths)
        $paths.Count | Should -BeGreaterThan 30
        foreach ($p in $paths) { Test-UiWord -Root $Data -Path $p | Should -BeTrue -Because "data/ui.json $($p -join '.') is asked for by the app" }
    }
    It 'twin: a sentence written into the code is found, and so is a word that data does not have' {
        $copy = Join-Path $TestDrive 'app-copy'; $null = New-Item -ItemType Directory -Path $copy -Force
        Copy-Item -Path (Join-Path $AppDir '*.cs') -Destination $copy
        Add-Content -LiteralPath (Join-Path $copy 'Choice.cs') -Value 'internal static class Extra { public const string Words = "Start again now"; }'
        @(Get-AppSentences -Dir $copy).Count | Should -Be 1
        Test-UiWord -Root $Data -Path 'shell', 'ended', 'not_there' | Should -BeFalse
    }
    It 'the words the app needs before the server answers are one section of data/ui.json, and none says "secure", "compliant" or "certified"' {
        foreach ($k in 'start', 'dialog', 'menu', 'starting', 'ended', 'earlier', 'no_webview', 'tray') { $Data.shell.ContainsKey($k) | Should -BeTrue -Because $k }
        ($Data.shell | ConvertTo-Json -Depth 8) | Should -Not -Match '(?i)\bsecure\b|\bcompliant\b|\bcertified\b'
        [string] $Data.shell.ended.details_caution | Should -Match 'tenant names'
        [string] $Data.shell.start.readme | Should -Match '^https://github\.com/.+#readme$'
        [string] $Data.shell.no_webview.address | Should -Match '^https://developer\.microsoft\.com/'
    }
    It 'R1: the app starts ui.ps1 and nothing else: no verb, no Graph, no ARM, no Terraform, no HTTP client of its own' {
        $code = (@(Get-AppCode) | ForEach-Object Text) -join "`n"
        $code | Should -Not -Match '(?i)stamp\.ps1|terraform|graph\.microsoft|management\.azure|HttpClient|WebRequest|Sockets'
        [regex]::Matches($code, 'Process\.Start\(').Count | Should -Be 2 -Because 'the server, and Microsoft''s download page when WebView2 is missing'
        $code | Should -Match '"ui\.ps1"'
        $code | Should -Match 'UriSchemeHttps'
    }
    It 'B6: the app puts its children in no job object, and B5: it adds no script, no host object and no web message' {
        $code = (@(Get-AppCode) | ForEach-Object Text) -join "`n"
        $code | Should -Not -Match '(?i)JobObject'
        $code | Should -Not -Match 'AddScriptToExecuteOnDocumentCreated|ExecuteScript|AddHostObjectToScript|PostWebMessage|WebMessageReceived'
    }
    It 'B0: the address is read with the server''s own pattern, and the five words of the lines come from data app.lines' {
        (Get-Content -LiteralPath (Join-Path $AppDir 'Server.cs') -Raw).Contains('@"^http://127\.0\.0\.1:\d+/\?t=\S+$"') | Should -BeTrue
        foreach ($k in 'front', 'running', 'question', 'ended', 'refused', 'close') { [string] $Data.app.lines[$k] | Should -Not -BeNullOrEmpty }
    }
    It 'the build: warnings are errors, self-contained for win-x64, one package in one exact version with its hash on record' {
        $project = Get-Content -LiteralPath (Join-Path $AppDir 'Stamp.csproj') -Raw
        $project | Should -Match '<TreatWarningsAsErrors>true</TreatWarningsAsErrors>'
        $project | Should -Match '<RuntimeIdentifier>win-x64</RuntimeIdentifier>'
        $project | Should -Match '<SelfContained>true</SelfContained>'
        $packages = @([regex]::Matches($project, '<PackageReference Include="(?<n>[^"]+)" Version="(?<v>[^"]+)"'))
        $packages.Count | Should -Be 1
        $packages[0].Groups['v'].Value | Should -Match '^\[\d+(\.\d+){2,3}\]$'
        $lock = Get-Content -LiteralPath (Join-Path $AppDir 'packages.lock.json') -Raw | ConvertFrom-Json -AsHashtable
        foreach ($target in @($lock.dependencies.Keys)) {
            @($lock.dependencies[$target].Keys) | Should -Be @($packages[0].Groups['n'].Value)
            [string] $lock.dependencies[$target][$packages[0].Groups['n'].Value].contentHash | Should -Match '^[A-Za-z0-9+/]{86}==$'
        }
    }
}

Describe 'B7: there is no console, so every question a verb asks is one the page can show' {
    It 'only Read-TypedLine reads an answer, only Confirm-TypedPhrase calls it, and it writes the phrase''s name for the page first' {
        @(Get-PersonReads -Root $RepoRoot) | Should -Be @()
        $text = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'Confirm.ps1') -Raw
        $text.IndexOf('Write-StampProgress -Kind ([string] (Get-StampData ''terraform'').progress.confirm_kind) -Id $Name') | Should -BeGreaterThan 0
        $text.IndexOf('Write-StampProgress -Kind ([string] (Get-StampData ''terraform'').progress.confirm_kind) -Id $Name') | Should -BeLessThan $text.IndexOf('$typed = (Read-TypedLine')
    }
    It 'every phrase a verb can ask for has a prompt the page shows by its name, and every verb of the page is a verb of the stamp' {
        $c = Get-StampData 'confirmations'
        foreach ($name in @($c.phrases.Keys)) {
            $c.prompts.ContainsKey($name) | Should -BeTrue -Because "the page shows the prompt named $name"
            @($c.prompts[$name]).Count | Should -BeGreaterThan 0
            [string] $c.phrases[$name] | Should -Not -BeNullOrEmpty
        }
        foreach ($name in @($Data.confirm.buttons.Keys)) { $c.phrases.ContainsKey($name) | Should -BeTrue -Because "the button for $name sends that phrase" }
        foreach ($a in @($Data.actions.Keys | Where-Object { $_ -cne 'comment' })) { [string] $Data.actions[$a].verb | Should -Not -BeIn @($Data.never.verbs) }
    }
    It 'twin: a verb that asks with Read-Host, or reads a line without saying which phrase, is found' {
        $copy = Join-Path $TestDrive 'asks'; $null = New-Item -ItemType Directory -Path (Join-Path $copy 'lib') -Force
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'lib' 'Confirm.ps1') -Destination (Join-Path $copy 'lib')
        Set-Content -LiteralPath (Join-Path $copy 'stamp.ps1') -Value 'function Invoke-Asking { $a = Read-Host -Prompt "sure?"; $b = Read-TypedLine -Prompt "again"; return "$a$b" }'
        $found = @(Get-PersonReads -Root $copy)
        $found.Count | Should -Be 2
        $found[0] | Should -Match 'Read-Host'
        $found[1] | Should -Match 'Read-TypedLine called from'
    }
}

Describe 'The real program on Windows' -Skip:(-not $IsWindows) {
    BeforeAll {
        $script:LockBefore = (Get-FileHash -LiteralPath (Join-Path $AppDir 'packages.lock.json') -Algorithm SHA256).Hash
        $null = Publish-App -Kind real
        $null = Publish-App -Kind twin
        $script:PracticeLine = $null; $script:TwinLine = $null
    }
    AfterEach { Stop-Apps }

    It 'builds with warnings as errors; the package lock is as it was; nothing of WPF is in it; the program''s folder gets no file from a start' {
        Test-Path -LiteralPath (Join-Path $Built.real 'Stamp.exe') | Should -BeTrue
        (Get-FileHash -LiteralPath (Join-Path $AppDir 'packages.lock.json') -Algorithm SHA256).Hash | Should -Be $LockBefore
        Test-Path -LiteralPath (Join-Path $Built.real 'Microsoft.Web.WebView2.Wpf.dll') | Should -BeFalse
        $before = @(Get-ChildItem -LiteralPath $Built.real -File | ForEach-Object { "$($_.Name) $($_.Length) $($_.LastWriteTimeUtc.Ticks)" })
        $app = Start-App
        $null = Wait-AppLog -App $app -Pattern '^screen: start$'
        Close-AppWindow -App $app
        Wait-Gone -Id $app.Id | Should -BeTrue
        @(Get-ChildItem -LiteralPath $Built.real -File | ForEach-Object { "$($_.Name) $($_.Length) $($_.LastWriteTimeUtc.Ticks)" }) | Should -Be $before   # R5b
    }

    It 'B2, B4: the first start shows the plain window: the title, two buttons and the line about first-time setup; no server yet' {
        $app = Start-App
        $w = Get-AppWindow -App $app
        [string] $w.Current.Name | Should -Be ([string] $Data.title)
        $null = Find-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        $null = Find-AppElement -App $app -Name ([string] $Data.shell.start.values)
        $null = Find-AppElement -App $app -Name ([string] $Data.shell.start.setup_line)
        $null = Find-AppElement -App $app -Name ([string] $Data.shell.start.readme)
        Get-AppLogCount -App $app -Pattern '^server started' | Should -Be 0
        Save-AppPicture -App $app -Name '1-first-start'
        Close-AppWindow -App $app
        Wait-Gone -Id $app.Id | Should -BeTrue
        $app.Process.ExitCode | Should -Be 0
        # B4: the place is remembered, and the next start is there again.
        $saved = Get-Content -LiteralPath (Join-Path $app.DataDir 'settings.json') -Raw | ConvertFrom-Json
        @($saved.Bounds).Count | Should -Be 4
        $saved.Bounds = @(40, 40, 800, 600); $saved.Maximized = $false
        $saved | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $app.DataDir 'settings.json')
        $again = Start-App -DataDir $app.DataDir
        $r = (Get-AppWindow -App $again).Current.BoundingRectangle
        @([int] $r.X, [int] $r.Y, [int] $r.Width, [int] $r.Height) | Should -Be @(40, 40, 800, 600)
    }

    It 'B3, B5: practice mode starts the hidden server and shows the page; WebView2 says of itself: <name> is <value>' -ForEach @(
        @{ name = 'private'; value = 'True' }, @{ name = 'devtools'; value = 'False' }, @{ name = 'contextmenu'; value = 'False' }, @{ name = 'statusbar'; value = 'False' },
        @{ name = 'passwords'; value = 'False'; default = $true }, @{ name = 'autofill'; value = 'False' }, @{ name = 'hostobjects'; value = 'False' }, @{ name = 'webmessage'; value = 'False' }
    ) {
        if (-not $PracticeLine) {
            $app = Start-App
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $script:PracticeLine = Wait-AppLog -App $app -Pattern '^webview2 made: '
            $null = Wait-AppLog -App $app -Pattern '^page loaded'
            $null = Wait-PageSentence -App $app -Text ([string] $Data.states.sign_in_first.sentence)
            $server = Get-Process -Id (Get-ServerId -App $app)
            [int64] $server.MainWindowHandle | Should -Be 0 -Because 'no PowerShell window beside the app'
            $null = Find-AppElement -App $app -Name ([string] $Data.practice.banner)
            Save-AppPicture -App $app -Name '2-practice-page'
            Stop-Apps
            $twin = Start-App -Kind twin
            Push-AppElement -App $twin -Name ([string] $Data.shell.start.practice)
            $script:TwinLine = Wait-AppLog -App $twin -Pattern '^webview2 made: '
        }
        $PracticeLine | Should -Match "\b$name=$value\b"
        if ($_.ContainsKey('default')) {
            # The password memory is off in WebView2 by itself (Learn, CoreWebView2Settings.IsPasswordAutosaveEnabled: "The default
            # value is false"), so the twin says the same and proves nothing for this one line. The app's line keeps it off
            # whatever a later WebView2 starts with; this test would then be the one that notices.
            Write-Host "B5 $name has no twin: WebView2's own default is $value (the twin says: $TwinLine)"
        } else {
            $TwinLine | Should -Not -Match "\b$name=$value\b" -Because 'the twin runs without this line; if it says the same, this test proves nothing'
        }
    }

    It 'B1: a second start opens no second window and brings the first one back' {
        $app = Start-App
        $null = Wait-AppLog -App $app -Pattern '^screen: start$'
        $second = Start-App -Again -DataDir $app.DataDir
        $second.Process.WaitForExit(30000) | Should -BeTrue
        $second.Process.ExitCode | Should -Be 0
        $null = Wait-AppLog -App $app -Pattern '^window brought back'
        Get-AppLogCount -App $app -Pattern '^window made' | Should -Be 1
        Test-Alive -Id $app.Id | Should -BeTrue
        @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, [string] $Data.title)) | Where-Object { [string] $_.Current.AutomationId -ceq 'stamp' }).Count | Should -Be 1
    }

    It 'the page works from end to end once in practice mode, and a WebView2 that is ended comes back while the build goes on (B5)' {
        $app = Start-App -DelayMs 700
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        Step-PageToBuild -App $app
        Save-AppPicture -App $app -Name '3-building'
        # WebView2 crashes: its browser process is ended from outside. The app asks for a new address and loads the page again.
        $loaded = Get-AppLogCount -App $app -Pattern '^page loaded'
        $browser = @(Get-ChildIds -Id $app.Id | Where-Object { $_ -ne (Get-ServerId -App $app) })
        $browser.Count | Should -BeGreaterThan 0
        foreach ($id in $browser) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
        $null = Wait-AppLog -App $app -Pattern '^webview2 failed: '
        $null = Wait-AppLog -App $app -Pattern '^page loaded' -Count ($loaded + 1)
        Test-Alive -Id (Get-ServerId -App $app) | Should -BeTrue
        # The new page has the new address and the private cookie, and the run went on meanwhile.
        $s = $Data.states
        $null = Wait-PageSentence -App $app -Seconds 300 -Text ([string] $s.built.sentence), ([string] $s.ready.sentence), ([string] $s.off.sentence), ([string] $s.off_billed.sentence), ([string] $s.moving.sentence)
        Save-AppPicture -App $app -Name '4-built'
        # B6, nothing running: close, the server stops, the app ends, and WebView2's folder is gone.
        $server = Get-ServerId -App $app
        Close-AppWindow -App $app
        Wait-Gone -Id $app.Id | Should -BeTrue
        $app.Process.ExitCode | Should -Be 0
        Wait-Gone -Id $server -Seconds 30 | Should -BeTrue
        @(Get-ChildItem -LiteralPath (Join-Path $app.DataDir 'webview') -Force).Count | Should -Be 0
    }

    It 'twin: without the recovery an ended WebView2 stays gone, and without the deletion its folder stays' {
        $twin = Start-App -Kind twin
        Push-AppElement -App $twin -Name ([string] $Data.shell.start.practice)
        $null = Wait-AppLog -App $twin -Pattern '^page loaded'
        foreach ($id in @(Get-ChildIds -Id $twin.Id | Where-Object { $_ -ne (Get-ServerId -App $twin) })) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
        $null = Wait-AppLog -App $twin -Pattern '^webview2 failed: '
        Start-Sleep -Seconds 12
        Get-AppLogCount -App $twin -Pattern '^page loaded' | Should -Be 1
        Close-AppWindow -App $twin
        Wait-Gone -Id $twin.Id | Should -BeTrue
        @(Get-ChildItem -LiteralPath (Join-Path $twin.DataDir 'webview') -Force).Count | Should -BeGreaterThan 0
    }

    It 'B5: old WebView2 folders whose process is gone are deleted at the start (twin: they stay)' {
        foreach ($kind in 'real', 'twin') {
            $dir = Join-Path $TestDrive "old-$kind"; $old = Join-Path $dir 'webview' 'wv-1-0'
            $null = New-Item -ItemType Directory -Path $old -Force; Set-Content -LiteralPath (Join-Path $old 'left.txt') -Value 'example'
            $app = Start-App -Kind $kind -DataDir $dir
            $null = Wait-AppLog -App $app -Pattern '^window shown'
            Test-Path -LiteralPath $old | Should -Be ($kind -ceq 'twin')
            Stop-Apps
        }
    }

    It 'B6: closing during a run asks with the server''s words; "keep" keeps, "leave" hides the window while the work goes on; a second start brings it back; at the end it says how it ended and ends' {
        $app = Start-App -DelayMs 2500
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        Step-PageToBuild -App $app
        $server = Get-ServerId -App $app
        Close-AppWindow -App $app
        $null = Find-AppElement -App $app -Name ([string] $Data.app.close.sentence)
        Save-AppPicture -App $app -Name '5-close-during-a-run'
        Push-AppElement -App $app -Name ([string] $Data.app.close.keep)
        $null = Wait-AppLog -App $app -Pattern '^window kept'
        $null = Find-AppElement -App $app -Id 'sentence'
        Close-AppWindow -App $app
        Push-AppElement -App $app -Name ([string] $Data.app.close.leave)
        $null = Wait-AppLog -App $app -Pattern '^window closed, the work goes on'
        Get-AppWindow -App $app -Optional | Should -BeNullOrEmpty
        Test-Alive -Id $server | Should -BeTrue
        # A click on the icon near the clock and a second start do the same thing: the window is back, with a new address.
        $loaded = Get-AppLogCount -App $app -Pattern '^page loaded'
        (Start-App -Again -DataDir $app.DataDir).Process.WaitForExit(30000) | Should -BeTrue
        $null = Wait-AppLog -App $app -Pattern '^page loaded' -Count ($loaded + 1)
        $null = Wait-PageSentence -App $app -Text ([string] $Data.states.building.sentence)
        Close-AppWindow -App $app
        Push-AppElement -App $app -Name ([string] $Data.app.close.leave)
        $null = Wait-AppLog -App $app -Pattern '^window closed, the work goes on' -Count 2
        # The run ends with nobody at the window: the sentence once, then the app's own close, and both are gone.
        $null = Wait-AppLog -App $app -Pattern '^notice: ended ok' -Seconds 420
        Wait-Gone -Id $app.Id -Seconds 60 | Should -BeTrue
        $app.Process.ExitCode | Should -Be 0
        Wait-Gone -Id $server -Seconds 30 | Should -BeTrue
        Get-AppLogCount -App $app -Pattern '^notice: ended' | Should -Be 1
        Get-AppLogCount -App $app -Pattern '^screen: ended' | Should -Be 0
    }

    It 'B6: the app''s process is ended during a build: the server finishes the run, leaves a finished record and no process' {
        $app = Start-App -DelayMs 400
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        Step-PageToBuild -App $app
        $server = Get-ServerId -App $app
        $below = @(Get-ChildIds -Id $app.Id)
        Stop-Process -Id $app.Id -Force   # the app alone, never its tree
        Wait-Gone -Id $app.Id | Should -BeTrue
        Test-Alive -Id $server | Should -BeTrue -Because 'the server is in no job object that ends it with the app'
        Wait-Gone -Id $server -Seconds 420 | Should -BeTrue
        foreach ($id in $below) { Wait-Gone -Id $id -Seconds 30 | Should -BeTrue }
        $world = @(Get-ChildItem -LiteralPath $app.Temp -Directory -Filter 'stamp-practice-*')
        $world.Count | Should -Be 1
        $state = Join-Path $world[0].FullName 'state'
        $records = @(Get-ChildItem -LiteralPath (Join-Path $state 'readback') -Filter 'readback-apply-*.json')
        $records.Count | Should -Be 1
        (Get-Content -LiteralPath $records[0].FullName -Raw | ConvertFrom-Json -AsHashtable -Depth 32).result | Should -Be 'ok'
        foreach ($f in @(Get-ChildItem -LiteralPath $state -Recurse -File -Filter '*.lock')) { { ([System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)).Dispose() } | Should -Not -Throw }
    }

    It 'B6: Windows asks whether it may sign out: with nothing running the app says yes and, when the shutdown is cancelled, starts the server again without a word; during a run it asks Windows to wait' {
        $app = Start-App -DelayMs 1500
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        $null = Wait-PageSentence -App $app -Text ([string] $Data.states.sign_in_first.sentence)
        $first = Get-ServerId -App $app
        Send-AppMessage -App $app -Message 0x0011 | Should -Be 1
        $null = Wait-AppLog -App $app -Pattern '^shutdown: nothing runs, allowed'
        Wait-Gone -Id $first -Seconds 30 | Should -BeTrue
        $null = Send-AppMessage -App $app -Message 0x0016 -W 0
        $null = Wait-AppLog -App $app -Pattern '^server started pid=' -Count 2
        $null = Wait-AppLog -App $app -Pattern '^page loaded' -Count 2
        Get-AppLogCount -App $app -Pattern '^screen: ended' | Should -Be 0
        Step-PageToBuild -App $app
        Send-AppMessage -App $app -Message 0x0011 | Should -Be 0
        $null = Wait-AppLog -App $app -Pattern '^shutdown: something runs, Windows is asked to wait'
        $null = Send-AppMessage -App $app -Message 0x0016 -W 0
        Test-Alive -Id (Get-ServerId -App $app) | Should -BeTrue
        $null = Wait-PageSentence -App $app -Text ([string] $Data.states.building.sentence)
    }

    It 'twin: without that answer the app lets Windows end the session during a run' {
        $twin = Start-App -Kind twin -DelayMs 1500
        Push-AppElement -App $twin -Name ([string] $Data.shell.start.practice)
        Step-PageToBuild -App $twin
        Send-AppMessage -App $twin -Message 0x0011 | Should -Be 1
    }

    It 'B2: "Leave practice mode" is refused during a run with data''s words, and leads back to the first window when nothing runs; cancelling the file dialog changes nothing' {
        $app = Start-App -DelayMs 1500
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        $null = Wait-PageSentence -App $app -Text ([string] $Data.states.sign_in_first.sentence)
        $server = Get-ServerId -App $app
        # The file dialog comes first, and closing it sends nothing to the server.
        Push-AppElement -App $app -Name ([string] $Data.shell.menu.top) -Menu
        Push-AppElement -App $app -Name ([string] $Data.shell.menu.values) -Menu
        $dialog = Find-AppElement -App $app -Name ([string] $Data.shell.dialog.title)
        $pattern = $null
        $dialog.TryGetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern, [ref] $pattern) | Should -BeTrue
        $pattern.Close()
        $null = Wait-AppLog -App $app -Pattern '^no file chosen'
        Test-Alive -Id $server | Should -BeTrue
        Get-AppLogCount -App $app -Pattern '^server started' | Should -Be 1
        # During a run: refused, and the run goes on.
        Step-PageToBuild -App $app
        Push-AppElement -App $app -Name ([string] $Data.shell.menu.top) -Menu
        Push-AppElement -App $app -Name ([string] $Data.shell.menu.leave_practice) -Menu
        $null = Wait-AppLog -App $app -Pattern '^refused while something runs'
        $null = Find-AppElement -App $app -Name ([string] $Data.messages.busy)
        Push-AppElement -App $app -Name ([string] $Data.shell.menu.ok)
        Test-Alive -Id $server | Should -BeTrue
        $s = $Data.states
        $null = Wait-PageSentence -App $app -Seconds 420 -Text ([string] $s.built.sentence), ([string] $s.ready.sentence), ([string] $s.off.sentence), ([string] $s.off_billed.sentence), ([string] $s.moving.sentence)
        # Nothing runs: back to the first window, and the server has stopped.
        Push-AppElement -App $app -Name ([string] $Data.shell.menu.top) -Menu
        Push-AppElement -App $app -Name ([string] $Data.shell.menu.leave_practice) -Menu
        $null = Wait-AppLog -App $app -Pattern '^screen: start$' -Count 2
        Wait-Gone -Id $server -Seconds 30 | Should -BeTrue
        $null = Find-AppElement -App $app -Name ([string] $Data.shell.start.practice)
    }

    It 'B3, R4: the server ends by itself: the window stays and says so, with "Start again" and "Show details"; the server''s lines show only after the click, under data''s caution' {
        $standin = New-StandIn -Name 'ends' -Config @{ exit_after_ms = 8000 }
        $app = Start-App -Stamp $standin.Dir
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        $null = Wait-AppLog -App $app -Pattern '^screen: ended'
        $null = Find-AppElement -App $app -Name ([string] $Data.shell.ended.sentence)
        Test-Alive -Id $app.Id | Should -BeTrue
        Find-AppElement -App $app -Name ([string] $Data.shell.ended.details_caution) -Optional | Should -BeNullOrEmpty
        Find-AppElement -App $app -Id 'detailsbox' -Optional | Should -BeNullOrEmpty
        (Get-AppLog -App $app) -join "`n" | Should -Not -Match 'example\.invalid' -Because 'R4: a line of the server is never in the app''s log'
        Push-AppElement -App $app -Name ([string] $Data.shell.ended.details)
        $null = Find-AppElement -App $app -Name ([string] $Data.shell.ended.details_caution)
        $box = Find-AppElement -App $app -Id 'detailsbox'
        $value = $null
        $box.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref] $value) | Should -BeTrue
        [string] $value.Current.Value | Should -Match 'a line for people: example\.invalid'
        Save-AppPicture -App $app -Name '6-server-ended-details'
        Push-AppElement -App $app -Name ([string] $Data.shell.ended.again)
        $null = Wait-AppLog -App $app -Pattern '^server started pid=' -Count 2
        $null = Wait-AppLog -App $app -Pattern '^page loaded' -Count 2
    }

    It 'B6: an earlier server still holds the state folder (ui-already-running): the app says so and tries again until it is free' {
        $standin = New-StandIn -Name 'earlier' -Config @{ refuse_first = 2 }
        $app = Start-App -Stamp $standin.Dir
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        $null = Wait-AppLog -App $app -Pattern '^refused: ui-already-running'
        $null = Find-AppElement -App $app -Name ([string] $Data.shell.earlier.sentence)
        $null = Wait-AppLog -App $app -Pattern '^server started pid=' -Count 3
        $null = Wait-AppLog -App $app -Pattern '^page loaded'
        Get-AppLogCount -App $app -Pattern '^screen: ended' | Should -Be 0
        Get-AppLogCount -App $app -Pattern '^refused: ui-already-running' | Should -Be 2
    }

    It 'B2: a values file that the settings remember starts the server with it at once; one that is gone leads to the first window' {
        $standin = New-StandIn -Name 'values'
        $dir = Join-Path $TestDrive 'remembered'; $null = New-Item -ItemType Directory -Path $dir -Force
        $values = Join-Path $dir 'values.json'; Set-Content -LiteralPath $values -Value '{}'
        @{ Values = $values } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $dir 'settings.json')
        $app = Start-App -Stamp $standin.Dir -DataDir $dir
        $null = Wait-AppLog -App $app -Pattern '^server started pid=\d+ values'
        $null = Wait-AppLog -App $app -Pattern '^page loaded'
        Get-StandInDid -StandIn $standin | Should -Contain 'start:values'
        Get-AppLogCount -App $app -Pattern '^screen: start$' | Should -Be 0
        Close-AppWindow -App $app
        Wait-Gone -Id $app.Id | Should -BeTrue
        $null = Wait-StandInDid -StandIn $standin -Pattern '^close$'
        Stop-Apps
        Remove-Item -LiteralPath $values
        $again = Start-App -Stamp $standin.Dir -DataDir $dir
        $null = Wait-AppLog -App $again -Pattern '^screen: start$'
        Get-AppLogCount -App $again -Pattern '^server started' | Should -Be 0
    }

    It 'B5: a page that tries it is refused a new window, a download, a place''s permission, a frame from elsewhere and a navigation elsewhere, and stays where it is' {
        $standin = New-StandIn -Name 'hostile' -Config @{ page = 'hostile' }
        $app = Start-App -Stamp $standin.Dir
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        $null = Wait-StandInDid -StandIn $standin -Pattern '^still-here$' -Seconds 120
        $did = @(Get-StandInDid -StandIn $standin)
        Write-Host ("B5 page noted: " + ($did -join ' | '))
        Write-Host ("B5 app refused: " + ((Get-AppLog -App $app | Where-Object { $_ -like 'refused:*' }) -join ' | '))
        foreach ($line in 'refused: new window', 'refused: download', 'refused: permission Geolocation', 'refused: frame navigation', 'refused: navigation') { Get-AppLogCount -App $app -Pattern "^$line$" | Should -BeGreaterThan 0 -Because $line }
        $did | Should -Contain 'geo:refused'
        $did | Should -Not -Contain 'media:granted'
        $did | Should -Not -Contain 'clip:granted'
        @($did | Where-Object { $_ -like 'other:*' }).Count | Should -Be 0 -Because 'nothing of the page reached the other address'
        Get-AppLogCount -App $app -Pattern '^page loaded' | Should -Be 1
        Save-AppPicture -App $app -Name '7-stand-in-page'
    }

    It 'twin: without the rules the same page leaves for the other address' {
        $standin = New-StandIn -Name 'hostile-twin' -Config @{ page = 'hostile' }
        $twin = Start-App -Kind twin -Stamp $standin.Dir
        Push-AppElement -App $twin -Name ([string] $Data.shell.start.practice)
        $null = Wait-StandInDid -StandIn $standin -Pattern '^other:/away$' -Seconds 120
        Get-AppLogCount -App $twin -Pattern '^refused: ' | Should -Be 0
    }

    It 'B8: on the server''s line "front" the app lets the window of the program below come to the front' {
        $results = @{}
        foreach ($kind in 'real', 'twin') {
            $standin = New-StandIn -Name "front-$kind"
            $app = Start-App -Kind $kind -Stamp $standin.Dir
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $app -Pattern '^page loaded'
            $owner = [uint32] 0
            $null = [StampTest.Win]::GetWindowThreadProcessId([StampTest.Win]::GetForegroundWindow(), [ref] $owner)
            $inFront = ([int] $owner -eq [int] $app.Id)
            # A key that does nothing (F15), as a person's last touch: it goes to the window in front. Windows lets no other
            # program take the front for a while after that, unless the one in front allows it. Without any input at all,
            # as on a machine nobody sits at, every window may come to the front and the twin proves nothing.
            [StampTest.Win]::keybd_event(0x7E, 0, 0, [UIntPtr]::Zero); [StampTest.Win]::keybd_event(0x7E, 0, 2, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 300
            Set-Content -LiteralPath (Join-Path $standin.Out 'go-front') -Value 'go'
            $null = Wait-AppLog -App $app -Pattern '^front$'
            $file = Join-Path $standin.Out 'window.txt'
            $until = [datetime]::UtcNow.AddSeconds(60)
            while ([datetime]::UtcNow -lt $until -and -not (Test-Path -LiteralPath $file)) { Start-Sleep -Milliseconds 200 }
            $results[$kind] = [pscustomobject]@{ AppInFront = $inFront; Window = [string] (Get-Content -LiteralPath $file -Raw).Trim() }
            Write-Host "B8 ${kind}: the app was in front before: $inFront; the stand-in's window: $($results[$kind].Window)"
            Stop-Apps
        }
        $results.real.Window | Should -Match 'front=True'
        # The twin never makes the call. If its stand-in window is in front too, this machine lets any window come to the
        # front, and the test above proves nothing here: it says so, in the run's output.
        if ($results.twin.Window -match 'front=True') { Write-Host 'B8 PROVES NOTHING ON THIS MACHINE: the twin''s stand-in window came to the front too.' }
        else { Write-Host 'B8 twin: without the call the stand-in''s window is not in front.' }
    }

    It 'pictures of the window were taken, outside the repo' {
        foreach ($name in '1-first-start', '2-practice-page', '3-building', '4-built', '5-close-during-a-run', '6-server-ended-details', '7-stand-in-page') { (Get-Item -LiteralPath (Join-Path $Pictures "$name.png")).Length | Should -BeGreaterThan 1000 }
        $Pictures.StartsWith($RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeFalse
    }
}
