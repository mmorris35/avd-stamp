# The folder the installer holds (data/folder.json, build/Folder.ps1): its list, its plan and the comparison, on every
# system, with a small stand-in for PowerShell's ZIP, for what dotnet publish wrote and for the NuGet packages; and what
# of the MSI can be held on every system (build/Installer.ps1): its name, its source, the comparison it never skips.
# The REAL folder (the real ZIP, the real app, used read-only by a Windows user who is no administrator) is tests/folder,
# and the real MSI is tests/installer; both run on Windows, in the CI job "installer".
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    . (Join-Path $RepoRoot 'build' 'Folder.ps1')
    . (Join-Path $RepoRoot 'build' 'Installer.ps1')
    $script:Rules = Get-StampData 'folder'
    $script:Commit = 'c' * 40

    function Get-RefusalReason {
        param([scriptblock] $Do)
        try { & $Do | Out-Null } catch {
            $ex = $_.Exception
            while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if ($ex -is [StampRefusal]) { return [string] $ex.Reason }
            throw
        }
        return 'no refusal'
    }
    function New-FolderInputs {
        # A stand-in for everything the plan is made from, under a new folder: the ZIP, the published app, the packages.
        $root = Join-Path $TestDrive ('in-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $pub = Join-Path $root 'published'; $packages = Join-Path $root 'packages'; $zipDir = Join-Path $root 'zip'
        foreach ($d in $pub, $packages, (Join-Path $zipDir 'Modules' 'One')) { $null = New-Item -ItemType Directory -Path $d -Force }
        Set-Content -LiteralPath (Join-Path $pub 'Stamp.exe') -Value 'program'
        Set-Content -LiteralPath (Join-Path $pub 'Stamp.dll') -Value 'library'
        @{ runtimeOptions = @{ includedFrameworks = @(@{ name = 'Microsoft.NETCore.App'; version = '10.0.1' }, @{ name = 'Microsoft.WindowsDesktop.App'; version = '10.0.2' }) } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $pub ([string] $Rules.licences.runtime_config))
        foreach ($n in 'pwsh.exe', 'LICENSE.txt', 'ThirdPartyNotices.txt') { Set-Content -LiteralPath (Join-Path $zipDir $n) -Value "zip $n" }
        Set-Content -LiteralPath (Join-Path $zipDir 'Modules' 'One' 'One.psd1') -Value 'module'
        $zip = Join-Path $root 'powershell.zip'
        [System.IO.Compression.ZipFile]::CreateFromDirectory($zipDir, $zip)
        $lock = Get-Content -LiteralPath (Join-Path $RepoRoot ([string] $Rules.licences.lock)) -Raw | ConvertFrom-Json -AsHashtable
        foreach ($row in @($Rules.licences.rows | Where-Object { [string] $_.from -ceq 'package' })) {
            $version = $(if ($row.Contains('framework')) { if ([string] $row.framework -ceq 'Microsoft.NETCore.App') { '10.0.1' } else { '10.0.2' } } else { [string] (@($lock.dependencies.Values | ForEach-Object { $_[[string] $row.package] } | Where-Object { $null -ne $_ })[0]).resolved })
            $dir = Join-Path $packages ([string] $row.package).ToLowerInvariant() $version
            $null = New-Item -ItemType Directory -Path $dir -Force
            foreach ($t in @($row.texts)) { Set-Content -LiteralPath (Join-Path $dir ([string] $t.find)) -Value "$($row.name) $($t.find)" }
            Set-Content -LiteralPath (Join-Path $dir 'other.txt') -Value 'not a licence'
        }
        return [pscustomobject]@{ Root = $root; Published = $pub; Packages = $packages; Zip = $zip }
    }
    function New-TestFolder {
        param($In)
        $out = Join-Path $In.Root 'out'; $null = New-Item -ItemType Directory -Path $out
        $plan = Get-StampFolderPlan -Repo $RepoRoot -Zip $In.Zip -Published $In.Published -Packages $In.Packages
        New-StampFolderFromPlan -Out $out -Plan $plan -Zip $In.Zip -Version '1.2.3' -Commit $Commit
        return [pscustomobject]@{ Out = $out; Plan = $plan }
    }
    function New-Clone {
        # A git clone of the test's own with one committed file.
        $dir = Join-Path $TestDrive ('clone-' + [guid]::NewGuid().ToString('N').Substring(0, 8)); $null = New-Item -ItemType Directory -Path $dir
        [System.IO.File]::WriteAllText((Join-Path $dir 'a.txt'), "one`n")   # LF on every system: Set-Content would end the line as the system does
        foreach ($c in @('init', '-q'), @('add', 'a.txt'), @('-c', 'user.name=test', '-c', 'user.email=test@example.invalid', 'commit', '-q', '-m', 'one')) { $null = & git -C $dir @c 2>&1; $LASTEXITCODE | Should -Be 0 }
        return $dir
    }
}

