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
        # lines with theirs. After 15 seconds it also looks at what the app waits for and what keeps the machine busy; it
        # waits -Seconds altogether, and a minute more, so that the line says whether a late app was slow or stayed.
        param($App, [datetime] $ServerEnd, [int] $Seconds)
        $said = [System.Collections.Generic.List[string]]::new()
        $inTime = Wait-Gone -Id $App.Id -Seconds 15
        if (-not $inTime) {
            $p = Get-Process -Id $App.Id -ErrorAction SilentlyContinue
            $waits = @(if ($null -ne $p) { $p.Threads | Group-Object -Property WaitReason | ForEach-Object { "$($_.Name)=$($_.Count)" } }) -join ', '
            $below = @(Get-Children -Id $App.Id | ForEach-Object Name | Group-Object | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ', '
            $before = @{}; foreach ($x in @(Get-Process)) { $before[$x.Id] = [double] $x.CPU }
            Start-Sleep -Seconds 2
            $busy = @(Get-Process | Where-Object { $before.ContainsKey($_.Id) } | ForEach-Object { [pscustomobject]@{ Name = $_.ProcessName; Used = [double] $_.CPU - $before[$_.Id] } } | Sort-Object -Property Used -Descending | Select-Object -First 4 | ForEach-Object { '{0} {1:0.0}' -f $_.Name, $_.Used }) -join ', '
            $said.Add("not gone after 15 seconds (its threads: $waits; below it: $below; seconds of processor in the next 2: $busy)")
            $inTime = Wait-Gone -Id $App.Id -Seconds ([math]::Max(0, $Seconds - 17))
        }
        $gone = $inTime -or (Wait-Gone -Id $App.Id -Seconds 60)
        $said.Add($(if ($gone) { 'gone {0:0.0} s after the server' -f ([datetime]::UtcNow - $ServerEnd).TotalSeconds } else { "still there $($Seconds + 60) seconds after the server" }))
        foreach ($line in @(Get-Content -LiteralPath $App.Log -ErrorAction SilentlyContinue | Select-Object -Last 8)) {
            $at, $words = $line -split ' ', 2
            $said.Add(('{0:+0.0;-0.0;0.0} s {1}' -f [math]::Round(([datetimeoffset]::Parse($at).UtcDateTime - $ServerEnd).TotalSeconds, 1), $words))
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
        # A folder that looks like a stamp to the app: this checkout's data/ui.json, data/folder.json (the running mark's
        # name: without it the app does not start) and icon, and a server of the test's own
        # that speaks the lines of ui.ps1 -App. What it does is in standin.json; what happened is in the folder 'out'.
        param([string] $Name, [hashtable] $Config = @{})
        $dir = Join-Path $TestDrive "standin-$Name"; $out = Join-Path $dir 'out'
        foreach ($d in (Join-Path $dir 'data'), (Join-Path $dir 'ui'), $out) { $null = New-Item -ItemType Directory -Path $d -Force }
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'data' 'ui.json') -Destination (Join-Path $dir 'data' 'ui.json')
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'data' 'folder.json') -Destination (Join-Path $dir 'data' 'folder.json')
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
        foreach ($k in 'start', 'dialog', 'menu', 'starting', 'ended', 'earlier', 'no_webview', 'no_page', 'tray', 'look') { $Data.shell.ContainsKey($k) | Should -BeTrue -Because $k }
        ($Data.shell | ConvertTo-Json -Depth 8) | Should -Not -Match '(?i)\bsecure\b|\bcompliant\b|\bcertified\b'
        [string] $Data.shell.ended.details_caution | Should -Match 'tenant names'
        [string] $Data.shell.start.readme | Should -Match '^https://github\.com/.+#readme$'
        [string] $Data.shell.no_webview.address | Should -Match '^https://developer\.microsoft\.com/'
    }
    It 'the look of the plain windows is data: white ground, text no smaller than the page''s, the sentence larger than the buttons, and no colour or size in the code' {
        $l = $Data.shell.look
        [string] $l.ground | Should -Be '#ffffff'
        $css = Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' 'ui.css') -Raw
        $pageText = [int] [regex]::Match($css, '(?m)^\s*font-size: (\d+)px').Groups[1].Value
        $pageText | Should -BeGreaterThan 0
        foreach ($k in 'text_px', 'button_px', 'sentence_px') { [int] $l[$k] | Should -BeGreaterOrEqual $pageText -Because "$k is no smaller than the page's normal text" }
        [int] $l.sentence_px | Should -BeGreaterThan ([int] $l.button_px)
        # The page's own colours (ui/ui.css, the light theme), so the plain windows and the page are one look.
        foreach ($pair in @(@('ink', 'ink'), @('accent', 'accent'), @('accent_ink', 'accent-ink'))) { [string] $l[$pair[0]] | Should -Be ([regex]::Match($css, "--$($pair[1]): (#[0-9a-f]{6});").Groups[1].Value) }
        $code = (@(Get-AppCode) | ForEach-Object Text) -join "`n"
        $code | Should -Not -Match '#[0-9a-fA-F]{6}\b|\bColor\.(?!FromArgb\(255, \(rgb >> 16\))[A-Z]' -Because 'no colour of ours stands in the code'
        [regex]::Matches($code, 'new Font\(').Count | Should -Be 2 -Because 'the one place that makes a font from data''s size, and its fallback family'
    }
    It 'P2: the README''s address on the first window is a link that goes through the one function that opens an address (https only, from data)' {
        $form = Get-Content -LiteralPath (Join-Path $AppDir 'MainForm.cs') -Raw
        $form | Should -Match 'LinkLabel fourth'
        $form | Should -Match 'fourth\.LinkClicked \+= \(_, _\) => Later\(\(\) => OpenAddress\(words\.Text\("shell", "start", "readme"\)\)\);'
    }
    It 'R1: the app starts ui.ps1 and nothing else: no verb, no Graph, no ARM, no Terraform, no HTTP client of its own' {
        $code = (@(Get-AppCode) | ForEach-Object Text) -join "`n"
        $code | Should -Not -Match '(?i)stamp\.ps1|terraform|graph\.microsoft|management\.azure|HttpClient|WebRequest|Sockets'
        [regex]::Matches($code, 'Process\.Start\(').Count | Should -Be 2 -Because 'the server, and Microsoft''s download page when WebView2 is missing'
        $code | Should -Match '"ui\.ps1"'
        $code | Should -Match 'UriSchemeHttps'
    }
    It 'C4: the version in the menu is read where the stamp reads it: the build file''s name is data''s, .git comes first, and the words are data''s' {
        $files = Get-Content -LiteralPath (Join-Path $AppDir 'Files.cs') -Raw
        $files | Should -Match ('public const string BuildFile = "' + [regex]::Escape([string] (Get-StampData 'folder').build.file) + '";')
        $files | Should -Match 'Directory\.Exists\(git\) \|\| File\.Exists\(git\) \? "" : Read\('
        (Get-Content -LiteralPath (Join-Path $AppDir 'MainForm.cs') -Raw) | Should -Match 'words\.Text\("shell", "menu", "version"\)\.Replace\("\{version\}", number\)'
        [string] $Data.shell.menu.version | Should -Match '\{version\}'
    }
    It 'C5: what the shipped PowerShell and WebView2 would send by themselves and have a switch for is off: the names are data''s, the code sets them (twin: a copy without the line is found)' {
        $values = $Data.shell.server_environment.values
        [string] $values.POWERSHELL_TELEMETRY_OPTOUT | Should -BeExactly '1'
        [string] $values.POWERSHELL_UPDATECHECK | Should -BeExactly 'Off'
        $line = 'foreach (var (name, value) in words.Pairs("shell", "server_environment", "values")) { info.Environment[name] = value; }'
        $server = Get-Content -LiteralPath (Join-Path $AppDir 'Server.cs') -Raw
        $server.Contains($line) | Should -BeTrue
        $server.Replace($line, '').Contains('info.Environment[name]') | Should -BeFalse -Because 'twin: without that line the server''s environment is not set'
        $rules = Get-Content -LiteralPath (Join-Path $AppDir 'WebRules.cs') -Raw
        $rules | Should -Match 'IsCustomCrashReportingEnabled = true'
        $rules | Should -Match 's\.IsReputationCheckingRequired = false;'
        (Get-Content -LiteralPath (Join-Path $AppDir 'MainForm.cs') -Raw) | Should -Match 'CreateAsync\(null, folder, Twin\.On \? null : WebRules\.Options\(\)\)'
    }
    It 'B6: the app puts its children in no job object, and B5: it adds no script, no host object and no web message' {
        $code = (@(Get-AppCode) | ForEach-Object Text) -join "`n"
        $code | Should -Not -Match '(?i)JobObject'
        $code | Should -Not -Match 'AddScriptToExecuteOnDocumentCreated|ExecuteScript|AddHostObjectToScript|PostWebMessage|WebMessageReceived'
    }
    It 'O3: the end waits for the error lines only when the server never gave its address (twin: the same code without that condition is found)' {
        $server = Get-Content -LiteralPath (Join-Path $AppDir 'Server.cs') -Raw
        $waits = { param([string] $Code) @([regex]::Matches($Code, '(?m)^.*\berrors\.Join\(.*$') | ForEach-Object { $_.Value.Trim() }) }
        $found = @(& $waits $server)
        $found.Count | Should -Be 1
        $found[0] | Should -Match '^if \(!addressGiven\) \{ errors\.Join\(' -Because 'a program below the server can hold the error pipe too, and then every normal close would wait for nothing'
        @(& $waits $server.Replace('if (!addressGiven) { errors.Join(', 'errors.Join('))[0] | Should -Not -Match 'addressGiven'
        [regex]::Matches($server, 'addressGiven = true;').Count | Should -Be 1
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

Describe 'O4: under -App a state folder without its whole path is refused before any folder is made' {
    BeforeAll {
        function Start-OwnedServer {
            # ui.ps1 -App with a values file of the test's own, started in a folder of its own as the app starts it. No verb
            # runs and nothing is looked up: the look for a new version is off, and the Azure CLI's folder is empty.
            param([string] $Name, [string] $StateDir)
            $dir = Join-Path $TestDrive $Name; $cwd = Join-Path $dir 'started-here'; $empty = Join-Path $dir 'no-azure'
            foreach ($d in $cwd, $empty) { $null = New-Item -ItemType Directory -Path $d -Force }
            $values = Join-Path $dir 'values.json'
            @{ state_dir = $StateDir; check_for_new_version = $false } | ConvertTo-Json | Set-Content -LiteralPath $values
            $si = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            $si.UseShellExecute = $false; $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.CreateNoWindow = $true
            $si.WorkingDirectory = $cwd
            foreach ($a in '-NoProfile', '-NonInteractive', '-File', (Join-Path $RepoRoot 'ui.ps1'), '-App', '-Values', $values) { $si.ArgumentList.Add($a) }
            foreach ($k in 'STAMP_FAKE_CLIENTS', 'STAMP_FAKE_STATE_DIR') { $null = $si.Environment.Remove($k) }
            $si.Environment['AZURE_CONFIG_DIR'] = $empty
            $p = [System.Diagnostics.Process]::Start($si)
            return [pscustomobject]@{ Process = $p; Cwd = $cwd; Dir = $dir; Errors = $p.StandardError.ReadToEndAsync() }
        }
        function Read-OwnedLines {
            # The server's lines until one matches, the server ends, or the time is over.
            param($Server, [string] $Until, [int] $Seconds = 90)
            $lines = [System.Collections.Generic.List[string]]::new(); $deadline = [datetime]::UtcNow.AddSeconds($Seconds)
            $pending = $Server.Process.StandardOutput.ReadLineAsync()
            while ([datetime]::UtcNow -lt $deadline) {
                if (-not $pending.Wait(200)) { continue }
                if ($null -eq $pending.Result) { break }
                $lines.Add([string] $pending.Result)
                if ($pending.Result -match $Until) { break }
                $pending = $Server.Process.StandardOutput.ReadLineAsync()
            }
            return , @($lines.ToArray())
        }
    }
    It 'a relative state_dir is refused by name, with the row in data, and no folder is made' {
        $server = Start-OwnedServer -Name 'relative' -StateDir 'state-here'
        try {
            $lines = Read-OwnedLines -Server $server -Until '^refused '
            $server.Process.WaitForExit(60000) | Should -BeTrue -Because "the server refuses and ends. It wrote: $($lines -join ' | ')"
            $server.Process.ExitCode | Should -Be 2
            $lines | Should -Contain 'refused {"name":"state-dir-not-full"}'
            @($lines | Where-Object { $_ -match '^http://' }) | Should -BeNullOrEmpty
            Test-Path -LiteralPath (Join-Path $server.Cwd 'state-here') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $RepoRoot 'state-here') | Should -BeFalse
            @(Get-ChildItem -LiteralPath $server.Cwd -Force).Count | Should -Be 0
        } finally { if (-not $server.Process.HasExited) { $server.Process.Kill($true) } }
        $row = $Data.refusals.known.'state-dir-not-full'
        [string] $row.next | Should -Be 'Write the whole path of the state folder into the values file, then start again.'
        [string] $row.message | Should -Not -BeNullOrEmpty
    }
    It 'twin: the same values file with the whole path starts, and plain ui.ps1 code is not asked for one' {
        $state = Join-Path $TestDrive 'full' 'state'
        $server = Start-OwnedServer -Name 'full' -StateDir $state
        try {
            $lines = Read-OwnedLines -Server $server -Until '^http://127\.0\.0\.1:\d+/\?t=\S+$'
            @($lines | Where-Object { $_ -match '^http://127\.0\.0\.1:\d+/\?t=\S+$' }).Count | Should -Be 1 -Because "the server starts. It wrote: $($lines -join ' | ')"
            Test-Path -LiteralPath (Join-Path $state 'ui') | Should -BeTrue
            $server.Process.StandardInput.WriteLine('close'); $server.Process.StandardInput.Flush()
            $server.Process.WaitForExit(60000) | Should -BeTrue
            $server.Process.ExitCode | Should -Be 0
        } finally { if (-not $server.Process.HasExited) { $server.Process.Kill($true) } }
        # The check is under -App only: it stands in Start-UiServer behind that switch, and New-UiSession takes a relative path as before.
        $text = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'ui' 'Server.ps1') -Raw
        [regex]::Matches($text, "state-dir-not-full").Count | Should -Be 1
        $text | Should -Match 'if \(\$App -and -not \[System\.IO\.Path\]::IsPathFullyQualified\('
    }
}

