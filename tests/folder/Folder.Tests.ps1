# The REAL folder the installer holds, on Windows: laid out by build/New-StampFolder.ps1 from this clone (the real
# PowerShell ZIP, the real published app), held against its list both ways, and then USED: read-only for everybody, by a
# Windows user who is no administrator. tests/folder/Invoke-FolderTests.ps1 lays it out, makes the user and runs this
# file; it is not part of the suite's own list (tests/pester). No tenant and no sign-in: practice mode and the fakes of
# the folder itself, and with the fakes off only plan (as far as its refusal) and tools without -Get, with an Azure CLI
# folder that is empty, after az account show has been seen to fail.
BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
    . (Join-Path $RepoRoot 'lib' 'Common.ps1')
    . (Join-Path $RepoRoot 'lib' 'clients' 'Tools.ps1')
    . (Join-Path $RepoRoot 'build' 'Folder.ps1')
    if (-not $env:STAMP_FOLDER_INFO) { throw 'run tests/folder/Invoke-FolderTests.ps1: it lays the folder out and makes the Windows user these tests need' }
    $script:Info = Get-Content -LiteralPath $env:STAMP_FOLDER_INFO -Raw | ConvertFrom-Json -AsHashtable
    $script:Rules = Get-StampData 'folder'
    $script:Ui = Get-StampData 'ui'
    $script:Out = [string] $Info.out
    $script:Stamp = Join-Path $Out ([string] $Rules.parts.stamp)
    $script:FolderPwsh = Join-Path $Out ([string] $Rules.parts.powershell) ([string] $Rules.powershell.program)
    $script:Fakes = Join-Path $Stamp 'tests' 'pester' 'fakes' 'Clients.ps1'
    $script:Mark = [string] $Rules.running.prefix + [string] $Rules.upgrade_code
    $script:Plan = Get-StampFolderPlan -Repo ([string] $Info.source) -Zip ([string] $Info.zip) -Published ([string] $Info.published)
    $script:Started = [System.Collections.Generic.List[object]]::new()

    function Compare-Folder { return @(Compare-StampFolder -Folder $Out -Plan $Plan -Zip ([string] $Info.zip) -Version ([string] $Info.version) -Commit ([string] $Info.commit)) }
    function Find-InFile {
        # Whether a file holds a text, as one-byte or two-byte characters. Latin1 gives one character for each byte, so a
        # search in the text is a search in the bytes.
        param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Text)
        $all = [System.Text.Encoding]::Latin1.GetString([System.IO.File]::ReadAllBytes($Path))
        foreach ($enc in [System.Text.Encoding]::ASCII, [System.Text.Encoding]::Unicode) { if ($all.IndexOf([System.Text.Encoding]::Latin1.GetString($enc.GetBytes($Text)), [System.StringComparison]::Ordinal) -ge 0) { return $true } }
        return $false
    }
    function New-UserStartInfo {
        # A program started as the ordinary user (or, with -AsRunner, under this account), with pipes. Its own folders
        # (temp, profile, the Azure CLI's) are under the user's folder; the fakes are off unless -Environment turns them on.
        param([Parameter(Mandatory)][string] $File, [string[]] $Arguments = @(), [hashtable] $Environment = @{}, [switch] $AsRunner)
        $si = [System.Diagnostics.ProcessStartInfo]::new($File)
        $si.UseShellExecute = $false; $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.CreateNoWindow = $true
        $own = Join-Path ([string] $Info.home) $(if ($AsRunner) { 'runner' } else { 'user' })
        $si.WorkingDirectory = $own
        foreach ($a in $Arguments) { $si.ArgumentList.Add($a) }
        foreach ($k in 'TEMP', 'TMP', 'LOCALAPPDATA', 'APPDATA', 'USERPROFILE', 'HOME') { $d = Join-Path $own $k.ToLowerInvariant(); $null = New-Item -ItemType Directory -Path $d -Force; $si.Environment[$k] = $d }
        $azure = Join-Path $own 'no-azure'; $null = New-Item -ItemType Directory -Path $azure -Force
        $si.Environment['AZURE_CONFIG_DIR'] = $azure   # an empty folder: nothing here can find a sign-in
        foreach ($k in 'STAMP_FAKE_CLIENTS', 'STAMP_FAKE_STATE_DIR', 'STAMP_FAKE_CONSOLE', 'STAMP_FOLDER_KEY', 'STAMP_APP_PASSWORD', 'PSExecutionPolicyPreference') { $null = $si.Environment.Remove($k) }
        $si.Environment['STAMP_FAKE_EVENT_DELAY_MS'] = '40'
        foreach ($k in @($Environment.Keys)) { $si.Environment[[string] $k] = [string] $Environment[$k] }
        if (-not $AsRunner) { $si.UserName = [string] $Info.user; $si.PasswordInClearText = [string] $env:STAMP_FOLDER_KEY; $si.LoadUserProfile = $true;   # a profile, as a person who has signed in has one: Windows names the account's own folders from it
             $si.Environment['USERNAME'] = [string] $Info.user }
        return $si
    }
    function Invoke-InFolder {
        # Runs it to its end. Returns @{ exit; output } (both streams, colour codes stripped).
        param([Parameter(Mandatory)][string] $File, [string[]] $Arguments = @(), [hashtable] $Environment = @{}, [switch] $AsRunner, [string] $Typed = '', [int] $Seconds = 600)
        $p = [System.Diagnostics.Process]::Start((New-UserStartInfo -File $File -Arguments $Arguments -Environment $Environment -AsRunner:$AsRunner))
        $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
        $p.StandardInput.Write($Typed); $p.StandardInput.Close()
        if (-not $p.WaitForExit($Seconds * 1000)) { $p.Kill($true); throw "$File $($Arguments -join ' ') did not end within $Seconds seconds" }
        $p.WaitForExit()
        return [pscustomobject]@{ exit = $p.ExitCode; output = (($o.Result + "`n" + $e.Result) -replace '\x1b\[[0-9;]*m', '') }
    }
    function Invoke-FolderStamp {
        param([string[]] $Arguments, [hashtable] $Environment = @{}, [switch] $AsRunner, [string] $Typed = '')
        return (Invoke-InFolder -File $FolderPwsh -Arguments (@('-NoProfile', '-NonInteractive', '-File', (Join-Path $Stamp 'stamp.ps1')) + $Arguments) -Environment $Environment -AsRunner:$AsRunner -Typed $Typed)
    }
    function Test-Mark {
        # What an installer asks: is the mark there? Only "it does not exist" means no.
        $m = $null
        try { if ([System.Threading.MutexAcl]::TryOpenExisting($Mark, [System.Security.AccessControl.MutexRights]::Synchronize, [ref] $m)) { $m.Dispose(); return $true }; return $false }
        catch [System.UnauthorizedAccessException] { return $true }
    }
    function Start-FolderServer {
        # The folder's own server (ui.ps1 -App -Offline, practice mode) with pipes, and a way to talk to its page.
        param([switch] $AsRunner)
        $p = [System.Diagnostics.Process]::Start((New-UserStartInfo -File $FolderPwsh -Arguments @('-NoProfile', '-NonInteractive', '-File', (Join-Path $Stamp 'ui.ps1'), '-App', '-Offline') -AsRunner:$AsRunner))
        $errors = $p.StandardError.ReadToEndAsync()
        $Started.Add($p)
        $address = $null
        $until = [datetime]::UtcNow.AddSeconds(180)
        $pending = $p.StandardOutput.ReadLineAsync()
        while ($null -eq $address -and [datetime]::UtcNow -lt $until) {
            if (-not $pending.Wait(500)) { continue }
            $line = $pending.Result
            if ($null -eq $line) { break }
            if ($line -match '^http://127\.0\.0\.1:\d+/\?t=\S+$') { $address = $line } else { $pending = $p.StandardOutput.ReadLineAsync() }
        }
        if ($null -eq $address) { $null = $errors.Wait(5000); throw "the folder's server gave no address. It said: $(if ($errors.IsCompleted) { $errors.Result })" }
        $handler = [System.Net.Http.HttpClientHandler]::new(); $handler.AllowAutoRedirect = $false; $handler.UseCookies = $false; $handler.UseProxy = $false
        $client = [System.Net.Http.HttpClient]::new($handler); $client.Timeout = [timespan]::FromSeconds(30)
        $u = [uri] $address
        $s = [pscustomobject]@{ Process = $p; Client = $client; Origin = "http://$($u.Host):$($u.Port)"; Cookie = $null; Rest = $p.StandardOutput.ReadToEndAsync() }
        $first = Send-Folder -Server $s -Path $u.PathAndQuery
        $first.Status | Should -Be 303
        $s.Cookie = $first.SetCookie
        return $s
    }
    function Send-Folder {
        param($Server, [string] $Method = 'GET', [Parameter(Mandatory)][string] $Path, [string] $Body)
        $m = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), "$($Server.Origin)$Path")
        if ($Server.Cookie) { $null = $m.Headers.TryAddWithoutValidation('Cookie', "$([string] $Ui.security.cookie_name)=$($Server.Cookie)") }
        if ($Method -ceq 'POST') { $null = $m.Headers.TryAddWithoutValidation('Origin', $Server.Origin); $m.Content = [System.Net.Http.StringContent]::new($Body, [Text.Encoding]::UTF8, 'application/json') }
        $r = $Server.Client.SendAsync($m).GetAwaiter().GetResult()
        $text = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $json = $null
        try { $json = $text | ConvertFrom-Json -AsHashtable } catch { $json = $null }
        $cookie = $null; $values = $null
        if ($r.Headers.TryGetValues('Set-Cookie', [ref] $values)) { $cookie = (([string] (@($values)[0])) -split ';')[0].Split('=', 2)[1] }
        return [pscustomobject]@{ Status = [int] $r.StatusCode; Text = $text; Json = $json; SetCookie = $cookie }
    }
    function Wait-FolderState {
        param($Server, [string[]] $State, [int] $Seconds = 300)
        $until = [datetime]::UtcNow.AddSeconds($Seconds); $s = $null
        while ([datetime]::UtcNow -lt $until) {
            $s = (Send-Folder -Server $Server -Path '/api/state').Json
            if ([string] $s.state -in $State) { return $s }
            Start-Sleep -Milliseconds 150
        }
        throw "waited for $($State -join ', '); still $($s.state). Log: $((Send-Folder -Server $Server -Path '/api/log').Text)"
    }
    function Stop-FolderServer {
        # The polite end: data's word for close, then the server stops by itself.
        param($Server)
        $Server.Process.StandardInput.WriteLine([string] $Ui.app.lines.close); $Server.Process.StandardInput.Flush()
        $Server.Process.WaitForExit(120000) | Should -BeTrue -Because 'nothing runs, so close stops the server'
        $Server.Client.Dispose()
    }
}
AfterAll { foreach ($p in @($Started.ToArray())) { try { if (-not $p.HasExited) { $p.Kill($true) } } catch { Write-Debug 'already ended' } } }