Describe 'the list of the folder (data/folder.json)' {
    It 'the stamp''s own files stand in it one by one, each is a file of this clone, and none is named twice' {
        $files = @($Rules.stamp_files.files)
        $files.Count | Should -BeGreaterThan 100
        @($files | Group-Object | Where-Object Count -gt 1) | Should -BeNullOrEmpty
        foreach ($f in $files) { $f | Should -Not -Match '[*?\\]|(^|/)\.\.(/|$)' -Because 'a name, not a pattern'; Test-Path -LiteralPath (Join-Path $RepoRoot $f) -PathType Leaf | Should -BeTrue -Because $f }
    }
    It 'of tests/ it has exactly the files practice mode loads, and nothing of ops, rehearsal, s2-spike, ci, docs, or cycle.ps1' {
        $files = @($Rules.stamp_files.files)
        @($files | Where-Object { $_ -like 'tests/*' } | Sort-Object) | Should -Be @('tests/pester/fakes/Clients.ps1', 'tests/pester/fakes/New-PracticeWorld.ps1', 'tests/pester/fakes/OfflineWorld.ps1', 'tests/pester/fakes/live-service.json' | Sort-Object)
        @($files | Where-Object { $_ -match '^(ops|rehearsal|s2-spike|ci|docs|build|app|\.github)/' -or $_ -in 'cycle.ps1', 'README.md', '.gitignore' }) | Should -BeNullOrEmpty
        # What practice mode loads from the fakes folder, read from the code: the files ui.ps1 and the practice world name.
        $loaded = @('Clients.ps1', 'New-PracticeWorld.ps1')
        $loaded += @([regex]::Matches((Get-Content -LiteralPath (Join-Path $RepoRoot 'tests' 'pester' 'fakes' 'New-PracticeWorld.ps1') -Raw), "Join-Path \`$PSScriptRoot '([A-Za-z-]+\.ps1)'") | ForEach-Object { $_.Groups[1].Value })
        $loaded += @([regex]::Matches((Get-Content -LiteralPath (Join-Path $RepoRoot 'tests' 'pester' 'fakes' 'Clients.ps1') -Raw), "Join-Path \`$PSScriptRoot '([A-Za-z-]+\.json)'") | ForEach-Object { $_.Groups[1].Value })
        @($loaded | Sort-Object -Unique | ForEach-Object { "tests/pester/fakes/$_" }) | Should -Be @($files | Where-Object { $_ -like 'tests/*' } | Sort-Object)
    }
    It 'every script under lib and signers, every data file, the page and the two scripts are on it: a file the program loads can''t be forgotten' {
        $files = @($Rules.stamp_files.files)
        $must = @(& git -C $RepoRoot ls-files -- lib signers ui 'data/*.json' stamp.ps1 ui.ps1 '*.tf' '.terraform.lock.hcl' 'modules/*/.terraform.lock.hcl' readback.schema.json 'modules/*/scripts/*' | Where-Object { $_ -notlike 'rehearsal/*' -and $_ -notlike 'tests/*' -and $_ -notlike 'ops/*' })
        $must.Count | Should -BeGreaterThan 100
        foreach ($m in $must) { $m | Should -BeIn $files }
        foreach ($f in @($files | Where-Object { $_ -notlike 'tests/*' })) { $f | Should -BeIn $must -Because 'nothing else of the clone goes into the folder' }
    }
    It 'the publisher''s name, the upgrade code and the name of the mark are data, and the pins have their form' {
        [string] $Rules.publisher | Should -BeExactly 'avd-stamp'
        [string] $Rules.upgrade_code | Should -Match '^\{[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}\}$'
        [string] $Rules.running.prefix | Should -BeExactly 'Global\'
        [string] $Rules.powershell.sha256 | Should -Match '^[0-9a-f]{64}$'
        [string] $Rules.powershell.address | Should -Match ('^https://github\.com/PowerShell/PowerShell/releases/download/v' + [regex]::Escape([string] $Rules.powershell.version) + '/PowerShell-' + [regex]::Escape([string] $Rules.powershell.version) + '-win-x64\.zip$')
        (Get-Content -LiteralPath (Join-Path $RepoRoot '.gitignore')) | Should -Contain ('/' + [string] $Rules.build.file)
        @($Rules.licences.rows | ForEach-Object { [string] $_.name }) | Should -Be @('avd-stamp', 'PowerShell', '.NET runtime', '.NET Windows Desktop runtime', 'Microsoft Edge WebView2 SDK')
    }
}