Describe 'The real program on Windows' -Skip:(-not $IsWindows -or [bool] $env:STAMP_APP_FOLDER) {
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
        # P2: the address is a link (it is not pressed here: that would open the test machine's browser).
        $link = [System.Windows.Automation.AndCondition]::new([System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, [string] $Data.shell.start.readme), [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Hyperlink))
        (Get-AppWindow -App $app).FindFirst([System.Windows.Automation.TreeScope]::Subtree, $link) | Should -Not -BeNullOrEmpty -Because 'the address is a link'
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

    It 'a stamp without data/folder.json: the app says so in data''s words and starts nothing (twin: the same folder with the file starts)' {
        $stand = New-StandIn -Name 'no-folder-file'
        $file = Join-Path $stand.Dir 'data' 'folder.json'
        $app = Start-App -Stamp $stand.Dir
        $null = Wait-AppLog -App $app -Pattern '^window shown'
        Stop-Apps
        Remove-Item -LiteralPath $file
        $app = Start-App -Stamp $stand.Dir
        $null = Find-AppElement -App $app -Name ([string] $Data.shell.no_folder_file)
        Push-AppElement -App $app -Name 'OK'
        Wait-Gone -Id $app.Id | Should -BeTrue
        $app.Process.ExitCode | Should -Be 2
        Get-AppLog -App $app | Should -Be @('running mark refused')
    }

    It 'B3, B5: practice mode starts the hidden server and shows the page; WebView2 says of itself: <name> is <value>' -ForEach @(
        @{ name = 'private'; value = 'True' }, @{ name = 'devtools'; value = 'False' }, @{ name = 'contextmenu'; value = 'False' }, @{ name = 'statusbar'; value = 'False' },
        @{ name = 'passwords'; value = 'False'; default = $true }, @{ name = 'autofill'; value = 'False' }, @{ name = 'hostobjects'; value = 'False' }, @{ name = 'webmessage'; value = 'False' }, @{ name = 'smartscreen'; value = 'False' }
    ) {
        if (-not $PracticeLine) {
            $app = Start-App
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $script:PracticeLine = Wait-AppLog -App $app -Pattern '^webview2 made: '
            $null = Wait-AppLog -App $app -Pattern '^page loaded'
            $null = Wait-PageOpen -App $app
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
        # The question has the page's look, and "Keep the window", the default, is the filled button.
        $l = $Data.shell.look
        $null = Wait-AppLog -App $app -Pattern ("^look: choice ground=$(([string] $l.ground).TrimStart('#')) .* main=$(([string] $l.accent).TrimStart('#'))/$(([string] $l.accent_ink).TrimStart('#')) second=$(([string] $l.ground).TrimStart('#'))/$(([string] $l.accent).TrimStart('#')) ")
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
        $below = @(Get-Children -Id $app.Id | Where-Object Id -NE $server)
        @($below | ForEach-Object Name) | Should -Contain 'msedgewebview2'
        Stop-Process -Id $app.Id -Force   # the app alone, never its tree
        Wait-Gone -Id $app.Id | Should -BeTrue
        Test-Alive -Id $server | Should -BeTrue -Because 'the server is in no job object that ends it with the app'
        Wait-Gone -Id $server -Seconds 420 | Should -BeTrue
        @(Get-Outliving -Children $below -Ended $app.Process.ExitTime) | Should -BeNullOrEmpty -Because 'the app is gone: nothing of it stays'
        $world = @(Get-ChildItem -LiteralPath $app.Temp -Directory -Filter 'stamp-practice-*')
        $world.Count | Should -Be 1
        $state = Join-Path $world[0].FullName 'state'
        $records = @(Get-ChildItem -LiteralPath (Join-Path $state 'readback') -Filter 'readback-apply-*.json')
        $records.Count | Should -Be 1
        (Get-Content -LiteralPath $records[0].FullName -Raw | ConvertFrom-Json -AsHashtable -Depth 32).result | Should -Be 'ok'
        foreach ($f in @(Get-ChildItem -LiteralPath $state -Recurse -File -Filter '*.lock')) { { ([System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)).Dispose() } | Should -Not -Throw }
    }

    It 'B6: WebView2 ends with an app that is ended from outside, eight times in a row (the output says after how long)' {
        $outliving = @(foreach ($n in 1..8) {
                $standin = New-StandIn -Name "ended-$n"
                $app = Start-App -Stamp $standin.Dir
                Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
                $null = Wait-AppLog -App $app -Pattern '^page loaded'
                $view = @(Get-Children -Id $app.Id | Where-Object Name -CEQ 'msedgewebview2')
                $view.Count | Should -Be 1
                Stop-Process -Id $app.Id -Force
                $app.Process.WaitForExit(30000) | Should -BeTrue
                Get-Outliving -Children $view -Ended $app.Process.ExitTime
            })
        $outliving | Should -BeNullOrEmpty -Because 'an app that was ended leaves no WebView2 behind'
    }

    It 'B6: Windows asks whether it may sign out: with nothing running the app says yes and, when the shutdown is cancelled, starts the server again without a word; during a run it asks Windows to wait' {
        $app = Start-App -DelayMs 1500
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        $null = Wait-PageOpen -App $app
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
        $null = Wait-PageOpen -App $app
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
        # P1: the tries are silent: the sentence does not change every three seconds.
        Get-AppLogCount -App $app -Pattern '^screen: starting' | Should -Be 1
        Stop-Apps
        $standin = New-StandIn -Name 'earlier-twin' -Config @{ refuse_first = 2 }
        $twin = Start-App -Kind twin -Stamp $standin.Dir
        Push-AppElement -App $twin -Name ([string] $Data.shell.start.practice)
        $null = Wait-AppLog -App $twin -Pattern '^page loaded'
        Get-AppLogCount -App $twin -Pattern '^screen: starting' | Should -Be 3 -Because 'the twin says it again at every try'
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
        $started = Get-AppLogCount -App $app -Pattern '^server started'   # the same folder, so the same log: one start so far
        $again = Start-App -Stamp $standin.Dir -DataDir $dir
        $null = Wait-AppLog -App $again -Pattern '^screen: start$'
        Get-AppLogCount -App $again -Pattern '^server started' | Should -Be $started
        $started | Should -Be 1
    }

    It 'B5: a page that tries it is refused a new window, a download, a place''s permission, a frame from elsewhere and a navigation elsewhere, and stays where it is' {
        $standin = New-StandIn -Name 'hostile' -Config @{ page = 'hostile' }
        $app = Start-App -Stamp $standin.Dir
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        $null = Wait-StandInDid -StandIn $standin -Pattern '^still-here$' -Seconds 120
        $did = @(Get-StandInDid -StandIn $standin)
        Write-Host ("B5 page noted: " + ($did -join ' | '))
        Write-Host ("B5 app refused: " + ((Get-AppLog -App $app | Where-Object { $_ -like 'refused:*' }) -join ' | '))
        foreach ($line in 'refused: new window', 'refused: download', 'refused: permission Geolocation', 'refused: frame navigation', 'refused: navigation', 'refused: request elsewhere') { Get-AppLogCount -App $app -Pattern "^$line$" | Should -BeGreaterThan 0 -Because $line }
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

    It 'F2 twin: a picture of a page without the practice banner is refused, and nothing is written' {
        $standin = New-StandIn -Name 'no-banner'
        $app = Start-App -Stamp $standin.Dir
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        $null = Wait-AppLog -App $app -Pattern '^page loaded'
        $null = Find-AppElement -App $app -Id 'sentence'
        { Save-AppPicture -App $app -Name 'x-no-banner' } | Should -Throw -ExpectedMessage '*practice banner*'
        { Save-AppPicture -App $app -Name '1-first-start' } | Should -Throw -ExpectedMessage '*a page is shown*' -Because 'the exception for a plain window does not let a page through'
        Test-Path -LiteralPath (Join-Path $Pictures 'x-no-banner.png') | Should -BeFalse
    }

    It 'the plain windows look like the page, and the colours and sizes are data''s: change data, and the window follows' {
        $l = $Data.shell.look
        $hex = { param([string] $c) $c.TrimStart('#') }
        $app = Start-App
        $line = Wait-AppLog -App $app -Pattern '^look: ground='
        $line | Should -Be ("look: ground=$(& $hex $l.ground) ink=$(& $hex $l.ink) sentence=$([int] $l.sentence_px) button=$([int] $l.button_px) main=$(& $hex $l.accent)/$(& $hex $l.accent_ink) second=$(& $hex $l.ground)/$(& $hex $l.accent) highcontrast=False text=$([int] $l.text_px) details=$([int] $l.text_px)/$(& $hex $l.ground)")
        Stop-Apps
        $standin = New-StandIn -Name 'look'
        $file = Join-Path $standin.Dir 'data' 'ui.json'
        $text = Get-Content -LiteralPath $file -Raw
        $changed = $text.Replace('"ground": "#ffffff"', '"ground": "#fff0f0"').Replace('"accent": "#1f5fbf"', '"accent": "#205020"').Replace('"sentence_px": 26', '"sentence_px": 30')
        $changed | Should -Not -Be $text
        Set-Content -LiteralPath $file -Value $changed
        $other = Start-App -Stamp $standin.Dir
        (Wait-AppLog -App $other -Pattern '^look: ground=') | Should -Match '^look: ground=fff0f0 .* sentence=30 .* main=205020/ffffff second=fff0f0/205020 .* details=18/fff0f0$'
    }

    It 'O4: the refusal state-dir-not-full is shown on the screen "ended" in data''s words' {
        $standin = New-StandIn -Name 'not-full' -Config @{ refuse_first = 1; refuse_name = 'state-dir-not-full' }
        $app = Start-App -Stamp $standin.Dir
        Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
        $null = Wait-AppLog -App $app -Pattern '^screen: ended'
        $row = $Data.refusals.known.'state-dir-not-full'
        $null = Find-AppElement -App $app -Name "$([string] $row.message) $([string] $row.next)"
    }

    It 'F1, O2: <what> while the window asks whether it may close, then "leave": <then> (twin: the window goes and nobody is told)' -ForEach @(
        @{ what = 'the run ends'; go = 'go-ended'; said = '^said-ended$'; then = 'the app says how it ended, and ends' },
        @{ what = 'the run asks something'; go = 'go-question'; said = '^said-question$'; then = 'the icon shows the question''s sentence' },
        @{ what = 'the server ends'; go = 'go-exit'; said = '^ends-by-itself$'; then = 'the window stays and says that Stamp has stopped' }
    ) {
        foreach ($kind in 'real', 'twin') {
            $standin = New-StandIn -Name "asks-$go-$kind" -Config @{ on_close = 'running' }
            $app = Start-App -Kind $kind -Stamp $standin.Dir
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $app -Pattern '^page loaded'
            Close-AppWindow -App $app
            $null = Find-AppElement -App $app -Name ([string] $Data.app.close.sentence)
            Send-StandIn -StandIn $standin -What $go
            $null = Wait-StandInDid -StandIn $standin -Pattern $said
            if ($go -ceq 'go-exit') { $null = Wait-AppLog -App $app -Pattern '^server ended' } else { Start-Sleep -Milliseconds 1500 }   # the line has arrived while the question stands
            Push-AppElement -App $app -Name ([string] $Data.app.close.leave)
            if ($go -ceq 'go-ended') {
                $null = Wait-AppLog -App $app -Pattern '^window closed, the work goes on'
                if ($kind -ceq 'real') {
                    $null = Wait-AppLog -App $app -Pattern '^notice: ended ok' -Seconds 30
                    Wait-Gone -Id $app.Id -Seconds 60 | Should -BeTrue
                    $app.Process.ExitCode | Should -Be 0
                    @(Get-StandInDid -StandIn $standin | Where-Object { $_ -ceq 'close' }).Count | Should -Be 2 -Because 'the first close asked, the second followed the run''s end; none was sent to find out'
                } else {
                    Start-Sleep -Seconds 12
                    Get-AppLogCount -App $app -Pattern '^notice: ' | Should -Be 0
                    Test-Alive -Id $app.Id | Should -BeTrue -Because 'the twin stays for ever, with nothing running'
                    Get-AppWindow -App $app -Optional | Should -BeNullOrEmpty
                }
            } elseif ($go -ceq 'go-question') {
                $null = Wait-AppLog -App $app -Pattern '^window closed, the work goes on'
                if ($kind -ceq 'real') { $null = Wait-AppLog -App $app -Pattern '^notice: question' -Seconds 30 }
                else { Start-Sleep -Seconds 6; Get-AppLogCount -App $app -Pattern '^notice: ' | Should -Be 0 }
                Test-Alive -Id $app.Id | Should -BeTrue
                @(Get-StandInDid -StandIn $standin | Where-Object { $_ -ceq 'close' }).Count | Should -Be 1 -Because 'a second close would answer the question with no'
            } else {
                if ($kind -ceq 'real') {
                    $null = Wait-AppLog -App $app -Pattern '^window kept: the server has ended'
                    Get-AppWindow -App $app -Optional | Should -Not -BeNullOrEmpty
                    $null = Find-AppElement -App $app -Name ([string] $Data.shell.ended.sentence)
                    Get-AppLogCount -App $app -Pattern '^window closed, the work goes on' | Should -Be 0
                } else {
                    $null = Wait-AppLog -App $app -Pattern '^window closed, the work goes on'
                    Start-Sleep -Seconds 2
                    Get-AppWindow -App $app -Optional | Should -BeNullOrEmpty -Because 'the twin''s window goes, and there is no server any more'
                }
            }
            Stop-Apps
        }
    }

    It 'F3: a second start while the sentence about the run''s end stands brings the window back and starts the server again (twin: nothing happens, and the app ends)' {
        foreach ($kind in 'real', 'twin') {
            $standin = New-StandIn -Name "comes-back-$kind" -Config @{ on_close = 'running' }
            $app = Start-App -Kind $kind -Stamp $standin.Dir
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $app -Pattern '^page loaded'
            Close-AppWindow -App $app
            Push-AppElement -App $app -Name ([string] $Data.app.close.leave)
            $null = Wait-AppLog -App $app -Pattern '^window closed, the work goes on'
            Send-StandIn -StandIn $standin -What 'go-ended'
            $null = Wait-AppLog -App $app -Pattern '^notice: ended ok'
            $null = Wait-AppLog -App $app -Pattern '^the app ends after the sentence'
            [int] $Data.shell.notice_seconds | Should -BeGreaterOrEqual 8
            (Start-App -Kind $kind -Again -DataDir $app.DataDir).Process.WaitForExit(30000) | Should -BeTrue
            if ($kind -ceq 'real') {
                $null = Wait-AppLog -App $app -Pattern '^the end is cancelled, the server starts again'
                $null = Wait-AppLog -App $app -Pattern '^server started pid=' -Count 2
                $null = Wait-AppLog -App $app -Pattern '^page loaded' -Count 2
                Get-AppWindow -App $app -Optional | Should -Not -BeNullOrEmpty
                Start-Sleep -Seconds ([int] $Data.shell.notice_seconds + 2)
                Test-Alive -Id $app.Id | Should -BeTrue -Because 'the end was cancelled, not put off'
            } else {
                Wait-Gone -Id $app.Id -Seconds 40 | Should -BeTrue
                Get-AppLogCount -App $app -Pattern '^server started pid=' | Should -Be 1
            }
            Stop-Apps
        }
    }

    It 'O1: Windows asks whether it may sign out while the window is closed during a run: the window is shown first, then the answer is no (twin: no, with no window to be seen); the app is asked before its children' {
        foreach ($kind in 'real', 'twin') {
            $standin = New-StandIn -Name "closed-shutdown-$kind" -Config @{ on_close = 'running' }
            $app = Start-App -Kind $kind -Stamp $standin.Dir
            # The level is read back by the app with GetProcessShutdownParameters: 0x3FF, before the server and the run at 0x280.
            (Wait-AppLog -App $app -Pattern '^shutdown level=') | Should -Match $(if ($kind -ceq 'real') { '^shutdown level=3ff flags=0$' } else { '^shutdown level=280 ' })
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $app -Pattern '^page loaded'
            $handle = Get-AppHandle -App $app
            Close-AppWindow -App $app
            Push-AppElement -App $app -Name ([string] $Data.app.close.leave)
            $null = Wait-AppLog -App $app -Pattern '^window closed, the work goes on'
            Test-WindowVisible -Handle $handle | Should -BeFalse
            Send-AppMessage -App $app -Handle $handle -Message 0x0011 | Should -Be 0
            $visible = Test-WindowVisible -Handle $handle   # at that moment: the answer has just come back
            $null = Wait-AppLog -App $app -Pattern '^shutdown: something runs, Windows is asked to wait'
            if ($kind -ceq 'real') {
                $visible | Should -BeTrue -Because 'Windows lets only a program with a visible window hold a shutdown back'
                $log = @(Get-AppLog -App $app)
                $log.IndexOf('shutdown: the closed window is shown') | Should -BeGreaterThan 0
                $log.IndexOf('shutdown: the closed window is shown') | Should -BeLessThan $log.IndexOf('shutdown: something runs, Windows is asked to wait')
            } else {
                $visible | Should -BeFalse -Because 'the twin answers no with no window to be seen; Windows would end it at that answer'
            }
            $null = Send-AppMessage -App $app -Handle $handle -Message 0x0016 -W 0
            Test-Alive -Id (Get-ServerId -App $app) | Should -BeTrue
            Stop-Apps
        }
        # What this machine can't show: that Windows then really waits for the run. Nobody signs out here. For the owner's eyes.
        Write-Host 'O1 NOT PROVEN HERE: that Windows really waits after this answer; the test sends the question Windows would send.'
    }

    It 'L1: the server writes "running" and "ended" in one go: after "leave" the app says how the run ended, and ends (twin, today''s code: the line is lost, and the app stays for ever with nothing running)' {
        foreach ($kind in 'real', 'twin') {
            $standin = New-StandIn -Name "one-go-$kind" -Config @{ on_close = 'running-ended' }
            $app = $(if ($kind -ceq 'real') { Start-App -Kind real -Stamp $standin.Dir } else { Start-App -Kind twin -Stamp $standin.Dir -Only 'asks-early' })
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $app -Pattern '^page loaded'
            Close-AppWindow -App $app
            $null = Wait-StandInDid -StandIn $standin -Pattern '^said-running-ended$'
            $null = Find-AppElement -App $app -Name ([string] $Data.app.close.sentence)
            Push-AppElement -App $app -Name ([string] $Data.app.close.leave)
            $null = Wait-AppLog -App $app -Pattern '^window closed, the work goes on'
            if ($kind -ceq 'real') {
                $null = Wait-AppLog -App $app -Pattern '^notice: ended ok' -Seconds 30
                Wait-Gone -Id $app.Id -Seconds 60 | Should -BeTrue
                $app.Process.ExitCode | Should -Be 0
                @(Get-StandInDid -StandIn $standin | Where-Object { $_ -ceq 'close' }).Count | Should -Be 2 -Because 'the first close asked, the second followed the run''s end'
            } else {
                Start-Sleep -Seconds 12
                Get-AppLogCount -App $app -Pattern '^notice: ' | Should -Be 0
                Test-Alive -Id $app.Id | Should -BeTrue -Because 'today''s code never hears that the run ended'
                Get-AppWindow -App $app -Optional | Should -BeNullOrEmpty
            }
            Stop-Apps
        }
    }

    It 'L2: the run ends as Windows asks whether it may sign out, behind a closed window, and the sign-out is cancelled: the app says how the run ended and ends, and starts no server (twin, today''s code: a server starts behind the closed window and the app stays)' {
        foreach ($kind in 'real', 'twin') {
            $standin = New-StandIn -Name "sign-out-$kind" -Config @{ on_close = 'running' }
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
    }

    It 'O3: a program below the server that outlives it holds the output pipe open: the end of the process decides, and the app ends' {
        $results = @{}
        foreach ($kind in 'real', 'twin') {
            $standin = New-StandIn -Name "child-$kind" -Config @{ child_seconds = 180 }
            $app = Start-App -Kind $kind -Stamp $standin.Dir
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $app -Pattern '^page loaded'
            $child = [int] ((Wait-StandInDid -StandIn $standin -Pattern '^child:\d+$') -replace '^child:', '')
            try {
                Test-Alive -Id $child | Should -BeTrue
                $server = Get-ServerId -App $app
                Close-AppWindow -App $app
                $null = Wait-StandInDid -StandIn $standin -Pattern '^close$'
                Wait-Gone -Id $server -Seconds 30 | Should -BeTrue
                $serverEnd = [datetime]::UtcNow
                $firstLine = ([datetimeoffset]::Parse((@(Get-Content -LiteralPath $app.Log)[0] -split ' ', 2)[0]).UtcDateTime - $app.Process.StartTime.ToUniversalTime()).TotalSeconds
                if ($kind -ceq 'real') {
                    $end = Get-AppEnd -App $app -ServerEnd $serverEnd -Seconds 60
                    $results[$kind] = $end.InTime
                } else { $results[$kind] = Wait-Gone -Id $app.Id -Seconds 15 }
                Write-Host ('O3 {0}: its first log line {1:0.0} s after its start; {2}' -f $kind, $firstLine, $(if ($kind -ceq 'real') { $end.Said } else { "watched for {0:0.0} s after the server's end" -f ([datetime]::UtcNow - $serverEnd).TotalSeconds }))
                Test-Alive -Id $child | Should -BeTrue -Because 'the program below is still there, with the pipe'
            } finally { Stop-Process -Id $child -Force -ErrorAction SilentlyContinue }
            Stop-Apps
        }
        # What is proven is that the app ended while the program below still held the pipe (it lives for three minutes, and it
        # was seen alive after the app's end), not how fast: CI's Windows machines have a slow spell of up to half a minute.
        $results.real | Should -BeTrue -Because "the app has ended within a minute of the server's end. $($end.Said)"
        # The twin waits for the pipe's end, as the code before this fix did. If it ends in time too, the program below did
        # not hold the pipe on this machine, and the test above proves nothing here: it says so, in the run's output.
        if ($results.twin) { Write-Host 'O3 PROVES NOTHING ON THIS MACHINE: the twin, which waits for the pipe''s end, ended within 15 seconds too.' }
        else { Write-Host 'O3 twin: waiting for the pipe''s end, the app was still there 15 seconds after the server had ended.' }
    }

    It 'S1: a server that never answers close: closing again at once does nothing, closing again after data''s seconds ends the app, and the server finishes by itself (twin: the window can''t be closed)' {
        foreach ($kind in 'real', 'twin') {
            $standin = New-StandIn -Name "hangs-$kind" -Config @{ on_close = 'hang' }
            $app = Start-App -Kind $kind -Stamp $standin.Dir
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $app -Pattern '^page loaded'
            Close-AppWindow -App $app
            $null = Wait-StandInDid -StandIn $standin -Pattern '^close-not-answered$'
            Close-AppWindow -App $app
            Start-Sleep -Seconds 2
            Test-Alive -Id $app.Id | Should -BeTrue -Because 'the answer may still come'
            Start-Sleep -Seconds ([int] $Data.shell.close_wait_seconds)
            Close-AppWindow -App $app
            if ($kind -ceq 'real') {
                Wait-Gone -Id $app.Id -Seconds 30 | Should -BeTrue
                $app.Process.ExitCode | Should -Be 0
                $null = Wait-AppLog -App $app -Pattern '^close: the server did not answer, the app ends'
                $null = Wait-StandInDid -StandIn $standin -Pattern '^input-ended$'
                @(Get-StandInDid -StandIn $standin | Where-Object { $_ -ceq 'close' }).Count | Should -Be 1
            } else {
                Start-Sleep -Seconds 5
                Test-Alive -Id $app.Id | Should -BeTrue
            }
            Stop-Apps
        }
    }

    It 'S2: a WebView2 that is there and does not start gets its own sentence and "Start again", not "this PC does not have it" (twin: that sentence)' {
        foreach ($kind in 'real', 'twin') {
            $standin = New-StandIn -Name "no-page-$kind"
            $dir = Join-Path $TestDrive "no-page-data-$kind"; $null = New-Item -ItemType Directory -Path $dir -Force
            $inTheWay = Join-Path $dir 'webview'
            Set-Content -LiteralPath $inTheWay -Value 'a file where the folder of WebView2 has to be'
            $app = Start-App -Kind $kind -Stamp $standin.Dir -DataDir $dir
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $app -Pattern '^webview2 did not start: '
            if ($kind -ceq 'real') {
                $null = Wait-AppLog -App $app -Pattern '^screen: nopage'
                $null = Find-AppElement -App $app -Name ([string] $Data.shell.no_page.sentence)
                Find-AppElement -App $app -Name ([string] $Data.shell.no_webview.sentence) -Optional | Should -BeNullOrEmpty
                Get-AppLogCount -App $app -Pattern '^screen: nowebview' | Should -Be 0
                Remove-Item -LiteralPath $inTheWay
                Push-AppElement -App $app -Name ([string] $Data.shell.no_page.again)
                $null = Wait-AppLog -App $app -Pattern '^page loaded'
                @(Get-StandInDid -StandIn $standin | Where-Object { $_ -ceq 'new-address' }).Count | Should -Be 1
            } else {
                $null = Wait-AppLog -App $app -Pattern '^screen: nowebview'
                $null = Find-AppElement -App $app -Name ([string] $Data.shell.no_webview.sentence)
            }
            Stop-Apps
        }
    }

    It 'S3: a settings file that may not be read: the app starts without it (twin: it ends at the start without a word)' {
        foreach ($kind in 'real', 'twin') {
            $dir = Join-Path $TestDrive "settings-denied-$kind"; $null = New-Item -ItemType Directory -Path $dir -Force
            $file = Join-Path $dir 'settings.json'
            Set-Content -LiteralPath $file -Value '{}'
            $null = & icacls.exe $file /deny '*S-1-1-0:(R)'
            try {
                { [System.IO.File]::ReadAllText($file) } | Should -Throw -Because 'the file may not be read; otherwise this test proves nothing'
                $app = Start-App -Kind $kind -DataDir $dir
                if ($kind -ceq 'real') {
                    $null = Wait-AppLog -App $app -Pattern '^settings unreadable, started without'
                    $null = Wait-AppLog -App $app -Pattern '^screen: start$'
                    $null = Find-AppElement -App $app -Name ([string] $Data.shell.start.practice)
                } else {
                    $app.Process.WaitForExit(30000) | Should -BeTrue
                    $app.Process.ExitCode | Should -Not -Be 0
                    Get-AppLogCount -App $app -Pattern '^window made' | Should -Be 0
                }
                Stop-Apps
            } finally { $null = & icacls.exe $file /remove:d '*S-1-1-0' }
        }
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

    It 'C4: the menu names the version of the stamp beside the program (here a clone: its data/version.json)' {
        $app = Start-App
        Wait-AppLog -App $app -Pattern '^menu version: ' | Should -Be ('menu version: ' + (Get-StampVersion))
    }

    It 'PowerShell uses the same words under its default for a file Windows marked as coming from the internet, and the sentence names both causes (twin: the same file without the mark runs)' {
        $one = Join-Path $TestDrive 'marked.ps1'
        Set-Content -LiteralPath $one -Value "'ran'"
        $ask = { @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File $one 2>&1 | ForEach-Object { [string] $_ }) -join ' ' }
        (& $ask) | Should -BeExactly 'ran' -Because 'twin: without the mark an unsigned script runs under RemoteSigned'
        Set-Content -LiteralPath $one -Stream 'Zone.Identifier' -Value '[ZoneTransfer]', 'ZoneId=3'
        $says = & $ask
        Write-Host "a marked file under RemoteSigned: PowerShell said: $says"
        ($says -replace '\s+', ' ') | Should -Match ([regex]::Escape([string] $Data.shell.signed_only.said)) -Because 'the app can not tell the two causes apart by PowerShell''s words'
        [string] $Data.shell.signed_only.sentence | Should -Match 'administrator lets only signed scripts run, or Windows has marked these files as coming from the internet'
    }

    It 'a PC that runs signed scripts only: the window says so in data''s words, not only that the server has ended (twin: only that); the policy is put back' {
        # Windows' policy for this account (the registry key a group policy writes for PowerShell 7), set for this one test
        # and put back in it. Where the runner does not take it, the same refusal comes from the process's own policy
        # (PSExecutionPolicyPreference), and the output says which of the two was tried.
        $key = 'HKCU:\Software\Policies\Microsoft\PowerShellCore'
        $names = 'EnableScripts', 'ExecutionPolicy'
        $had = Test-Path -LiteralPath $key
        $before = @{}
        if ($had) { foreach ($n in $names) { $v = (Get-ItemProperty -LiteralPath $key -Name $n -ErrorAction SilentlyContinue); if ($null -ne $v) { $before[$n] = $v.$n } } }
        $pwsh = (Get-Process -Id $PID).Path
        $how = 'the policy of this Windows account'
        $more = @{}
        $said = [string] $Data.shell.signed_only.said
        $said.Length | Should -BeGreaterThan 10
        # A script of one line, not signed, as ours are: what PowerShell does with it says which policy holds.
        $one = Join-Path $TestDrive 'one-line.ps1'
        Set-Content -LiteralPath $one -Value "'ran'"
        $ask = { param([hashtable] $With = @{}) $old = @{}; foreach ($k in $With.Keys) { $old[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $With[$k]) }; try { return (@(& $pwsh -NoProfile -NonInteractive -File $one 2>&1 | ForEach-Object { [string] $_ }) -join ' ') } finally { foreach ($k in $With.Keys) { [Environment]::SetEnvironmentVariable($k, $old[$k]) } } }
        (& $ask) | Should -BeExactly 'ran' -Because 'before the policy is set, an unsigned script runs here'
        try {
            try {
                if (-not $had) { $null = New-Item -Path $key -Force }
                Set-ItemProperty -LiteralPath $key -Name 'EnableScripts' -Value 1 -Type DWord
                Set-ItemProperty -LiteralPath $key -Name 'ExecutionPolicy' -Value 'AllSigned' -Type String
                $says = & $ask
            } catch { $says = "not set: $($_.Exception.GetType().Name)" }
            if ($says -notmatch [regex]::Escape($said)) {
                $how = "the process's own policy (the runner did not take the account's policy; an unsigned script said: $says)"
                $more = @{ PSExecutionPolicyPreference = 'AllSigned' }
                $says = & $ask -With $more
            }
            Write-Host "signed scripts only: tried with $how"
            Write-Host "signed scripts only: PowerShell said: $says"
            $says | Should -Match ([regex]::Escape($said)) -Because 'data holds the words PowerShell itself uses for an unsigned script'
            $says | Should -Not -Match '^ran$'
            $app = Start-App -Environment $more
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $app -Pattern '^screen: ended'
            $null = Wait-AppLog -App $app -Pattern '^scripts: signed only$'
            $null = Find-AppElement -App $app -Name ([string] $Data.shell.signed_only.sentence)
            $null = Find-AppElement -App $app -Name ([string] $Data.shell.ended.sentence)
            Get-AppLogCount -App $app -Pattern '^page loaded' | Should -Be 0
            Stop-Apps
            $twin = Start-App -Kind twin -Environment $more
            Push-AppElement -App $twin -Name ([string] $Data.shell.start.practice)
            $null = Wait-AppLog -App $twin -Pattern '^screen: ended'
            $null = Find-AppElement -App $twin -Name ([string] $Data.shell.ended.sentence)
            Find-AppElement -App $twin -Name ([string] $Data.shell.signed_only.sentence) -Optional | Should -BeNullOrEmpty -Because 'the twin does not look at PowerShell''s words; if it says the sentence too, this test proves nothing'
        } finally {
            if ($had) {
                foreach ($n in $names) { if ($before.ContainsKey($n)) { Set-ItemProperty -LiteralPath $key -Name $n -Value $before[$n] } else { Remove-ItemProperty -LiteralPath $key -Name $n -ErrorAction SilentlyContinue } }
            } elseif (Test-Path -LiteralPath $key) { Remove-Item -LiteralPath $key -Recurse -Force }
        }
        (& $ask) | Should -BeExactly 'ran' -Because 'the policy is put back: an unsigned script runs again'
    }

    It 'pictures of the window were taken, outside the repo: these seven PNG files and nothing else (the whole folder is uploaded)' {
        $names = @('1-first-start', '2-practice-page', '3-building', '4-built', '5-close-during-a-run', '6-server-ended-details', '7-stand-in-page')
        foreach ($name in $names) { (Get-Item -LiteralPath (Join-Path $Pictures "$name.png")).Length | Should -BeGreaterThan 1000 }
        @(Get-ChildItem -LiteralPath $Pictures -Force -Recurse | ForEach-Object Name | Sort-Object) | Should -Be @($names | ForEach-Object { "$_.png" } | Sort-Object)
        $Pictures.StartsWith($RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeFalse
    }
}

Describe 'The program in the folder that was laid out for an installer (tests/folder runs this file with STAMP_APP_FOLDER)' -Skip:(-not ($IsWindows -and $env:STAMP_APP_FOLDER)) {
    AfterEach { Stop-Apps }

    It 'started from the read-only folder, practice mode builds a whole desktop and the menu names the build file''s version; as the ordinary user where its window comes up, else under this account (the output says which)' {
        $app = $null
        $who = 'this account'
        if ($env:STAMP_APP_USER) {
            try {
                $app = Start-App -DelayMs 200 -AsUser
                Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
                $null = Wait-PageOpen -App $app
                $who = 'the ordinary user, who is no administrator'
            } catch {
                $why = ([string] $_.Exception.Message -replace '\s+', ' ')
                Write-Host "folder: the app's window did not come up for the ordinary user ($($why.Substring(0, [math]::Min(300, $why.Length)))); the app runs under this account instead"
                Stop-Apps
                $app = $null
            }
        }
        if ($null -eq $app) {
            $app = Start-App -DelayMs 200
            Push-AppElement -App $app -Name ([string] $Data.shell.start.practice)
            $null = Wait-PageOpen -App $app
        }
        Write-Host "folder: the app ran as $who"
        Wait-AppLog -App $app -Pattern '^menu version: ' | Should -Be ('menu version: ' + [string] $env:STAMP_APP_VERSION)
        Step-PageToBuild -App $app
        $s = $Data.states
        $null = Wait-PageSentence -App $app -Seconds 300 -Text ([string] $s.built.sentence), ([string] $s.ready.sentence), ([string] $s.off.sentence), ([string] $s.off_billed.sentence), ([string] $s.moving.sentence)
        $server = Get-ServerId -App $app
        (Get-Process -Id $server).Path | Should -Be (Join-Path $env:STAMP_APP_FOLDER 'pwsh' 'pwsh.exe') -Because 'the server is the PowerShell in the folder, not one of this PC'
        Close-AppWindow -App $app
        Wait-Gone -Id $app.Id | Should -BeTrue
        $app.Process.ExitCode | Should -Be 0
        Wait-Gone -Id $server -Seconds 30 | Should -BeTrue
    }
}
