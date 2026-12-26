# The Windows app (app/, data/ui.json shell): one window around the page of ui.ps1 -App.
# Kinds: static (the code and the data, on every system) and, on Windows only, the REAL program: it is published here,
# self-contained, with warnings as errors, and started as a person would start it, in practice mode (ui.ps1 -App -Offline)
# or around a stand-in server that speaks the server's lines and serves a page of the test's own. The window, its buttons
# and the page inside are driven through Windows' UI Automation. The twin is the same program built with StampTwin=true
# (app/Twin.cs): without the lines under test. No tenant, no sign-in, and nothing here reaches the network but the build's
# package restore. Pictures go to a folder outside the repo and are taken by ONE function, Save-AppPicture, which refuses
# a page without the practice banner (named exceptions: the plain windows and the stand-in page).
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
        # tests/folder: the real program is the one in the folder that was laid out for an installer. Nothing is built
        # here and nothing is put beside it: its own PowerShell and its own stamp are in it, and it is read-only.
        if ($Kind -ceq 'real' -and $env:STAMP_APP_FOLDER) { return $env:STAMP_APP_FOLDER }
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
        if ($Kind -ceq 'real' -and $env:STAMP_APP_FOLDER) { return }
        $link = Join-Path (Publish-App -Kind $Kind) 'stamp'
        if (Test-Path -LiteralPath $link) { (Get-Item -LiteralPath $link).Delete() }
        $null = New-Item -ItemType Junction -Path $link -Target $Target
    }
    function Start-App {
        param([ValidateSet('real', 'twin')][string] $Kind = 'real', [string] $DataDir, [int] $DelayMs = 40, [string] $Stamp = $RepoRoot, [switch] $Again, [string] $Only, [hashtable] $Environment = @{}, [switch] $AsUser)   # -Only: the twin without ONE named fix (app/Twin.cs Without). -AsUser: as the Windows user tests/folder made (STAMP_APP_USER), who is no administrator
        if (-not $Again) { Set-AppStamp -Kind $Kind -Target $Stamp }
        # STAMP_APP_WORK: a folder the other Windows user may write, for the app's own data.
        if (-not $DataDir) { $DataDir = Join-Path $(if ($env:STAMP_APP_WORK) { $env:STAMP_APP_WORK } else { $TestDrive }) ('data-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
        $temp = Join-Path $DataDir 'temp'; $azure = Join-Path $DataDir 'no-azure'
        foreach ($d in $DataDir, $temp, $azure) { $null = New-Item -ItemType Directory -Path $d -Force }
        $si = [System.Diagnostics.ProcessStartInfo]::new((Join-Path (Publish-App -Kind $Kind) 'Stamp.exe'))
        $si.UseShellExecute = $false
        $si.Environment['STAMP_APP_DATA'] = $DataDir
        $si.Environment['TEMP'] = $temp; $si.Environment['TMP'] = $temp
        $si.Environment['AZURE_CONFIG_DIR'] = $azure   # an empty folder: nothing here can find a sign-in
        $si.Environment['STAMP_FAKE_EVENT_DELAY_MS'] = [string] $DelayMs
        foreach ($k in 'STAMP_FAKE_CLIENTS', 'STAMP_FAKE_STATE_DIR', 'STAMP_TWIN_ONLY') { $null = $si.Environment.Remove($k) }
        if ($Only) { $si.Environment['STAMP_TWIN_ONLY'] = $Only }
        foreach ($k in 'STAMP_APP_PASSWORD', 'STAMP_FOLDER_KEY') { $null = $si.Environment.Remove($k) }   # tests/folder: never handed on
        foreach ($k in @($Environment.Keys)) { $si.Environment[[string] $k] = [string] $Environment[$k] }
        if ($AsUser) {
            # Another Windows user: Windows starts the program with that user's rights. Its own folders are under DataDir.
            $si.UserName = [string] $env:STAMP_APP_USER; $si.PasswordInClearText = [string] $env:STAMP_APP_PASSWORD; $si.LoadUserProfile = $true
            $si.WorkingDirectory = $DataDir
            foreach ($k in 'LOCALAPPDATA', 'APPDATA', 'USERPROFILE', 'HOME') { $d = Join-Path $DataDir $k.ToLowerInvariant(); $null = New-Item -ItemType Directory -Path $d -Force; $si.Environment[$k] = $d }
            $si.Environment['USERNAME'] = [string] $env:STAMP_APP_USER
        }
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
    function Get-AppEnd {
        # One line about how an app ended after its server: the times from the server's end, and the app's own last log
        # lines with theirs. An app that is not gone after -Seconds is watched for a minute more, so that the line says
        # whether it was slow or stayed, and what it was waiting for.
        param($App, [datetime] $ServerEnd, [int] $Seconds)
        $inTime = Wait-Gone -Id $App.Id -Seconds $Seconds
        $said = [System.Collections.Generic.List[string]]::new()
        if (-not $inTime) {
            $p = Get-Process -Id $App.Id -ErrorAction SilentlyContinue
            $waits = @(if ($null -ne $p) { $p.Threads | Group-Object -Property WaitReason | ForEach-Object { "$($_.Name)=$($_.Count)" } }) -join ', '
            $below = @(Get-Children -Id $App.Id | ForEach-Object Name | Group-Object | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ', '
            $said.Add("not gone after $Seconds seconds (its threads: $waits; below it: $below)")
        }
        $gone = $inTime -or (Wait-Gone -Id $App.Id -Seconds 60)
        $said.Add($(if ($gone) { 'gone {0:0.0} s after the server' -f ([datetime]::UtcNow - $ServerEnd).TotalSeconds } else { "still there $($Seconds + 60) seconds after the server" }))
        foreach ($line in @(Get-Content -LiteralPath $App.Log -ErrorAction SilentlyContinue | Select-Object -Last 8)) {
            $at, $words = $line -split ' ', 2
            $said.Add(('{0:+0.0;-0.0} s {1}' -f ([datetimeoffset]::Parse($at).UtcDateTime - $ServerEnd).TotalSeconds, $words))
        }
        return [pscustomobject]@{ InTime = $inTime; Said = ($said -join ' | ') }
    }
    function Get-ChildIds { param([int] $Id) return @(Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $Id" | ForEach-Object { [int] $_.ProcessId }) }
    function Get-Children {
        # The processes right below one, each held open: Windows gives a number away again only after the last handle on it
        # is closed, so what is waited for later is this process and no other one with its number.
        param([int] $Id)
        foreach ($c in @(Get-ChildIds -Id $Id)) {
            try { $p = [System.Diagnostics.Process]::GetProcessById($c); $null = $p.Handle; [pscustomobject]@{ Id = $c; Name = $p.ProcessName; Process = $p } }
            catch [System.ArgumentException], [System.InvalidOperationException] { Write-Debug 'ended while it was looked at' }
        }
    }
    function Get-Outliving {
        # One sentence for each of these processes that is still there -Seconds after the app was ended; it is then watched
        # for two minutes more, so that the sentence says whether it ended at all. The times of the others go to the output.
        param([object[]] $Children, [datetime] $Ended, [int] $Seconds = 30)
        foreach ($c in $Children) {
            $left = [int] [Math]::Max(0, ($Ended.AddSeconds($Seconds) - [datetime]::Now).TotalMilliseconds)
            $inTime = $c.Process.WaitForExit($left)
            $gone = $inTime -or $c.Process.WaitForExit(120000)
            $took = $(if ($gone) { 'ended {0:0.0} s after the app' -f ($c.Process.ExitTime - $Ended).TotalSeconds } else { "was still there $($Seconds + 120) s after the app" })
            if ($inTime) { Write-Host "B6: $($c.Name) $took" } else { "$($c.Name) ($($c.Id)) $took" }
        }
    }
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
    function Wait-PageOpen {
        # The practice page is there. The page reads the desktop once by itself when it opens, and that read says who is signed in
        # (ui.js timedRead). In practice mode somebody always is, so after some seconds "Start by signing in." becomes "Nothing is
        # built yet." without a click, sooner or later than a test gets here. Returns which of the two it says.
        param($App)
        return Wait-PageSentence -App $App -Text ([string] $Data.states.sign_in_first.sentence), ([string] $Data.states.nothing_built.sentence)
    }
    function Step-PageToBuild {
        # Practice mode, from the first page to a build that runs: sign in, plan, look at the plan, build, say yes.
        param($App)
        $s = $Data.states
        # The main button signs in or, when the page has found the sign-in by itself meanwhile, makes the plan.
        $planned = @([string] $s.planned.sentence, [string] $s.planned_change.sentence)
        $now = Wait-PageOpen -App $App
        if ($now -ceq [string] $s.sign_in_first.sentence) {
            Push-AppElement -App $App -Id 'main'
            $now = Wait-PageSentence -App $App -Text (@([string] $s.nothing_built.sentence) + $planned)
        }
        if ($now -cnotin $planned) {
            Push-AppElement -App $App -Id 'main'
            $null = Wait-PageSentence -App $App -Text $planned
        }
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
        # F2. The ONE way a picture is taken; an uploaded picture is public. Never into the repo. It is refused unless
        # 1. the page shows the practice banner. Named exceptions: the plain windows (no page is shown) and the stand-in page;
        # 2. the window in front belongs to the app, so no other window lies on top.
        # What is copied is the window's visible frame (DWMWA_EXTENDED_FRAME_BOUNDS), not its rectangle with the invisible
        # border, at whose edge the window behind would show.
        # https://learn.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
        param($App, [string] $Name)
        $exceptions = @{ '1-first-start' = 'plain'; '6-server-ended-details' = 'plain'; '7-stand-in-page' = 'stand-in' }
        $kind = $(if ($exceptions.ContainsKey($Name)) { $exceptions[$Name] } else { 'practice' })
        $w = Get-AppWindow -App $App
        if ($kind -ceq 'practice') {
            if ($null -eq (Find-AppElement -App $App -Name ([string] $Data.practice.banner) -Optional)) { throw "no picture '$Name': the page does not show the practice banner" }
        } elseif ($kind -ceq 'plain') {
            # No page at all: neither the place of the page, nor WebView2, nor a document inside it.
            $document = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Document)
            if ($null -ne $w.FindFirst([System.Windows.Automation.TreeScope]::Subtree, $document)) { throw "no picture '$Name': a page is shown, and this name is for a plain window" }
            foreach ($id in 'page', 'pagehost') { if ($null -ne (Find-AppElement -App $App -Id $id -Optional)) { throw "no picture '$Name': a page is shown, and this name is for a plain window" } }
        } else {
            $e = Find-AppElement -App $App -Id 'sentence' -Optional
            if ($null -eq $e -or [string] $e.Current.Name -cne 'stand-in page') { throw "no picture '$Name': this is not the stand-in page" }
        }
        $until = [datetime]::UtcNow.AddSeconds(10); $owner = [uint32] 0
        do {
            $null = [StampTest.Win]::GetWindowThreadProcessId([StampTest.Win]::GetForegroundWindow(), [ref] $owner)
            if ([int] $owner -eq [int] $App.Id) { break }
            Start-Sleep -Milliseconds 250
        } while ([datetime]::UtcNow -lt $until)
        if ([int] $owner -ne [int] $App.Id) { throw "no picture '$Name': the window in front does not belong to the app" }
        $r = [StampTest.Win+RECT]::new()
        $hr = [StampTest.Win]::DwmGetWindowAttribute([IntPtr] [int] $w.Current.NativeWindowHandle, 9, [ref] $r, 16)
        if ($hr -ne 0 -or $r.Right -le $r.Left -or $r.Bottom -le $r.Top) { throw "no picture '$Name': the window's visible frame is not known" }
        $null = New-Item -ItemType Directory -Path $Pictures -Force
        $bitmap = [System.Drawing.Bitmap]::new($r.Right - $r.Left, $r.Bottom - $r.Top)
        $g = [System.Drawing.Graphics]::FromImage($bitmap)
        try { $g.CopyFromScreen($r.Left, $r.Top, 0, 0, $bitmap.Size); $bitmap.Save((Join-Path $Pictures "$Name.png"), [System.Drawing.Imaging.ImageFormat]::Png) } finally { $g.Dispose(); $bitmap.Dispose() }
    }
    function Get-AppHandle { param($App) return [IntPtr] [int] (Get-AppWindow -App $App).Current.NativeWindowHandle }
    function Test-WindowVisible { param([IntPtr] $Handle) return [bool] [StampTest.Win]::IsWindowVisible($Handle) }
    function Send-StandIn { param($StandIn, [string] $What) Set-Content -LiteralPath (Join-Path $StandIn.Out $What) -Value 'go' }
    function Close-AppWindow { param($App) $null = [StampTest.Win]::PostMessage((Get-AppHandle -App $App), 0x0112, [IntPtr] 0xF060, [IntPtr]::Zero) }   # WM_SYSCOMMAND with SC_CLOSE: what the window's own X sends
    function Send-AppMessage {
        # A message Windows itself would send (0x0011: may the session end? 0x0016: it ends, or it does not). Returns the window's answer.
        param($App, [int] $Message, [int] $W = 0, [IntPtr] $Handle = [IntPtr]::Zero)   # -Handle: a window that is closed (hidden) now
        $answer = [IntPtr]::Zero
        if ($Handle -eq [IntPtr]::Zero) { $Handle = Get-AppHandle -App $App }
        $sent = [StampTest.Win]::SendMessageTimeout($Handle, [uint32] $Message, [IntPtr] $W, [IntPtr]::Zero, 0, 20000, [ref] $answer)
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
        $all = @{ out = $out; page = 'plain'; refuse_first = 0; refuse_name = 'ui-already-running'; exit_after_ms = 0; on_close = 'stop'; child_seconds = 0 }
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
    # on_close 'running': a run is in progress, so close is answered with the line 'running' until the run has ended;
    # 'hang': close is never answered. A file in 'out' makes it act once: go-ended (the run ends: the line 'ended'),
    # go-question (the line 'question'), go-exit (it ends by itself). child_seconds: it starts a program below itself, with
    # nothing redirected, that lives that long: such a program inherits the server's output pipe.
    # on_close 'running-ended': the first close is answered with 'running' and 'ended' in ONE write (the run ended as the
    # question arrived). go-end-at-close: from then on the next close gets 'ended', and the server stops, as the real one
    # does when a run has just ended and nothing runs any more.
    $script:StandInServer = @'
param([switch] $App, [string] $Values, [switch] $Offline)
$cfg = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'standin.json') -Raw | ConvertFrom-Json
$out = [string] $cfg.out
function Say([string] $t) { [Console]::Out.WriteLine($t); [Console]::Out.Flush() }
function Note([string] $t) { [System.IO.File]::AppendAllText((Join-Path $out 'did.txt'), "$t`n") }
Note ("start:" + $(if ($Offline) { 'practice' } elseif ($Values) { 'values' } else { 'none' }))
$starts = @(Get-Content -LiteralPath (Join-Path $out 'did.txt') | Where-Object { $_ -like 'start:*' }).Count
if ($starts -le [int] $cfg.refuse_first) { Say ('refused ' + (@{ name = [string] $cfg.refuse_name } | ConvertTo-Json -Compress)); exit 2 }
$ui = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'data' 'ui.json') -Raw | ConvertFrom-Json
$busy = ([string] $cfg.on_close -cin 'running', 'running-ended')
$endAtClose = $false
if ([int] $cfg.child_seconds -gt 0) {
    $ci = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path); $ci.UseShellExecute = $false; $ci.CreateNoWindow = $true
    foreach ($a in '-NoProfile', '-NonInteractive', '-Command', "Start-Sleep -Seconds $([int] $cfg.child_seconds)") { $ci.ArgumentList.Add($a) }
    Note ("child:" + [System.Diagnostics.Process]::Start($ci).Id)
}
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
        if ($text -ceq 'close') {
            Note 'close'
            if ($endAtClose) { Say ('ended ' + ([ordered]@{ result = 'ok'; sentence = [string] $ui.app.ended.ok } | ConvertTo-Json -Compress)); Note 'said-ended-at-close'; break }
            if ([string] $cfg.on_close -ceq 'hang') { Note 'close-not-answered' }
            elseif ($busy -and [string] $cfg.on_close -ceq 'running-ended') {
                $busy = $false
                $both = 'running ' + ([ordered]@{ action = 'apply'; sentence = [string] $ui.app.close.sentence; keep = [string] $ui.app.close.keep; leave = [string] $ui.app.close.leave } | ConvertTo-Json -Compress) + "`n" + 'ended ' + ([ordered]@{ result = 'ok'; sentence = [string] $ui.app.ended.ok } | ConvertTo-Json -Compress) + "`n"
                [Console]::Out.Write($both); [Console]::Out.Flush(); Note 'said-running-ended'
            }
            elseif ($busy) { Say ('running ' + ([ordered]@{ action = 'apply'; sentence = [string] $ui.app.close.sentence; keep = [string] $ui.app.close.keep; leave = [string] $ui.app.close.leave } | ConvertTo-Json -Compress)); Note 'said-running' }
            else { break }
        }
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
    foreach ($go in 'go-ended', 'go-question', 'go-exit', 'go-end-at-close') {
        $file = Join-Path $out $go
        if (-not (Test-Path -LiteralPath $file)) { continue }
        Remove-Item -LiteralPath $file
        if ($go -ceq 'go-ended') { $busy = $false; Say ('ended ' + ([ordered]@{ result = 'ok'; sentence = [string] $ui.app.ended.ok } | ConvertTo-Json -Compress)); Note 'said-ended' }
        elseif ($go -ceq 'go-end-at-close') { $endAtClose = $true; Note 'armed' }
        elseif ($go -ceq 'go-question') { Say ('question ' + (@{ sentence = [string] $ui.app.question } | ConvertTo-Json -Compress)); Note 'said-question' }
        else { Note 'ends-by-itself'; exit 1 }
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
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
[StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
[DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int attribute, out RECT rect, int size);
'@
        }
    }
}

Describe 'measure: L2 and then the app after its server, again and again' -Skip:(-not $IsWindows) {
    AfterEach { Stop-Apps }
    It 'seven rounds' {
        foreach ($round in 1..7) {
            $tl = [datetime]::UtcNow
        foreach ($kind in 'real', 'twin') {
            $standin = New-StandIn -Name "so-$round-$kind" -Config @{ on_close = 'running' }
            $app = $(if ($kind -ceq 'real') { Start-App -Kind real -Stamp $standin.Dir } else { Start-App -Kind twin -Stamp $standin.Dir -Only 'ended-at-sign-out' })
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $app -Pattern '^page loaded'
            $handle = Get-AppHandle -App $app
            Close-AppWindow -App $app
            Push-AppElement -App $app -Name ([string] $Data.app.close.leave)
            $null = Wait-AppLog -App $app -Pattern '^window closed, the work goes on'
            Send-StandIn -StandIn $standin -What 'go-end-at-close'
            $null = Wait-StandInDid -StandIn $standin -Pattern '^armed$'
            Send-AppMessage -App $app -Handle $handle -Message 0x0011 | Should -Be 1 -Because 'the run has ended, so nothing holds the sign-out back'
            $null = Wait-StandInDid -StandIn $standin -Pattern '^said-ended-at-close$'
            $null = Wait-AppLog -App $app -Pattern '^shutdown: nothing runs, allowed'
            Test-WindowVisible -Handle $handle | Should -BeFalse
            $null = Send-AppMessage -App $app -Handle $handle -Message 0x0016 -W 0   # the sign-out was cancelled
            if ($kind -ceq 'real') {
                $null = Wait-AppLog -App $app -Pattern '^shutdown cancelled: the run has ended behind a closed window'
                $null = Wait-AppLog -App $app -Pattern '^notice: ended ok' -Seconds 30
                Get-AppLogCount -App $app -Pattern '^notice: ' | Should -Be 1 -Because 'the sentence is shown once'
                Wait-Gone -Id $app.Id -Seconds 60 | Should -BeTrue
                $app.Process.ExitCode | Should -Be 0
                Get-AppLogCount -App $app -Pattern '^server started pid=' | Should -Be 1 -Because 'no server starts behind a closed window'
            } else {
                $null = Wait-AppLog -App $app -Pattern '^shutdown cancelled: the server starts again'
                $null = Wait-AppLog -App $app -Pattern '^server started pid=' -Count 2
                Start-Sleep -Seconds ([int] $Data.shell.notice_seconds + 4)
                Test-Alive -Id $app.Id | Should -BeTrue -Because 'today''s code stays, with the icon that says Stamp is working'
                Test-WindowVisible -Handle $handle | Should -BeFalse
                Get-AppLogCount -App $app -Pattern '^notice: ' | Should -Be 0
            }
            Stop-Apps
        }
            Write-Host ('MEASURE {0} L2={1:0.0}' -f $round, ([datetime]::UtcNow - $tl).TotalSeconds)
            foreach ($leg in $(if ($round % 2) { 'none', 'whole-twin', 'errors-join' } else { 'errors-join', 'whole-twin', 'none' })) {
                $there = @(Get-Process -Name 'Stamp', 'pwsh', 'msedgewebview2' -ErrorAction SilentlyContinue | Group-Object Name | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ','
                $load = (Get-CimInstance -ClassName Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
                $standin = New-StandIn -Name "m-$round-$leg" -Config @{ child_seconds = 180 }
                $t0 = [datetime]::UtcNow
                $app = $(if ($leg -ceq 'whole-twin') { Start-App -Kind twin -Stamp $standin.Dir } else { Start-App -Kind twin -Stamp $standin.Dir -Only $leg })
                Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
                $tp = [datetime]::UtcNow
                $null = Wait-AppLog -App $app -Pattern '^page loaded'
                $child = [int] ((Wait-StandInDid -StandIn $standin -Pattern '^child:\d+$') -replace '^child:', '')
                $server = Get-ServerId -App $app
                $t1 = [datetime]::UtcNow
                Close-AppWindow -App $app
                $null = Wait-StandInDid -StandIn $standin -Pattern '^close$'
                $gone = Wait-Gone -Id $server -Seconds 60
                $t2 = [datetime]::UtcNow
                $said = $(if ($leg -ceq 'whole-twin') { "still there: $(-not (Wait-Gone -Id $app.Id -Seconds 15))" } else { (Get-AppEnd -App $app -ServerEnd $t2 -Seconds 15).Said })
                $t3 = [datetime]::UtcNow
                Stop-Process -Id $child -Force -ErrorAction SilentlyContinue
                Stop-Apps
                Write-Host ('MEASURE {0} {1} [{2} load={3}] pressed={4:0.0} page={5:0.0} servergone={6}:{7:0.0} watched={8:0.0} cleanup={9:0.0} {10}' -f $round, $leg, $there, $load, ($tp - $t0).TotalSeconds, ($t1 - $tp).TotalSeconds, $gone, ($t2 - $t1).TotalSeconds, ($t3 - $t2).TotalSeconds, ([datetime]::UtcNow - $t3).TotalSeconds, $said)
            }
        }
    }
}