Describe 'the plan, the laying out and the comparison (stand-ins for the ZIP, the app and the packages)' {
    BeforeAll { $script:In = New-FolderInputs; $script:F = New-TestFolder -In $In }

    It 'a folder laid out from the plan is exactly the plan: no difference either way' {
        @(Compare-StampFolder -Folder $F.Out -Plan $F.Plan -Zip $In.Zip -Version '1.2.3' -Commit $Commit) | Should -BeNullOrEmpty
        $names = @((Get-StampFolderFiles -Folder $F.Out).Keys)
        foreach ($n in 'Stamp.exe', 'pwsh/pwsh.exe', 'pwsh/Modules/One/One.psd1', 'stamp/stamp.ps1', 'stamp/ui.ps1', 'stamp/data/folder.json', 'stamp/tests/pester/fakes/Clients.ps1', 'stamp/build.json', 'licences/contents.json', 'licences/avd-stamp/LICENSE.md', 'licences/powershell/LICENSE.txt', 'licences/powershell/ThirdPartyNotices.txt', 'licences/dotnet-runtime/LICENSE.txt', 'licences/dotnet-runtime/THIRD-PARTY-NOTICES.txt', 'licences/dotnet-windowsdesktop/LICENSE.txt', 'licences/webview2/LICENSE.txt', 'licences/webview2/NOTICE.txt') { $n | Should -BeIn $names }
        @($names | Where-Object { $_ -like 'stamp/*' }).Count | Should -Be (@($Rules.stamp_files.files).Count + 1) -Because 'the listed files and the build file, nothing else'
    }
    It 'twin: <what> is found, by name' -ForEach @(
        @{ what = 'a file too many'; line = 'too many: stamp/extra.ps1'; do = { param($o) Set-Content -LiteralPath (Join-Path $o 'stamp' 'extra.ps1') -Value 'x' } }
        @{ what = 'a file too many in PowerShell''s part'; line = 'too many: pwsh/Modules/Two.psd1'; do = { param($o) Set-Content -LiteralPath (Join-Path $o 'pwsh' 'Modules' 'Two.psd1') -Value 'x' } }
        @{ what = 'a file too few'; line = 'too few: stamp/ui/ui.css'; do = { param($o) Remove-Item -LiteralPath (Join-Path $o 'stamp' 'ui' 'ui.css') } }
        @{ what = 'a file of the app too few'; line = 'too few: Stamp.dll'; do = { param($o) Remove-Item -LiteralPath (Join-Path $o 'Stamp.dll') } }
        @{ what = 'a changed file of the stamp'; line = 'differs: stamp/stamp.ps1'; do = { param($o) Add-Content -LiteralPath (Join-Path $o 'stamp' 'stamp.ps1') -Value '# changed' } }
        @{ what = 'a changed file of PowerShell'; line = 'differs: pwsh/pwsh.exe'; do = { param($o) Add-Content -LiteralPath (Join-Path $o 'pwsh' 'pwsh.exe') -Value 'x' } }
        @{ what = 'a build file with another commit'; line = 'differs: stamp/build.json'; do = { param($o) Set-Content -LiteralPath (Join-Path $o 'stamp' 'build.json') -Value (Get-StampFolderBuildText -Version '1.2.3' -Commit ('d' * 40)) -NoNewline } }
        @{ what = 'a licence text that is not its source'; line = 'differs: licences/webview2/NOTICE.txt'; do = { param($o) Add-Content -LiteralPath (Join-Path $o 'licences' 'webview2' 'NOTICE.txt') -Value 'x' } }
    ) {
        $copy = New-TestFolder -In (New-FolderInputs)
        & $do $copy.Out
        $lines = @(Compare-StampFolder -Folder $copy.Out -Plan $copy.Plan -Zip $In.Zip -Version '1.2.3' -Commit $Commit)
        $lines | Should -Contain $line
    }
    It 'the build file holds the version, the whole commit and signed: false, and nothing else, and the list of contents names each thing with version, licence, source and the sha256 of its texts' {
        $build = Get-Content -LiteralPath (Join-Path $F.Out 'stamp' 'build.json') -Raw | ConvertFrom-Json -AsHashtable
        @($build.Keys | Sort-Object) | Should -Be @('commit', 'schema_version', 'signed', 'version')
        $build.version | Should -Be '1.2.3'; $build.commit | Should -Be $Commit
        $build.signed | Should -BeOfType [bool]; $build.signed | Should -BeFalse -Because 'no build signs yet'
        $contents = Get-Content -LiteralPath (Join-Path $F.Out 'licences' 'contents.json') -Raw | ConvertFrom-Json -AsHashtable
        $contents.publisher | Should -BeExactly 'avd-stamp'
        @($contents.contents).Count | Should -Be 5
        foreach ($c in @($contents.contents)) {
            foreach ($k in 'name', 'version', 'licence', 'source') { [string] $c[$k] | Should -Not -BeNullOrEmpty -Because "$($c.name) $k" }
            @($c.texts).Count | Should -BeGreaterThan 0
            foreach ($t in @($c.texts)) { [string] $t.sha256 | Should -Be (Get-FileSha256 -Path (Join-Path $F.Out ([string] $t.file))) }
        }
        (@($contents.contents | Where-Object name -eq '.NET runtime')[0]).version | Should -Be '10.0.1'
        (@($contents.contents | Where-Object name -eq '.NET Windows Desktop runtime')[0]).version | Should -Be '10.0.2'
        (@($contents.contents | Where-Object name -eq 'avd-stamp')[0]).version | Should -Be (Get-StampVersion)
    }
    It 'refused by name: a package with a licence text that data does not name; a package that is not there; a folder that is not empty' {
        $in = New-FolderInputs
        Set-Content -LiteralPath (Join-Path $in.Packages 'microsoft.web.webview2' (Get-ChildItem -LiteralPath (Join-Path $in.Packages 'microsoft.web.webview2'))[0].Name 'LICENSE-other.txt') -Value 'x'
        Get-RefusalReason { Get-StampFolderPlan -Repo $RepoRoot -Zip $in.Zip -Published $in.Published -Packages $in.Packages } | Should -Be 'folder-licence'
        $in = New-FolderInputs
        Remove-Item -LiteralPath (Join-Path $in.Packages 'microsoft.netcore.app.runtime.win-x64') -Recurse
        Get-RefusalReason { Get-StampFolderPlan -Repo $RepoRoot -Zip $in.Zip -Published $in.Published -Packages $in.Packages } | Should -Be 'folder-licence'
        Get-RefusalReason { New-StampFolderFromPlan -Out $F.Out -Plan $F.Plan -Zip $In.Zip -Version '1.2.3' -Commit $Commit } | Should -Be 'folder-not-empty'
    }
    It 'an archive with a path that leads out of the folder is refused before a file is written' {
        $in = New-FolderInputs
        $bad = Join-Path $in.Root 'bad.zip'
        $z = [System.IO.Compression.ZipFile]::Open($bad, [System.IO.Compression.ZipArchiveMode]::Create)
        try { foreach ($n in 'pwsh.exe', 'LICENSE.txt', 'ThirdPartyNotices.txt', '../out.txt') { $w = [System.IO.StreamWriter]::new($z.CreateEntry($n).Open()); $w.Write('x'); $w.Dispose() } } finally { $z.Dispose() }
        $out = Join-Path $in.Root 'out'; $null = New-Item -ItemType Directory -Path $out
        $plan = [pscustomobject]@{ rows = @(); licences = @() }
        Get-RefusalReason { New-StampFolderFromPlan -Out $out -Plan $plan -Zip $bad -Version '1.2.3' -Commit $Commit } | Should -Be 'tools-archive-path'
        @(Get-ChildItem -LiteralPath $out -Force -Recurse) | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $in.Root 'out.txt') | Should -BeFalse
    }
    It 'PowerShell''s ZIP is refused, and deleted, when it is not the pinned one (the file is in the cache already; nothing is fetched)' {
        $cache = Join-Path $TestDrive 'cache'; $null = New-Item -ItemType Directory -Path $cache -Force
        $name = "PowerShell-{0}-{1}.zip" -f [string] $Rules.powershell.version, ([string] $Rules.powershell.sha256).Substring(0, 12)
        Set-Content -LiteralPath (Join-Path $cache $name) -Value 'not the archive'
        Get-RefusalReason { Save-StampFolderPowerShell -Cache $cache } | Should -Be 'folder-powershell-sha256'
        Test-Path -LiteralPath (Join-Path $cache $name) | Should -BeFalse
    }
}