Describe 'the folder is made from the commit, not from the working folder of the clone' {
    It 'a class under app/ and a Directory.Build.props that git does not know are not in the program (twin: published from the working folder, both are)' {
        $git = @(& git -C ([string] $Info.clone) status --porcelain --untracked-files=all | Sort-Object)
        $git | Should -Be @('?? app/Stray.cs', '?? Directory.Build.props') -Because 'both lie in the clone the folder was laid out from'
        $library = Join-Path $Out ([string] $Rules.app.program_library)
        foreach ($word in 'StampStrayClass', 'StampStrayProps') { Find-InFile -Path $library -Text $word | Should -BeFalse -Because $word }
        $twin = Publish-StampFolderApp -Repo ([string] $Info.clone) -Work (Join-Path ([string] $Info.root) 'twin')
        foreach ($word in 'StampStrayClass', 'StampStrayProps') { Find-InFile -Path (Join-Path $twin ([string] $Rules.app.program_library)) -Text $word | Should -BeTrue -Because "twin: $word" }
    }
    It 'every file of the stamp''s part has the bytes of the commit (twin: the clone''s own files have Windows line ends and other bytes)' {
        $blobs = @{}
        foreach ($line in @(& git -C $RepoRoot ls-tree -r ([string] $Info.commit))) { if ($line -match '^\d+ blob ([0-9a-f]+)\t(.+)$') { $blobs[$Matches[2]] = $Matches[1] } }
        $files = @($Rules.stamp_files.files | ForEach-Object { [string] $_ })
        $bytes = { param([string] $Root) @($files | ForEach-Object { (Join-Path $Root $_).Replace('\', '/') } | & git -C $RepoRoot hash-object --no-filters --stdin-paths) }
        $want = @($files | ForEach-Object { $blobs[$_] })
        $is = & $bytes $Stamp
        $is.Count | Should -Be $files.Count
        @(0..($files.Count - 1) | Where-Object { $is[$_] -cne $want[$_] } | ForEach-Object { $files[$_] }) | Should -BeNullOrEmpty
        $working = & $bytes ([string] $Info.clone)
        $other = @(0..($files.Count - 1) | Where-Object { $working[$_] -cne $want[$_] })
        $other.Count | Should -BeGreaterThan 100 -Because 'twin: this clone ends its lines as Windows does; if it did not, this test would prove nothing'
        Write-Host "folder: $($files.Count) files of the stamp have the commit's bytes; in the working folder $($other.Count) of them have other bytes"
    }
}

Describe 'the .NET runtime in the folder is data''s, by version and by sha256 (what dotnet restore really fetched)' {
    BeforeAll {
        $script:Assets = @(Get-ChildItem -LiteralPath (Join-Path ([string] $Info.work) 'artifacts' 'obj') -Recurse -File -Filter 'project.assets.json')
        $script:Packages = Get-StampFolderPackages
        function Get-RuntimeRefusal {
            param($With)
            try { $null = @(Assert-StampFolderRuntime -Assets $Assets[0].FullName -Packages $Packages -Rules $With) } catch {
                $ex = $_.Exception
                while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
                if ($ex -is [StampRefusal]) { return [string] $ex.Reason }
                throw
            }
            return 'no refusal'
        }
        function Copy-RuntimeRules { return ((Get-StampData 'folder').app.runtime | ConvertTo-Json -Depth 6 | ConvertFrom-Json -AsHashtable) }
    }
    It 'the packages restore fetched for this folder are the rows of data, sum for sum; both runtimes were fetched and held' {
        $Assets.Count | Should -Be 1
        $lines = @(Assert-StampFolderRuntime -Assets $Assets[0].FullName -Packages $Packages)
        $lines | ForEach-Object { Write-Host "folder: runtime: $_" }
        foreach ($n in 'Microsoft.NETCore.App.Runtime.win-x64', 'Microsoft.WindowsDesktop.App.Runtime.win-x64') { @($lines | Where-Object { $_ -like "held: $n $([string] $Rules.app.runtime.version) sha256 *" }).Count | Should -Be 1 -Because $n }
        $config = Get-Content -LiteralPath (Join-Path $Out ([string] $Rules.licences.runtime_config)) -Raw | ConvertFrom-Json -AsHashtable
        foreach ($f in @($config.runtimeOptions.includedFrameworks)) { [string] $f.version | Should -BeExactly ([string] $Rules.app.runtime.version) -Because "the program in the folder names $($f.name)" }
    }
    It 'twin: with one wrong sum in data the same packages are refused (folder-runtime-sha256)' {
        $wrong = Copy-RuntimeRules
        $row = @($wrong.packages | Where-Object { [string] $_.name -ceq 'Microsoft.WindowsDesktop.App.Runtime.win-x64' })[0]
        $row.sha256 = ([string] $row.sha256).Substring(1) + '0'
        if ([string] $row.sha256 -ceq [string] @($Rules.app.runtime.packages | Where-Object { [string] $_.name -ceq 'Microsoft.WindowsDesktop.App.Runtime.win-x64' })[0].sha256) { $row.sha256 = 'f' * 64 }
        Get-RuntimeRefusal $wrong | Should -Be 'folder-runtime-sha256'
    }
    It 'twin: with one row taken out of data the same packages are refused (folder-runtime-no-row)' {
        $less = Copy-RuntimeRules
        $less.packages = @($less.packages | Where-Object { [string] $_.name -cne 'Microsoft.NETCore.App.Runtime.win-x64' })
        Get-RuntimeRefusal $less | Should -Be 'folder-runtime-no-row'
    }
}

Describe 'the folder is exactly its list, both ways' {
    It 'no difference: every file of the plan is there, byte for byte, and nothing else is' {
        $lines = Compare-Folder
        $lines | Should -BeNullOrEmpty
        Write-Host "folder: $(@($Plan.rows).Count) files in the plan: $(@($Plan.rows | Where-Object { ([string] $_.to).StartsWith('pwsh/') }).Count) of PowerShell's ZIP, $(@($Plan.rows | Where-Object { ([string] $_.to).StartsWith('stamp/') }).Count) of the stamp, $(@($Plan.rows | Where-Object { ([string] $_.to).StartsWith('licences/') }).Count) licence texts, the rest the published app"
    }
    It 'PowerShell''s files are the entries of the pinned ZIP, and the ZIP is the one data pins' {
        Get-FileSha256 -Path ([string] $Info.zip) | Should -BeExactly ([string] $Rules.powershell.sha256)
        (Get-Item -LiteralPath ([string] $Info.zip)).Length | Should -Be ([long] $Rules.powershell.size)
        $zip = [System.IO.Compression.ZipFile]::OpenRead([string] $Info.zip)
        try { $entries = @($zip.Entries | Where-Object { -not ([string] $_.FullName).EndsWith('/') } | ForEach-Object { ([string] $_.FullName).Replace('\', '/') } | Sort-Object) } finally { $zip.Dispose() }
        $root = Join-Path $Out ([string] $Rules.parts.powershell)
        $there = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($root.Length + 1).Replace('\', '/') } | Sort-Object)
        $entries.Count | Should -BeGreaterThan 500
        @(Compare-Object -ReferenceObject $entries -DifferenceObject $there -CaseSensitive) | Should -BeNullOrEmpty
    }
    It 'the app''s files are what dotnet publish wrote, and nothing was put beside them but the three parts' {
        $published = @(Get-ChildItem -LiteralPath ([string] $Info.published) -Recurse -File -Force | ForEach-Object { $_.FullName.Substring(([string] $Info.published).TrimEnd('\').Length + 1).Replace('\', '/') } | Sort-Object)
        $parts = @($Rules.parts.Values | ForEach-Object { "$_/" })
        $there = @((Get-StampFolderFiles -Folder $Out).Keys | Where-Object { $name = [string] $_; -not @($parts | Where-Object { $name.StartsWith($_) }) } | Sort-Object)
        @(Compare-Object -ReferenceObject $published -DifferenceObject $there -CaseSensitive) | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $Out -Directory -Force | ForEach-Object Name | Where-Object { $_ -cnotin @($Rules.parts.Values) -and -not (Test-Path -LiteralPath (Join-Path ([string] $Info.published) $_) -PathType Container) }) | Should -BeNullOrEmpty
        Get-StampFolderLinks -Folder $Out | Should -BeNullOrEmpty -Because 'no link and no junction: the folder holds its own PowerShell and its own stamp'
    }
    It 'the stamp''s part holds the listed files and the build file, and of tests/ exactly what practice mode loads' {
        $there = @(Get-ChildItem -LiteralPath $Stamp -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($Stamp.Length + 1).Replace('\', '/') } | Sort-Object)
        @(Compare-Object -ReferenceObject @(@($Rules.stamp_files.files) + @([string] $Rules.build.file) | Sort-Object) -DifferenceObject $there -CaseSensitive) | Should -BeNullOrEmpty
        @($there | Where-Object { $_ -like 'tests/*' }) | Should -Be @('tests/pester/fakes/Clients.ps1', 'tests/pester/fakes/New-PracticeWorld.ps1', 'tests/pester/fakes/OfflineWorld.ps1', 'tests/pester/fakes/live-service.json' | Sort-Object)
        foreach ($no in '.git', 'ops', 'rehearsal', 's2-spike', 'ci', 'cycle.ps1', 'README.md', 'docs', 'app', 'build') { Test-Path -LiteralPath (Join-Path $Stamp $no) | Should -BeFalse -Because $no }
    }
    It 'twin: <what> is found, by name, and the folder is put back' -ForEach @(
        @{ what = 'a file too many'; line = 'too many: stamp/lib/Extra.ps1' }
        @{ what = 'a file too few'; line = 'too few: stamp/ui/ui.css' }
        @{ what = 'a changed file'; line = 'differs: stamp/data/version.json' }
    ) {
        $extra = Join-Path $Stamp 'lib' 'Extra.ps1'; $css = Join-Path $Stamp 'ui' 'ui.css'; $version = Join-Path $Stamp 'data' 'version.json'
        $kept = Join-Path ([string] $Info.root) 'kept.tmp'
        try {
            switch ($what) {
                'a file too many' { Set-Content -LiteralPath $extra -Value '# not on the list' }
                'a file too few' { Move-Item -LiteralPath $css -Destination $kept }
                'a changed file' { Copy-Item -LiteralPath $version -Destination $kept; Add-Content -LiteralPath $version -Value ' ' }
            }
            Compare-Folder | Should -Be @($line)
        } finally {
            if (Test-Path -LiteralPath $extra) { Remove-Item -LiteralPath $extra -Force }
            if ($what -ceq 'a file too few' -and (Test-Path -LiteralPath $kept)) { Move-Item -LiteralPath $kept -Destination $css }
            if ($what -ceq 'a changed file' -and (Test-Path -LiteralPath $kept)) { Move-Item -LiteralPath $kept -Destination $version -Force }
        }
        Compare-Folder | Should -BeNullOrEmpty
    }
    It 'the program in the folder is not the twin build: the name STAMP_TWIN_ONLY is not in it (the same search finds a text that is)' {
        $word = [string] $Rules.app.not_in_program
        $word | Should -BeExactly 'STAMP_TWIN_ONLY'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'app' 'Twin.cs') -Raw) | Should -Match ('GetEnvironmentVariable\("' + $word + '"\)') -Because 'the twin build reads this variable; that is how it is told apart'
        Find-InFile -Path (Join-Path $Out ([string] $Rules.app.program_library)) -Text 'ui.ps1' | Should -BeTrue -Because 'twin of the search: a text the program does hold is found'
        foreach ($f in @(Get-ChildItem -LiteralPath $Out -File -Force)) { Find-InFile -Path $f.FullName -Text $word | Should -BeFalse -Because $f.Name }
        Test-Path -LiteralPath (Join-Path $Out ([string] $Rules.app.program)) -PathType Leaf | Should -BeTrue
    }
    It 'the build file holds this clone''s commit and data''s version; the list of contents names each thing with its version, licence, source and sha256' {
        $build = Get-Content -LiteralPath (Join-Path $Stamp ([string] $Rules.build.file)) -Raw | ConvertFrom-Json -AsHashtable
        $build.commit | Should -BeExactly ([string] (& git -C $RepoRoot rev-parse HEAD))
        $build.version | Should -BeExactly ([string] (Get-StampData 'version').version)
        $contents = Get-Content -LiteralPath (Join-Path $Out ([string] $Rules.parts.licences) ([string] $Rules.licences.contents)) -Raw | ConvertFrom-Json -AsHashtable
        $contents.publisher | Should -BeExactly ([string] $Rules.publisher)
        @($contents.contents | ForEach-Object { [string] $_.name }) | Should -Be @($Rules.licences.rows | ForEach-Object { [string] $_.name })
        foreach ($c in @($contents.contents)) {
            foreach ($k in 'version', 'licence', 'source') { [string] $c[$k] | Should -Not -BeNullOrEmpty -Because "$($c.name) $k" }
            foreach ($t in @($c.texts)) {
                $file = Join-Path $Out ([string] $t.file)
                (Get-Item -LiteralPath $file).Length | Should -BeGreaterThan 500 -Because "$($t.file) is a licence text"
                Get-FileSha256 -Path $file | Should -BeExactly ([string] $t.sha256)
            }
            Write-Host "folder: hands on $($c.name) $($c.version), $($c.licence), $(@($c.texts).Count) text(s)"
        }
        (@($contents.contents | Where-Object name -eq 'PowerShell')[0]).version | Should -BeExactly ([string] $Rules.powershell.version)
        (& $FolderPwsh -NoProfile -NonInteractive -Command '$PSVersionTable.PSVersion.ToString()') | Should -BeExactly ([string] $Rules.powershell.version)
    }
}

Describe 'Stamp is used from the folder, read-only, by a Windows user who is no administrator' {
    BeforeAll {
        # Read-only for everybody, this account too: nothing inherited, and one rule that lets everybody read and run.
        $null = & icacls.exe $Out /inheritance:r /grant:r '*S-1-1-0:(OI)(CI)RX' /Q 2>&1
        $LASTEXITCODE | Should -Be 0
        $script:Before = Get-StampFolderState -Folder $Out
        $Before | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath ([string] $Info.before)
        $script:Example = [ordered]@{
            profile = 'personal-research'; mode = 'CMMC'; state_storage_account = 'ststampexample'
            tenant_id = '11111111-2222-3333-4444-555555555555'; subscription_id = '44444444-4444-4444-4444-444444444444'
            stamp_admin_group_id = '22222222-2222-2222-2222-222222222222'; operator_user_object_id = '77777777-7777-7777-7777-777777777777'
            device_group_id = '33333333-3333-3333-3333-333333333333'; resource_group_name = 'rg-stamp-example'
            state_resource_group_name = 'rg-stamp-state-example'; location = 'eastus'
        }
        function New-ExampleValues {
            # A values file with documentation values and no stamp identity, in a folder the user may write.
            param([string] $Name, [switch] $AsRunner)
            $dir = Join-Path ([string] $Info.home) $(if ($AsRunner) { 'runner' } else { 'user' }) $Name; $null = New-Item -ItemType Directory -Path $dir -Force
            $v = [ordered]@{} + $Example; $v['prior_records_dir'] = (Join-Path $dir 'prior'); $v['state_dir'] = (Join-Path $dir 'state')
            $path = Join-Path $dir 'values.json'
            $v | ConvertTo-Json | Set-Content -LiteralPath $path -Encoding utf8
            return $path
        }
        $script:Missing = '(?i)is not recognized as|cannot find path|could not find (a part of the path|file)|CommandNotFoundException|FileNotFoundException|DirectoryNotFoundException|ItemNotFoundException|file not found: '
    }

    It 'the user is no administrator, and the PowerShell that answers is the folder''s' {
        $r = Invoke-InFolder -File $FolderPwsh -Arguments @('-NoProfile', '-NonInteractive', '-Command', '$i = [Security.Principal.WindowsIdentity]::GetCurrent(); "$($i.Name)|$(([Security.Principal.WindowsPrincipal] $i).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))|$PSHOME|$($PSVersionTable.PSVersion)"')
        $r.exit | Should -Be 0 -Because $r.output
        $said = ($r.output.Trim() -split "`n")[0].Trim() -split '\|'
        $said[0] | Should -Match ('\\' + [regex]::Escape([string] $Info.user) + '$')
        $said[1] | Should -BeExactly 'False'
        $said[2].TrimEnd('\') | Should -Be (Join-Path $Out ([string] $Rules.parts.powershell))
        $said[3] | Should -BeExactly ([string] $Rules.powershell.version)
        ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) | Should -BeTrue -Because 'twin: this account, the runner''s, is one'
    }
    It 'the folder is read-only for both: neither the user nor this account can write a file into it (twin: the user''s own folder takes one)' {
        $try = 'try { [System.IO.File]::WriteAllText($args[0], "x"); "written" } catch { "refused: $($_.Exception.GetBaseException().GetType().Name)" }'
        foreach ($where in $Out, $Stamp, (Join-Path $Out ([string] $Rules.parts.powershell)), (Join-Path $Stamp 'lib')) {
            $file = Join-Path $where 'written.tmp'
            (Invoke-InFolder -File $FolderPwsh -Arguments @('-NoProfile', '-NonInteractive', '-Command', "& { $try } '$file'")).output.Trim() | Should -Match '^refused: UnauthorizedAccessException' -Because "the user, in $where"
            { [System.IO.File]::WriteAllText($file, 'x') } | Should -Throw -Because "this account, in $where"
            Test-Path -LiteralPath $file | Should -BeFalse
        }
        $own = Join-Path ([string] $Info.home) 'user' 'written.tmp'
        (Invoke-InFolder -File $FolderPwsh -Arguments @('-NoProfile', '-NonInteractive', '-Command', "& { $try } '$own'")).output.Trim() | Should -BeExactly 'written'
    }
    It 'practice mode with a whole build, as the user: the folder''s server, its page, sign in, plan, build, to a built desktop' {
        $s = Start-FolderServer
        (Get-Process -Id $s.Process.Id).Path | Should -Be $FolderPwsh
        $state = Wait-FolderState -Server $s -State 'sign_in_first', 'nothing_built', 'problem'
        [string] $state.banner | Should -BeExactly ([string] $Ui.practice.banner)
        [string] $state.version | Should -BeExactly (([string] $Ui.footer.line).Replace('{version}', [string] $Info.version).Replace('{commit}', ([string] $Info.commit).Substring(0, 12))) -Because 'the page''s foot names the build file''s version and commit: the folder has no .git'
        if ([string] $state.state -ceq 'sign_in_first') {
            (Send-Folder -Server $s -Method POST -Path '/api/run' -Body '{"action":"signin"}').Status | Should -BeIn 202, 409   # 409: the page's own first read found the sign-in meanwhile
            $null = Wait-FolderState -Server $s -State 'nothing_built', 'problem'
        }
        (Wait-FolderState -Server $s -State 'nothing_built', 'problem').state | Should -Be 'nothing_built'
        $until = [datetime]::UtcNow.AddSeconds(120)
        do { $r = Send-Folder -Server $s -Method POST -Path '/api/run' -Body '{"action":"plan"}'; if ($r.Status -ne 202) { Start-Sleep -Milliseconds 500 } } while ($r.Status -ne 202 -and [datetime]::UtcNow -lt $until)
        $r.Status | Should -Be 202 -Because $r.Text
        (Wait-FolderState -Server $s -State 'planned', 'problem').state | Should -Be 'planned'
        $log = (Send-Folder -Server $s -Path '/api/log').Json.lines -join "`n"
        $log | Should -Match ([regex]::Escape(([string] $Info.commit).Substring(0, 12))) -Because 'the plan names the commit of this copy'
        (Send-Folder -Server $s -Method POST -Path '/api/run' -Body '{"action":"apply"}').Status | Should -Be 202
        (Wait-FolderState -Server $s -State 'confirm', 'problem').state | Should -Be 'confirm'
        (Send-Folder -Server $s -Method POST -Path '/api/confirm' -Body '{}').Status | Should -Be 200
        $null = Wait-FolderState -Server $s -State 'building', 'problem'
        $done = Wait-FolderState -Server $s -State 'built', 'ready', 'off', 'off_billed', 'moving', 'problem' -Seconds 600
        [string] $done.state | Should -Not -Be 'problem' -Because (Send-Folder -Server $s -Path '/api/log').Text
        $log = (Send-Folder -Server $s -Path '/api/log').Json.lines -join "`n"
        $log | Should -Not -Match $Missing
        $world = [regex]::Match($log, 'read-back (?<root>.+?)[\\/]state[\\/]readback[\\/]').Groups['root'].Value
        $world | Should -Not -BeNullOrEmpty
        $current = Get-Content -LiteralPath (Join-Path $world 'state' 'current.json') -Raw | ConvertFrom-Json -AsHashtable
        $current.state | Should -Be 'applied'
        $current.stamp_commit | Should -BeExactly ([string] $Info.commit).Substring(0, 12) -Because 'the build names the commit of this copy'
        $world.StartsWith([string] $Info.home, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeTrue -Because 'the practice world lies in the user''s own temp folder, never in the program''s'
        Test-Mark | Should -BeTrue -Because 'the server holds the running mark'
        Stop-FolderServer -Server $s
        $s.Process.ExitCode | Should -Be 0
    }
    It 'with the fakes unset and an empty Azure CLI folder: az account show fails first, then plan goes as far as its refusal without a sign-in' {
        $azure = Join-Path ([string] $Info.home) 'user' 'no-azure'
        @(Get-ChildItem -LiteralPath $azure -Force -ErrorAction SilentlyContinue).Count | Should -Be 0 -Because 'the Azure CLI folder is empty before the proof'
        $az = Get-Command -Name 'az' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $az) { Write-Host 'folder: this machine has no Azure CLI at all, so nothing can be signed in' }
        else {
            $show = Invoke-InFolder -File ([string] $env:ComSpec) -Arguments @('/d', '/c', 'az', 'account', 'show')
            $show.exit | Should -Not -Be 0 -Because 'nobody is signed in: az account show must fail before anything runs with the fakes off'
            Write-Host "folder: az account show fails (exit $($show.exit)) with the empty Azure CLI folder"
        }
        $values = New-ExampleValues -Name 'plan'
        $r = Invoke-FolderStamp -Arguments @('plan', '-Values', $values) -Typed "`n"
        $r.exit | Should -Be 2 -Because $r.output
        $r.output | Should -Match 'clients live'
        $r.output | Should -Match 'cannot sign in'
        $r.output | Should -Not -Match '(?i)not built'
        $r.output | Should -Not -Match $Missing
        $r.output | Should -Not -Match 'clients = fake'
    }
    It 'tools without -Get, the fakes unset: it asks no tenant and needs no sign-in, and says what is there' {
        $values = New-ExampleValues -Name 'tools'
        $r = Invoke-FolderStamp -Arguments @('tools', '-Values', $values)
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Not -Match 'clients = fake'
        $r.output | Should -Not -Match $Missing
        foreach ($label in @((Get-StampData 'tools').tools.Values | ForEach-Object { [string] $_.label })) { $r.output | Should -Match ([regex]::Escape($label)) }
    }
    It 'with the fakes on, and never without them: <verb> runs to its end or to a refusal of its own; every file it loads is in the folder' -ForEach @(@{ verb = 'bootstrap' }, @{ verb = 'breakglass' }) {
        $world = Join-Path ([string] $Info.home) 'user' "world-$verb"
        $made = Invoke-InFolder -File $FolderPwsh -Arguments @('-NoProfile', '-NonInteractive', '-File', (Join-Path $Stamp 'tests' 'pester' 'fakes' 'New-PracticeWorld.ps1'), '-Root', $world)
        $made.exit | Should -Be 0 -Because $made.output
        $w = (@($made.output.Trim() -split "`n" | Where-Object { $_.Trim().StartsWith('{') })[-1]) | ConvertFrom-Json -AsHashtable
        $on = @{ STAMP_FAKE_CLIENTS = $Fakes; STAMP_FAKE_STATE_DIR = [string] $w.fake_dir }
        $r = Invoke-FolderStamp -Arguments @($verb, '-Values', [string] $w.values) -Environment $on -Typed "`n"
        $r.output | Should -Match ([regex]::Escape("clients = fake ($Fakes)")) -Because 'the fakes are on, and they are the folder''s own'
        $r.exit | Should -BeIn 0, 2 -Because "the end, or a named refusal; never a fault. $($r.output)"
        if ($r.exit -eq 2) { $r.output | Should -Match 'refused' }
        $r.output | Should -Not -Match $Missing
        Write-Host "folder: stamp $verb on the folder's fakes, as the user: exit $($r.exit)"
    }
    It 'another Windows user holds the running mark: Stamp starts all the same, and after the first one has ended the mark is still there' {
        $until = [datetime]::UtcNow.AddSeconds(30)
        while ((Test-Mark) -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 300 }
        Test-Mark | Should -BeFalse -Because 'no Stamp runs on this machine before the test begins'
        $first = Start-FolderServer   # the ordinary user's Stamp makes the mark
        Test-Mark | Should -BeTrue
        $values = New-ExampleValues -Name 'mark' -AsRunner
        $verb = Invoke-FolderStamp -Arguments @('tools', '-Values', $values) -AsRunner   # this account is another Windows user
        $verb.exit | Should -Be 0 -Because "a second user's Stamp starts as usual. $($verb.output)"
        $second = Start-FolderServer -AsRunner
        Stop-FolderServer -Server $first
        Test-Mark | Should -BeTrue -Because 'the first one has ended, and the second user''s Stamp still holds the mark'
        Stop-FolderServer -Server $second
        $until = [datetime]::UtcNow.AddSeconds(15)
        while ((Test-Mark) -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 300 }
        Test-Mark | Should -BeFalse -Because 'nobody holds it any more'
    }
    It 'afterwards the folder is byte for byte the same, and no folder was added' {
        @(Compare-StampFolderState -Before $Before -Now (Get-StampFolderState -Folder $Out)) | Should -BeNullOrEmpty
        Compare-Folder | Should -BeNullOrEmpty
    }
}