Describe 'the commit the folder carries is the clone''s, or the build refuses' {
    It 'a clean clone: the whole commit, as git says it' {
        $c = New-Clone
        Get-StampFolderCommit -Repo $c | Should -Be ([string] (& git -C $c rev-parse HEAD))
    }
    It 'refused by name: <what>' -ForEach @(
        @{ what = 'a folder that is no clone'; reason = 'folder-no-clone'; do = { param($c) Remove-Item -LiteralPath (Join-Path $c '.git') -Recurse -Force } }
        @{ what = 'a clone with a changed file'; reason = 'folder-clone-changed'; do = { param($c) Add-Content -LiteralPath (Join-Path $c 'a.txt') -Value 'two' } }
        @{ what = 'a clone with a deleted file'; reason = 'folder-clone-changed'; do = { param($c) Remove-Item -LiteralPath (Join-Path $c 'a.txt') } }
    ) {
        $c = New-Clone
        & $do $c
        Get-RefusalReason { Get-StampFolderCommit -Repo $c } | Should -Be $reason
    }
    It 'a file git does not know (the build file of an earlier folder, a tool the tests fetched) is no change' {
        $c = New-Clone
        Set-Content -LiteralPath (Join-Path $c 'new.txt') -Value 'x'
        Get-StampFolderCommit -Repo $c | Should -Match '^[0-9a-f]{40}$'
    }
    It 'what the folder is made from is the commit: no file git does not know, and the commit''s line ends (twin: the working folder of the same clone has all of it, and git calls it unchanged)' {
        $c = New-Clone
        $commit = Get-StampFolderCommit -Repo $c
        $file = Join-Path $c 'a.txt'
        [System.IO.File]::ReadAllBytes($file) | Should -Not -Contain 13 -Because 'the commit has no CR'
        # A clone as Git for Windows makes it: every line of the working folder ends in CR LF.
        $null = & git -C $c config core.autocrlf true
        Remove-Item -LiteralPath $file
        $null = & git -C $c checkout -q -- a.txt 2>&1
        $null = New-Item -ItemType Directory -Path (Join-Path $c 'app')
        Set-Content -LiteralPath (Join-Path $c 'app' 'Stray.cs') -Value 'x'
        Set-Content -LiteralPath (Join-Path $c 'Directory.Build.props') -Value 'x'
        [System.IO.File]::ReadAllBytes($file) | Should -Contain 13 -Because 'twin: the working folder has other bytes than the commit'
        @(Get-ChildItem -LiteralPath $c -Recurse -File | ForEach-Object Name | Sort-Object) | Should -Be @('a.txt', 'Directory.Build.props', 'Stray.cs')
        Get-StampFolderCommit -Repo $c | Should -Be $commit -Because 'twin: git calls all of it unchanged'

        $work = Join-Path $TestDrive ('work-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $source = Export-StampFolderSource -Repo $c -Commit $commit -Work $work
        @(Get-ChildItem -LiteralPath $source -Recurse -File -Force | ForEach-Object Name) | Should -Be @('a.txt')
        [string] (& git -C $c hash-object --no-filters (Join-Path $source 'a.txt')) | Should -Be ([string] (& git -C $c rev-parse "${commit}:a.txt")) -Because 'the bytes of the commit'
        Get-RefusalReason { Export-StampFolderSource -Repo $c -Commit $commit -Work $work } | Should -Be 'folder-not-empty'
        Get-RefusalReason { Export-StampFolderSource -Repo $c -Commit ('0' * 40) -Work (Join-Path $work 'no-commit') } | Should -Be 'folder-no-clone'
    }
    It 'a -Work inside the clone is refused by name and nothing is written: the build would read the clone''s Directory.Build.props again (twin: a folder beside it, whose name starts the same way, is taken)' {
        $c = New-Clone; $commit = Get-StampFolderCommit -Repo $c
        foreach ($work in $c, (Join-Path $c 'work'), (Join-Path $c 'a' '..' 'work')) { Get-RefusalReason { Export-StampFolderSource -Repo $c -Commit $commit -Work $work } | Should -Be 'folder-work-in-clone' -Because $work }
        Push-Location -LiteralPath $c
        try { Get-RefusalReason { Export-StampFolderSource -Repo $c -Commit $commit -Work 'work' } | Should -Be 'folder-work-in-clone' -Because 'a relative path counts from where the caller stands' } finally { Pop-Location }
        @(Get-ChildItem -LiteralPath $c | ForEach-Object Name) | Should -Be @('a.txt')
        Export-StampFolderSource -Repo $c -Commit $commit -Work "$c-work" | Should -Be (Join-Path "$c-work" 'source')
    }
    It 'the build script takes everything from the written-out commit, never from the clone (twin: a line that publishes from the clone is found)' {
        $text = Get-Content -LiteralPath (Join-Path $RepoRoot 'build' 'New-StampFolder.ps1') -Raw
        $from = { param([string] $t) @([regex]::Matches($t, '(Publish-StampFolderApp|Get-StampFolderPlan) -Repo (\$\w+)') | ForEach-Object { $_.Groups[2].Value }) }
        & $from $text | Should -Be @('$source', '$source')
        & $from $text.Replace('Publish-StampFolderApp -Repo $source', 'Publish-StampFolderApp -Repo $repo') | Should -Contain '$repo'
    }
}

Describe 'the MSI is made from the folder''s own plan (build/Installer.ps1)' {
    BeforeAll {
        $script:In = New-FolderInputs
        $script:F = New-TestFolder -In $In
        $script:Installer = $Rules.installer
    }
    It 'the WiX source has one File row for each row of the plan, each from the folder; no wildcard and no harvested fragment' {
        $text = Get-StampInstallerSource -Plan $F.Plan -Folder $F.Out -Version '1.2.3' -Library (Join-Path $In.Root 'check.dll') -Icon (Join-Path $In.Root 'icon.ico') -ProductCode '{11111111-1111-1111-1111-111111111111}'
        $xml = [xml] $text
        $files = @($xml.GetElementsByTagName('File'))
        $files.Count | Should -Be @($F.Plan.rows).Count
        $sep = [System.IO.Path]::DirectorySeparatorChar
        @($files | ForEach-Object { [string] $_.Source } | Sort-Object) | Should -Be @($F.Plan.rows | ForEach-Object { Join-Path $F.Out ([string] $_.to).Replace('/', $sep) } | Sort-Object)
        @($xml.GetElementsByTagName('Component')).Count | Should -Be @($F.Plan.rows).Count -Because 'one component for each file, and no other'
        @($xml.GetElementsByTagName('ComponentRef')).Count | Should -Be @($F.Plan.rows).Count
        $text | Should -Not -Match '<(ComponentGroupRef|ComponentGroup|FragmentRef|Fragment|DirectoryRef|Merge|CopyFile)\b'
        @($files | Where-Object { "$([string] $_.Source)$([string] $_.Name)" -match '[*?]' }).Count | Should -Be 0
    }
    It 'the source says what was asked: one kind, for the whole PC, the upgrade code and publisher of data, one action, the Restart Manager off' {
        $text = Get-StampInstallerSource -Plan $F.Plan -Folder $F.Out -Version '1.2.3' -Library (Join-Path $In.Root 'check.dll') -Icon (Join-Path $In.Root 'icon.ico') -ProductCode '{11111111-1111-1111-1111-111111111111}'
        $xml = [xml] $text
        $product = $xml.Wix.Product
        [string] $product.UpgradeCode | Should -BeExactly ([string] $Rules.upgrade_code)
        [string] $product.Manufacturer | Should -BeExactly ([string] $Rules.publisher)
        [string] $product.Version | Should -BeExactly '1.2.3'
        [string] $product.Package.InstallScope | Should -BeExactly 'perMachine'
        $product.Package.HasAttribute('InstallPrivileges') | Should -BeFalse -Because 'limited would tell Windows not to ask for the administrator'
        $property = @{}; foreach ($p in @($product.Property)) { $property[[string] $p.Id] = [string] $p.GetAttribute('Value') }
        $property.ContainsKey('MSIINSTALLPERUSER') | Should -BeFalse; $property['MSIRESTARTMANAGERCONTROL'] | Should -Be 'Disable'
        $property.ContainsKey('REINSTALLMODE') | Should -BeFalse
        @($xml.GetElementsByTagName('CustomAction')).Count | Should -Be 1
        @($xml.GetElementsByTagName('Binary')).Count | Should -Be 1
        [string] $product.InstallExecuteSequence.Custom.InnerText | Should -BeExactly ([string] $Installer.check.condition)
        @($xml.GetElementsByTagName('AdminExecuteSequence')).Count | Should -Be 0 -Because 'an administrative install changes nothing installed and asks nothing'
        @($xml.GetElementsByTagName('RegistryValue')).Count | Should -Be 0 -Because 'the MSI writes no value of its own'
        @($xml.GetElementsByTagName('Shortcut') | ForEach-Object { [string] $_.Advertise }) | Should -Be @('yes')
        @($product.Condition | ForEach-Object { [string] $_.Message }) | Should -Be @([string] $Installer.words.older, [string] $Installer.words.same, [string] $Installer.words.whole_pc)
        $same = @($product.Upgrade.UpgradeVersion | Where-Object { [string] $_.Property -ceq 'STAMPSAME' })
        [string] $same[0].OnlyDetect | Should -Be 'yes'; [string] $same[0].Minimum | Should -Be '1.2.3'; [string] $same[0].Maximum | Should -Be '1.2.3'
        $text | Should -Not -Match 'AllowSameVersionUpgrades'
        @($product.Condition | Where-Object { [string] $_.Message -ceq [string] $Installer.words.whole_pc } | ForEach-Object { [string] $_.InnerText }) | Should -Be @('Installed OR ALLUSERS=1')
    }
    It 'a version Windows Installer can''t hold is no version: <version> is <good>' -ForEach @(
        @{ version = '0.1.0'; good = 'taken' }
        @{ version = '255.255.65535'; good = 'taken' }
        @{ version = '256.0.0'; good = 'refused' }
        @{ version = '1.256.0'; good = 'refused' }
        @{ version = '1.0.65536'; good = 'refused' }
        @{ version = '1.0'; good = 'refused' }
    ) {
        ($version -cmatch [string] $Rules.build.version_pattern) | Should -Be ($good -ceq 'taken')
    }
    It 'a plan without the program is refused by name: the Start menu entry would start nothing' {
        $less = [pscustomobject]@{ rows = @($F.Plan.rows | Where-Object { [string] $_.to -cne [string] $Rules.app.program }); licences = $F.Plan.licences }
        Get-RefusalReason { Get-StampInstallerSource -Plan $less -Folder $F.Out -Version '1.2.3' -Library 'x' -Icon 'y' -ProductCode '{11111111-1111-1111-1111-111111111111}' } | Should -Be 'installer-plan'
    }
    It 'the function holds the folder against the plan before anything else, on every system: <what> is refused by name (twin: the folder as it was laid out gets as far as the next step)' -ForEach @(
        @{ what = 'one file more'; do = { param($o) Set-Content -LiteralPath (Join-Path $o 'stamp' 'more.txt') -Value 'more' } }
        @{ what = 'one file less'; do = { param($o) Remove-Item -LiteralPath (Join-Path $o 'stamp' 'ui.ps1') } }
        @{ what = 'one file changed'; do = { param($o) Add-Content -LiteralPath (Join-Path $o 'stamp' 'ui.ps1') -Value '# changed' } }
    ) {
        $mine = New-FolderInputs
        $copy = New-TestFolder -In $mine
        $ask = { param($c, $i) New-StampInstallerFromPlan -Plan $c.Plan -Folder $c.Out -Zip $i.Zip -Version '1.2.3' -Commit $Commit -Repo $RepoRoot -Wix (Join-Path $i.Root 'no-wix') -Work (Join-Path $i.Root 'msi-work') -Out (Join-Path $i.Root 'out.msi') }
        Get-RefusalReason { & $ask $copy $mine } | Should -BeIn 'installer-windows', 'installer-wix' -Because 'the folder is its plan, so the comparison lets it through to the next step, which this test does not have'
        & $do $copy.Out
        Get-RefusalReason { & $ask $copy $mine } | Should -Be 'installer-folder-differs'
        Test-Path -LiteralPath (Join-Path $mine.Root 'out.msi') | Should -BeFalse
        (Get-Command New-StampInstallerFromPlan).Parameters.Keys | Where-Object { $_ -match 'Skip|Force|NoCompare|Trust' } | Should -BeNullOrEmpty -Because 'there is no switch that skips the comparison'
    }
    It 'the Start menu entry''s picture is the page''s own, wrapped into an .ico byte for byte (twin: a file that is no PNG of 256 by 256 is refused)' {
        $png = Join-Path $RepoRoot ([string] $Installer.icon)
        $ico = Join-Path $In.Root 'made.ico'
        New-StampInstallerIcon -Png $png -Out $ico
        $bytes = [System.IO.File]::ReadAllBytes($ico); $picture = [System.IO.File]::ReadAllBytes($png)
        $bytes.Length | Should -Be ($picture.Length + 22)
        [System.BitConverter]::ToUInt32($bytes, 14) | Should -Be $picture.Length
        [System.Convert]::ToHexString([byte[]] $bytes[22..($bytes.Length - 1)]) | Should -BeExactly ([System.Convert]::ToHexString($picture))
        Get-RefusalReason { New-StampInstallerIcon -Png (Join-Path $RepoRoot 'LICENSE.md') -Out (Join-Path $In.Root 'no.ico') } | Should -Be 'installer-plan'
        @($Rules.stamp_files.files) | Should -Contain ([string] $Installer.icon)
    }
    It 'the MSI''s name holds data''s word for an unsigned build, and none for a signed one' {
        Get-StampInstallerName -Version '1.2.3' | Should -BeExactly "Stamp-1.2.3-$([string] (Get-StampData 'ui').shell.unsigned.word).msi"
        Get-StampInstallerName -Version '1.2.3' -Signed $true | Should -BeExactly 'Stamp-1.2.3.msi'
    }
    It 'the check''s source is in the clone and its DLL is not; no file of the clone is a DLL or an MSI' {
        Test-Path -LiteralPath (Join-Path $RepoRoot ([string] $Installer.check.source)) -PathType Leaf | Should -BeTrue
        @(& git -C $RepoRoot ls-files | Where-Object { $_ -match '\.(dll|msi|exe|wixobj|cab)$' }) | Should -BeNullOrEmpty
        $source = Get-Content -LiteralPath (Join-Path $RepoRoot ([string] $Installer.check.source)) -Raw
        $source | Should -Match 'ERROR_FILE_NOT_FOUND' -Because 'only "it does not exist" means that no Stamp runs'
        $source | Should -Not -Match ([regex]::Escape([string] $Rules.upgrade_code).Trim('{', '}')) -Because 'the mark''s name comes from data at the build, not from the source'
        $source | Should -Not -Match 'MsiGetProperty\w*\([^)]*MARK' -Because 'the name is never read from a property'
    }
    It 'the tests of the real MSI are one script, and the folder''s script calls it for as long as the workflow has no step of its own for it' {
        $script = 'tests/installer/Invoke-InstallerTests.ps1'
        Test-Path -LiteralPath (Join-Path $RepoRoot $script) -PathType Leaf | Should -BeTrue
        $workflow = Get-Content -LiteralPath (Join-Path $RepoRoot '.github' 'workflows' 'ci.yml') -Raw
        $folder = Get-Content -LiteralPath (Join-Path $RepoRoot 'tests' 'folder' 'Invoke-FolderTests.ps1') -Raw
        ($workflow.Contains($script) -xor $folder.Contains('Invoke-InstallerTests.ps1')) | Should -BeTrue -Because 'every head tests the MSI, once: from the workflow, or from the folder''s script, never from both or from neither'
        $workflow | Should -Not -MatchExactly 'upload-artifact[^\n]*\n(?:[^\n]*\n){0,6}[^\n]*(\.msi|Stamp-\d|stamp-folder|stamp-msi|unpacked)' -Because 'the repo is public: no job uploads the MSI or the folder'
        $workflow | Should -Not -Match 'actions/cache'
    }
}

Describe 'the .NET runtime is pinned by version and by sha256 (stand-ins for what dotnet restore wrote and fetched)' {
    BeforeAll {
        function New-RuntimeInputs {
            # Packages as NuGet keeps them, a project.assets.json that names them as fetched, and rows that fit both.
            param([string[]] $Fetched = @('One.Runtime', 'Two.Runtime', 'The.Host', 'Some.Ref'), [string] $FetchedVersion = '1.0.7')
            $root = Join-Path $TestDrive ('rt-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            $packages = Join-Path $root 'packages'
            $rows = @(foreach ($name in 'One.Runtime', 'Two.Runtime', 'The.Host') {
                    $dir = Join-Path $packages $name.ToLowerInvariant() '1.0.7'
                    $null = New-Item -ItemType Directory -Path $dir -Force
                    $file = Join-Path $dir "$($name.ToLowerInvariant()).1.0.7.nupkg"
                    Set-Content -LiteralPath $file -Value "the package $name"
                    $row = [ordered]@{ name = $name; version = '1.0.7'; sha256 = (Get-FileSha256 -Path $file) }
                    if ($name -ceq 'The.Host') { $row['not_fetched'] = 'an SDK may bring it' }
                    $row
                })
            $assets = Join-Path $root 'project.assets.json'
            $downloads = @($Fetched | ForEach-Object { [ordered]@{ name = $_; version = $(if ($_ -ceq 'Some.Ref') { '[1.0.2, 1.0.2]' } else { "[$FetchedVersion, $FetchedVersion]" }) } })
            [ordered]@{ version = 3; project = [ordered]@{ frameworks = [ordered]@{ 'net10.0-windows7.0' = [ordered]@{ downloadDependencies = $downloads } } } } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $assets
            return @{ assets = $assets; packages = $packages; rules = [ordered]@{ property = 'RuntimeFrameworkVersion'; version = '1.0.7'; packages = $rows; compiler_only = @('Some.Ref') } }
        }
    }
    It 'every fetched package has its row, its version and its sum: one line for each, and no refusal' {
        $in = New-RuntimeInputs
        $lines = @(Assert-StampFolderRuntime -Assets $in.assets -Packages $in.packages -Rules $in.rules)
        $lines.Count | Should -Be 3
        $lines | ForEach-Object { $_ | Should -Match '^held: (One\.Runtime|Two\.Runtime|The\.Host) 1\.0\.7 sha256 [0-9a-f]{64}$' }
    }
    It 'twin: a wrong sum is refused, folder-runtime-sha256, and the package is named' {
        $in = New-RuntimeInputs
        $in.rules.packages[1].sha256 = 'f' * 64
        Get-RefusalReason { Assert-StampFolderRuntime -Assets $in.assets -Packages $in.packages -Rules $in.rules } | Should -Be 'folder-runtime-sha256'
        $in = New-RuntimeInputs
        Add-Content -LiteralPath (Join-Path $in.packages 'one.runtime' '1.0.7' 'one.runtime.1.0.7.nupkg') -Value 'one byte more'
        Get-RefusalReason { Assert-StampFolderRuntime -Assets $in.assets -Packages $in.packages -Rules $in.rules } | Should -Be 'folder-runtime-sha256' -Because 'the file in NuGet''s folder was changed'
    }
    It 'twin: a row taken out is refused, folder-runtime-no-row: a fetched package without a row never gets into the folder' {
        $in = New-RuntimeInputs
        $in.rules.packages = @($in.rules.packages | Where-Object { [string] $_.name -cne 'Two.Runtime' })
        Get-RefusalReason { Assert-StampFolderRuntime -Assets $in.assets -Packages $in.packages -Rules $in.rules } | Should -Be 'folder-runtime-no-row'
        $new = New-RuntimeInputs -Fetched @('One.Runtime', 'Two.Runtime', 'The.Host', 'Some.Ref', 'A.New.Pack')
        Get-RefusalReason { Assert-StampFolderRuntime -Assets $new.assets -Packages $new.packages -Rules $new.rules } | Should -Be 'folder-runtime-no-row' -Because 'a package nobody has seen yet has no row either'
    }
    It 'another version than data''s is refused, folder-runtime-version' {
        $in = New-RuntimeInputs -FetchedVersion '1.0.8'
        Get-RefusalReason { Assert-StampFolderRuntime -Assets $in.assets -Packages $in.packages -Rules $in.rules } | Should -Be 'folder-runtime-version'
    }
    It 'a row that was not fetched is refused, folder-runtime-missing; only a row that says why may be missing, and it is said' {
        $in = New-RuntimeInputs -Fetched @('One.Runtime', 'The.Host', 'Some.Ref')
        Get-RefusalReason { Assert-StampFolderRuntime -Assets $in.assets -Packages $in.packages -Rules $in.rules } | Should -Be 'folder-runtime-missing'
        $in = New-RuntimeInputs -Fetched @('One.Runtime', 'Two.Runtime', 'Some.Ref')
        $lines = @(Assert-StampFolderRuntime -Assets $in.assets -Packages $in.packages -Rules $in.rules)
        @($lines | Where-Object { $_ -match '^not fetched here: The\.Host 1\.0\.7 \(an SDK may bring it\)$' }).Count | Should -Be 1
        $in = New-RuntimeInputs
        Remove-Item -LiteralPath (Join-Path $in.packages 'two.runtime' '1.0.7' 'two.runtime.1.0.7.nupkg')
        Get-RefusalReason { Assert-StampFolderRuntime -Assets $in.assets -Packages $in.packages -Rules $in.rules } | Should -Be 'folder-runtime-missing' -Because 'named as fetched, and its file is not in NuGet''s folder'
    }
    It 'data: one version for the property and for every row, a sha256 for every row, both runtimes and the app host among them' {
        $runtime = $Rules.app.runtime
        [string] $runtime.property | Should -BeExactly 'RuntimeFrameworkVersion'
        [string] $runtime.version | Should -Match '^10\.0\.\d+$'
        Get-StampFolderRuntimeArgument | Should -BeExactly "-p:RuntimeFrameworkVersion=$($runtime.version)"
        foreach ($row in @($runtime.packages)) {
            [string] $row.version | Should -BeExactly ([string] $runtime.version) -Because $row.name
            [string] $row.sha256 | Should -Match '^[0-9a-f]{64}$' -Because $row.name
        }
        $names = @($runtime.packages | ForEach-Object { [string] $_.name })
        foreach ($n in 'Microsoft.NETCore.App.Runtime.win-x64', 'Microsoft.WindowsDesktop.App.Runtime.win-x64', 'Microsoft.NETCore.App.Host.win-x64') { $n | Should -BeIn $names }
        foreach ($n in 'Microsoft.NETCore.App.Runtime.win-x64', 'Microsoft.WindowsDesktop.App.Runtime.win-x64') { @($runtime.packages | Where-Object { [string] $_.name -ceq $n })[0].Contains('not_fetched') | Should -BeFalse -Because "$n is always fetched: no SDK brings a runtime for the folder" }
        foreach ($row in @($Rules.licences.rows | Where-Object { $_.Contains('framework') })) { [string] $row.package | Should -BeIn $names -Because 'what the folder hands on of .NET has its row' }
    }
    It 'the build restores with data''s version, holds the packages, and only then publishes without a second restore' {
        $text = Get-Content -LiteralPath (Join-Path $RepoRoot 'build' 'Folder.ps1') -Raw
        $body = $text.Substring($text.IndexOf('function Publish-StampFolderApp {'))
        $restore = $body.IndexOf("@('restore', `$project)"); $held = $body.IndexOf('Assert-StampFolderRuntime -Assets'); $publish = $body.IndexOf("@('publish', `$project, '--no-restore')")
        $restore | Should -BeGreaterThan 0
        $held | Should -BeGreaterThan $restore
        $publish | Should -BeGreaterThan $held
        @([regex]::Matches($body.Substring(0, $body.IndexOf('function Test-StampSigned {')), '\$runtime,')).Count | Should -Be 2 -Because 'restore and publish both get the version'
    }
}

Describe 'signing is one switch in data, and it says off' {
    BeforeAll {
        $script:On = [ordered]@{ on = $true; hash = 'SHA256'; timestamp = ''; scripts = '\.ps1$' }
        function New-Unsigned { $f = Join-Path $TestDrive ('p-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1'); Set-Content -LiteralPath $f -Value "'a script'"; return $f }
    }
    It 'off: nothing is signed, the file keeps its bytes, the build file says signed false and the MSI''s name carries data''s word' {
        $Rules.signing.on | Should -BeOfType [bool]
        $Rules.signing.on | Should -BeFalse
        $f = New-Unsigned; $was = Get-FileSha256 -Path $f
        Invoke-StampSigning -Files @($f) | Should -BeFalse
        Invoke-StampSigning -Files @($f) -Certificate ('A' * 40) | Should -BeFalse -Because 'off is off, with a certificate too'
        Get-FileSha256 -Path $f | Should -Be $was
        (Get-StampFolderBuildText -Version '1.2.3' -Commit $Commit | ConvertFrom-Json).signed | Should -BeFalse
        Get-StampInstallerName -Version '1.2.3' -Signed (Test-StampSigned -Path $f) | Should -Match ([regex]::Escape([string] (Get-StampData 'ui').shell.unsigned.word))
    }
    It 'no service, no key and no secret is named: the timestamp''s address is empty, and data names nothing else' {
        [string] $Rules.signing.timestamp | Should -BeExactly ''
        @($Rules.signing.Keys | Sort-Object) | Should -Be @('comment', 'hash', 'on', 'scripts', 'timestamp')
    }
    It 'on, without a certificate: the build fails by name, signing-no-certificate, and the file keeps its bytes' {
        $f = New-Unsigned; $was = Get-FileSha256 -Path $f
        Get-RefusalReason { Invoke-StampSigning -Files @($f) -Rules $On } | Should -Be 'signing-no-certificate'
        Get-RefusalReason { Invoke-StampSigning -Files @($f) -Certificate '' -Rules $On } | Should -Be 'signing-no-certificate'
        Get-FileSha256 -Path $f | Should -Be $was
    }
    It 'on, with a thumbprint no store here holds: refused by name (on Windows signing-no-certificate; anywhere else nobody can sign at all)' {
        $f = New-Unsigned
        Get-RefusalReason { Invoke-StampSigning -Files @($f) -Certificate ('0' * 40) -Rules $On } | Should -Be $(if ($IsWindows) { 'signing-no-certificate' } else { 'signing-windows' })
    }
    It 'a switch that is not exactly true is off (the text "true", 1)' {
        $f = New-Unsigned
        foreach ($v in 'true', 1, $null) { Invoke-StampSigning -Files @($f) -Rules ([ordered]@{ on = $v; hash = 'SHA256'; timestamp = ''; scripts = '\.ps1$' }) | Should -BeFalse }
    }
    It 'signed is read from the file, never from the switch: an unsigned program is not signed with the switch on, and the build file says false' {
        $f = New-Unsigned
        Test-StampSigned -Path $f | Should -BeFalse
        Test-StampSigned -Path (Join-Path $TestDrive 'not-there.exe') | Should -BeFalse
        (Get-StampFolderBuildText -Version '1.2.3' -Commit $Commit -Signed (Test-StampSigned -Path $f) | ConvertFrom-Json).signed | Should -BeFalse
        (Get-StampFolderBuildText -Version '1.2.3' -Commit $Commit -Signed $true | ConvertFrom-Json).signed | Should -BeTrue -Because 'only what was read from the program is handed in'
        $folder = Get-Content -LiteralPath (Join-Path $RepoRoot 'build' 'New-StampFolder.ps1') -Raw
        $folder | Should -Match '\$signed = Test-StampSigned -Path \(Join-Path \$published'
        $folder | Should -Not -Match '-Signed \$on'
    }
    It 'what the first half signs: the program, its library and every script of the stamp, as the copies under the work folder; no data file' {
        $files = @(Get-StampSigningFiles -Source (Join-Path $TestDrive 'source') -Published (Join-Path $TestDrive 'published'))
        $files | Should -Contain (Join-Path $TestDrive 'published' 'Stamp.exe')
        $files | Should -Contain (Join-Path $TestDrive 'published' 'Stamp.dll')
        $files | Should -Contain (Join-Path $TestDrive 'source' 'stamp.ps1')
        $files | Should -Contain (Join-Path $TestDrive 'source' 'lib' 'Common.ps1')
        $files.Count | Should -Be (2 + @($Rules.stamp_files.files | Where-Object { $_ -like '*.ps1' }).Count)
        @($files | Where-Object { $_ -like '*.json' -or $_ -like '*.tf' }).Count | Should -Be 0
    }
    It 'the step stands before the plan, and the MSI''s half after the MSI is made and before its sha256 is taken' {
        $folder = Get-Content -LiteralPath (Join-Path $RepoRoot 'build' 'New-StampFolder.ps1') -Raw
        $folder.IndexOf('Invoke-StampSigning -Files') | Should -BeGreaterThan $folder.IndexOf('Publish-StampFolderApp -Repo')
        $folder.IndexOf('Get-StampFolderPlan -Repo') | Should -BeGreaterThan $folder.IndexOf('Invoke-StampSigning -Files') -Because 'a folder signed after the comparison would fail it for ever'
        $msi = Get-Content -LiteralPath (Join-Path $RepoRoot 'build' 'New-StampInstaller.ps1') -Raw
        $msi.IndexOf('Invoke-StampSigning -Files') | Should -BeGreaterThan $msi.IndexOf('New-StampInstallerFromPlan -Plan')
        $msi.IndexOf('Get-FileSha256 -Path $made.msi') | Should -BeGreaterThan $msi.IndexOf('Invoke-StampSigning -Files')
    }
    It 'a folder whose build file says another thing about signed than the build read is not its plan' {
        $in = New-FolderInputs
        $plan = Get-StampFolderPlan -Repo $RepoRoot -Zip $in.zip -Published $in.published -Packages $in.packages
        $out = Join-Path $TestDrive ('signed-' + [guid]::NewGuid().ToString('N').Substring(0, 8)); $null = New-Item -ItemType Directory -Path $out
        New-StampFolderFromPlan -Out $out -Plan $plan -Zip $in.zip -Version '1.2.3' -Commit $Commit
        @(Compare-StampFolder -Folder $out -Plan $plan -Zip $in.zip -Version '1.2.3' -Commit $Commit) | Should -BeNullOrEmpty
        @(Compare-StampFolder -Folder $out -Plan $plan -Zip $in.zip -Version '1.2.3' -Commit $Commit -Signed $true) | Should -Be @("differs: $([string] $Rules.parts.stamp)/$([string] $Rules.build.file)")
    }
}

Describe 'the real folder, on Windows (tests/folder)' -Skip:(-not $IsWindows) {
    It 'runs as the CI job "installer" when the workflow has it; until then it runs from here, by the same one script' {
        $workflow = Get-Content -LiteralPath (Join-Path $RepoRoot '.github' 'workflows' 'ci.yml') -Raw
        $script = 'tests/folder/Invoke-FolderTests.ps1'
        Test-Path -LiteralPath (Join-Path $RepoRoot $script) -PathType Leaf | Should -BeTrue
        if ($workflow -match '(?m)^  installer:' -and $workflow.Contains($script)) {
            Write-Host 'folder: the workflow has the job "installer"; the folder''s tests run there'
            return
        }
        Write-Host 'folder: the workflow has no job "installer" yet; the folder''s tests run from here'
        $out = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $RepoRoot $script) 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
        $out | ForEach-Object { Write-Host "folder| $_" }
        $code | Should -Be 0 -Because 'tests/folder/Invoke-FolderTests.ps1 ended with a fault; its lines are above'
    }
}
