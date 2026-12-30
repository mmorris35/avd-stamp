# What the release workflow decides (build/Release.ps1, build/New-StampRelease.ps1), on every system:
# whether a run may make a release, in clones made here for the test; the files and SHA256SUMS; the draft, through the
# real transport (lib/clients/Http.ps1) with scripted answers, so nothing is sent to GitHub; the workflow file's own
# rules; and the twin of "one skipped test makes a release run red". tests/release/Invoke-ReleaseTests.ps1 runs this
# file; it is not part of the suite's own list (tests/pester). No tag and no release is made.
BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
    . (Join-Path $RepoRoot 'lib' 'Common.ps1')
    . (Join-Path $RepoRoot 'lib' 'clients' 'Http.ps1')
    . (Join-Path $RepoRoot 'build' 'Release.ps1')
    $script:Rules = Get-StampData 'folder'
    $script:Repository = [string] (Get-StampData 'live-clients').releases.repository
    $script:Pwsh = (Get-Process -Id $PID).Path

    function Get-RefusalReason {
        param([scriptblock] $Do)
        try { & $Do | Out-Null } catch {
            $ex = $_.Exception
            while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if ($ex -is [StampRefusal]) { $script:LastRefusal = [string] $ex.Message; return [string] $ex.Reason }
            throw
        }
        return 'no refusal'
    }
    function Invoke-Git {
        param([string] $In, [string[]] $Arguments)
        $said = & git -C $In -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false -c tag.gpgsign=false -c init.defaultBranch=main -c advice.detachedHead=false @Arguments 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') in ${In}: $said" }
    }
    function New-ReleaseClone {
        # A repository that stands in for GitHub's, with one commit on main that holds data/version.json (and, with
        # -WithScripts, this clone's build, lib and data, so that its own build/New-StampRelease.ps1 can be run), and a
        # clone of it, which is what the workflow's checkout is. -Origin and -Clone change each of them before the test.
        param([string] $Version = '0.1.0', [Alias('Origin')][scriptblock] $AtOrigin, [Alias('Clone')][scriptblock] $AtClone, [switch] $WithScripts)
        $root = Join-Path $TestDrive ('rel-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $first = Join-Path $root 'origin'; $second = Join-Path $root 'clone'
        $null = New-Item -ItemType Directory -Path (Join-Path $first 'data') -Force
        Invoke-Git $first @('init', '-q', '-b', 'main')
        if ($WithScripts) { foreach ($d in 'build', 'lib', 'data') { Copy-Item -LiteralPath (Join-Path $RepoRoot $d) -Destination $first -Recurse -Force } }
        [ordered]@{ schema_version = 1; version = $Version } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $first 'data' 'version.json')
        Invoke-Git $first @('add', '-A'); Invoke-Git $first @('commit', '-q', '-m', 'one')
        if ($AtOrigin) { & $AtOrigin $first }
        Invoke-Git $root @('clone', '-q', $first, $second)
        if ($AtClone) { & $AtClone $second }
        return $second
    }
    function Add-Commit {
        param([string] $In, [string] $Name = 'more.txt')
        Set-Content -LiteralPath (Join-Path $In $Name) -Value ([guid]::NewGuid().ToString())
        Invoke-Git $In @('add', '-A'); Invoke-Git $In @('commit', '-q', '-m', "adds $Name")
    }
    function New-ReleaseFolder {
        # The files of a release as the build step leaves them: a stand-in MSI, the list of contents, SHA256SUMS.
        $dir = Join-Path $TestDrive ('files-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Path $dir
        [System.IO.File]::WriteAllBytes((Join-Path $dir 'Stamp-0.1.0-UNSIGNED.msi'), [byte[]] (1..200))
        Set-Content -LiteralPath (Join-Path $dir 'Stamp-0.1.0-contents.json') -Value '{"contents":[]}'
        $null = Write-StampReleaseSums -Folder $dir
        return $dir
    }
    function New-Scripted {
        # The real client around a transport that answers from a list and writes down what it was asked, as it was on the
        # wire (the token's header too: Send-LiveRequest empties it afterwards, so it is copied here).
        param([object[]] $Answers)
        $seen = [System.Collections.Generic.List[object]]::new()
        $queue = [System.Collections.Generic.Queue[object]]::new()
        foreach ($a in $Answers) { $queue.Enqueue($a) }
        $transport = {
            param($Request)
            $headers = @{}; foreach ($k in @($Request.headers.Keys)) { $headers[[string] $k] = [string] $Request.headers[$k] }
            $bytes = $(if ($Request.Contains('bytes')) { [byte[]] $Request.bytes } else { $null })
            $seen.Add([pscustomobject]@{ method = [string] $Request.method; url = [string] $Request.url; headers = $headers; body = [string] $Request.body; content_type = [string] $Request.content_type; bytes = $bytes })
            if ($queue.Count -eq 0) { throw 'the test scripted no more answers' }
            $next = $queue.Dequeue()
            return [ordered]@{ status = [int] $next.status; headers = @{}; body = [string] $next.body }
        }.GetNewClosure()
        return [pscustomobject]@{ Client = (New-StampReleaseClient -Token 'the-test-token' -Transport $transport); Seen = $seen }
    }
    function Get-ListBody {
        # A page of the list of releases: -Count rows of other tags, then one row for each of -Tags.
        param([int] $Count = 0, [string[]] $Tags = @(), [bool] $Draft = $true)
        $rows = @(for ($n = 0; $n -lt $Count; $n++) { [ordered]@{ id = 1000 + $n; tag_name = "v9.9.$n"; draft = $false } }) + @($Tags | ForEach-Object { [ordered]@{ id = 5; tag_name = $_; draft = $Draft } })
        return (ConvertTo-Json -InputObject @($rows) -Depth 4 -Compress)
    }
    $script:Made = '{"id":77,"draft":true,"tag_name":"v0.1.0","upload_url":"https://evil.example/upload{?name,label}"}'
}

Describe 'may this run make a release (Get-StampReleasePlan), in clones made for the test' {
    It 'a tag v and the version, on main: the run publishes, and says tag, version and commit' {
        $clone = New-ReleaseClone -Origin { param($o) Invoke-Git $o @('tag', 'v0.1.0') } -Clone { param($c) Invoke-Git $c @('checkout', '-q', 'v0.1.0') }
        $plan = Get-StampReleasePlan -Repo $clone -By 'push' -RefType 'tag' -RefName 'v0.1.0'
        $plan.publish | Should -BeTrue
        $plan.tag | Should -BeExactly 'v0.1.0'
        $plan.version | Should -BeExactly '0.1.0'
        $plan.commit | Should -Match '^[0-9a-f]{40}$'
    }
    It 'an annotated tag, and a tag on a commit that main has gone past, are on main too' {
        $clone = New-ReleaseClone -Origin { param($o) Invoke-Git $o @('tag', '-a', '-m', 'the release', 'v0.1.0'); Add-Commit $o } -Clone { param($c) Invoke-Git $c @('checkout', '-q', 'v0.1.0') }
        (Get-StampReleasePlan -Repo $clone -By 'push' -RefType 'tag' -RefName 'v0.1.0').publish | Should -BeTrue
    }
    It 'the tag and the version differ (<name>): refused, release-tag-version' -ForEach @(@{ name = 'v0.1.1' }, @{ name = '0.1.0' }, @{ name = 'V0.1.0' }, @{ name = 'v0.1.0-rc1' }, @{ name = 'v0.1.0; echo x' }, @{ name = '$(Get-Date)' }, @{ name = '' }) {
        $clone = New-ReleaseClone -Origin { param($o) Invoke-Git $o @('tag', 'v0.1.0'); Invoke-Git $o @('tag', 'v0.1.1'); Invoke-Git $o @('tag', '0.1.0') } -Clone { param($c) Invoke-Git $c @('checkout', '-q', 'v0.1.0') }
        Get-RefusalReason { Get-StampReleasePlan -Repo $clone -By 'push' -RefType 'tag' -RefName $name } | Should -Be 'release-tag-version'
    }
    It 'a version Windows Installer cannot hold (<version>): refused, release-version, by the one pattern the MSI''s build reads' -ForEach @(@{ version = '0.1.70000' }, @{ version = '256.0.0' }, @{ version = '1.2' }, @{ version = '1.2.3.4' }, @{ version = '1.2.3-rc1' }) {
        $script:TagNow = "v$version"
        $clone = New-ReleaseClone -Version $version -Origin { param($o) Invoke-Git $o @('tag', $TagNow) } -Clone { param($c) Invoke-Git $c @('checkout', '-q', $TagNow) }
        Get-RefusalReason { Get-StampReleasePlan -Repo $clone -By 'push' -RefType 'tag' -RefName $TagNow } | Should -Be 'release-version'
        $version | Should -Not -Match ([string] $Rules.build.version_pattern) -Because 'the pattern is data/folder.json build.version_pattern, and there is no second one'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'build' 'Release.ps1') -Raw) | Should -Match 'build\.version_pattern'
    }
    It 'the tag''s commit is not on main: refused, release-not-on-main; twin: the same commit once main holds it is taken' {
        $script:OnSide = { param($o) Invoke-Git $o @('checkout', '-q', '-b', 'side'); Add-Commit $o; Invoke-Git $o @('tag', 'v0.1.0'); Invoke-Git $o @('checkout', '-q', 'main') }
        $clone = New-ReleaseClone -Origin $OnSide -Clone { param($c) Invoke-Git $c @('checkout', '-q', 'v0.1.0') }
        Get-RefusalReason { Get-StampReleasePlan -Repo $clone -By 'push' -RefType 'tag' -RefName 'v0.1.0' } | Should -Be 'release-not-on-main'
        $LastRefusal | Should -Match 'is not on the branch main'
        $merged = { param($o) & $OnSide $o; Invoke-Git $o @('merge', '-q', '--ff-only', 'side') }
        $twin = New-ReleaseClone -Origin $merged -Clone { param($c) Invoke-Git $c @('checkout', '-q', 'v0.1.0') }
        (Get-StampReleasePlan -Repo $twin -By 'push' -RefType 'tag' -RefName 'v0.1.0').publish | Should -BeTrue
    }
    It 'a clone that does not know main is refused the same way' {
        $clone = New-ReleaseClone -Origin { param($o) Invoke-Git $o @('tag', 'v0.1.0') } -Clone { param($c) Invoke-Git $c @('checkout', '-q', 'v0.1.0'); Invoke-Git $c @('update-ref', '-d', 'refs/remotes/origin/main') }
        Get-RefusalReason { Get-StampReleasePlan -Repo $clone -By 'push' -RefType 'tag' -RefName 'v0.1.0' } | Should -Be 'release-not-on-main'
    }
    It 'the tag names another commit than the one that is checked out: refused, release-tag-commit' {
        $clone = New-ReleaseClone -Origin { param($o) Invoke-Git $o @('tag', 'v0.1.0'); Add-Commit $o }
        Get-RefusalReason { Get-StampReleasePlan -Repo $clone -By 'push' -RefType 'tag' -RefName 'v0.1.0' } | Should -Be 'release-tag-commit'
    }
    It 'started by something else (<by>, <kind>): refused, release-event' -ForEach @(@{ by = 'push'; kind = 'branch' }, @{ by = 'pull_request'; kind = 'branch' }, @{ by = 'schedule'; kind = 'branch' }, @{ by = ''; kind = '' }, @{ by = 'PUSH'; kind = 'tag' }) {
        $clone = New-ReleaseClone -Origin { param($o) Invoke-Git $o @('tag', 'v0.1.0') }
        Get-RefusalReason { Get-StampReleasePlan -Repo $clone -By $by -RefType $kind -RefName 'v0.1.0' } | Should -Be 'release-event'
    }
    It 'by hand from main, at its head: everything is made and nothing is published' {
        $clone = New-ReleaseClone
        $plan = Get-StampReleasePlan -Repo $clone -By 'workflow_dispatch' -RefType 'branch' -RefName 'main'
        $plan.publish | Should -BeFalse
    }
    It 'by hand from anything but main''s own head: refused, release-not-main' {
        $side = New-ReleaseClone -Clone { param($c) Invoke-Git $c @('checkout', '-q', '-b', 'side'); Add-Commit $c }
        Get-RefusalReason { Get-StampReleasePlan -Repo $side -By 'workflow_dispatch' -RefType 'branch' -RefName 'side' } | Should -Be 'release-not-main'
        Get-RefusalReason { Get-StampReleasePlan -Repo $side -By 'workflow_dispatch' -RefType 'branch' -RefName 'main' } | Should -Be 'release-not-main' -Because 'the name says main, and the commit is not main''s'
        $tag = New-ReleaseClone -Origin { param($o) Invoke-Git $o @('tag', 'v0.1.0') }
        Get-RefusalReason { Get-StampReleasePlan -Repo $tag -By 'workflow_dispatch' -RefType 'tag' -RefName 'v0.1.0' } | Should -Be 'release-not-main' -Because 'by hand, a tag publishes nothing either'
    }
}

Describe 'the steps as the workflow calls them (build/New-StampRelease.ps1 of a clone made for the test)' {
    BeforeAll {
        function Invoke-Step {
            param([string] $Clone, [string[]] $Arguments, [hashtable] $Environment)
            $output = Join-Path $TestDrive ('out-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            $was = @{}
            $set = @{ GITHUB_OUTPUT = $output; GH_TOKEN = $null; STAMP_RELEASE_EVENT = $null; STAMP_RELEASE_REF_TYPE = $null; STAMP_RELEASE_REF_NAME = $null }
            foreach ($k in @($Environment.Keys)) { $set[$k] = $Environment[$k] }
            foreach ($k in @($set.Keys)) { $was[$k] = [System.Environment]::GetEnvironmentVariable($k); [System.Environment]::SetEnvironmentVariable($k, $set[$k]) }
            try {
                $said = @(& $Pwsh -NoProfile -NonInteractive -File (Join-Path $Clone 'build' 'New-StampRelease.ps1') @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
                return [pscustomobject]@{ exit = $LASTEXITCODE; said = $said; output = $(if (Test-Path -LiteralPath $output) { (Get-Content -LiteralPath $output -Raw).Trim() } else { '' }) }
            } finally { foreach ($k in @($was.Keys)) { [System.Environment]::SetEnvironmentVariable($k, $was[$k]) } }
        }
        $script:Tagged = New-ReleaseClone -WithScripts -Origin { param($o) Invoke-Git $o @('tag', 'v0.1.0') } -Clone { param($c) Invoke-Git $c @('checkout', '-q', 'v0.1.0') }
        $script:OfTag = @{ STAMP_RELEASE_EVENT = 'push'; STAMP_RELEASE_REF_TYPE = 'tag'; STAMP_RELEASE_REF_NAME = 'v0.1.0' }
        $script:ByHand = @{ STAMP_RELEASE_EVENT = 'workflow_dispatch'; STAMP_RELEASE_REF_TYPE = 'branch'; STAMP_RELEASE_REF_NAME = 'main' }
    }
    It 'check, on the tag: ends with 0 and tells the workflow publish=true' {
        $r = Invoke-Step -Clone $Tagged -Arguments @('-Step', 'check') -Environment $OfTag
        $r.exit | Should -Be 0 -Because $r.said
        $r.output | Should -BeExactly 'publish=true'
    }
    It 'check, by hand from main: ends with 0 and tells the workflow publish=false, so the last two steps do not run' {
        $clone = New-ReleaseClone -WithScripts
        $r = Invoke-Step -Clone $clone -Arguments @('-Step', 'check') -Environment $ByHand
        $r.exit | Should -Be 0 -Because $r.said
        $r.output | Should -BeExactly 'publish=false'
    }
    It 'check, with a tag that is not the version: ends with 2, names the refusal, and tells the workflow nothing' {
        $r = Invoke-Step -Clone $Tagged -Arguments @('-Step', 'check') -Environment @{ STAMP_RELEASE_EVENT = 'push'; STAMP_RELEASE_REF_TYPE = 'tag'; STAMP_RELEASE_REF_NAME = 'v0.2.0' }
        $r.exit | Should -Be 2
        $r.said | Should -Match 'refused: release-tag-version'
        $r.output | Should -BeExactly ''
    }
    It 'draft, by hand: refused before anything is looked up or sent, even with a token (twin of the workflow''s own condition)' {
        $clone = New-ReleaseClone -WithScripts
        $r = Invoke-Step -Clone $clone -Arguments @('-Step', 'draft', '-Out', (New-ReleaseFolder)) -Environment ($ByHand + @{ GH_TOKEN = 'the-test-token' })
        $r.exit | Should -Be 2
        $r.said | Should -Match 'refused: release-event'
        $r.said | Should -Not -Match 'the-test-token'
    }
    It 'draft, on the tag, without a token: refused by name, nothing is sent' {
        $r = Invoke-Step -Clone $Tagged -Arguments @('-Step', 'draft', '-Out', (New-ReleaseFolder)) -Environment $OfTag
        $r.exit | Should -Be 2
        $r.said | Should -Match 'refused: release-no-token'
    }
    It 'the build step runs both test scripts of the installer and keeps the tested MSI; both scripts let no test be skipped, and the app''s file has its one number' {
        $step = Get-Content -LiteralPath (Join-Path $RepoRoot 'build' 'New-StampRelease.ps1') -Raw
        $step | Should -Match "'tests' 'folder' 'Invoke-FolderTests\.ps1'\)"
        $step | Should -Match "'tests' 'installer' 'Invoke-InstallerTests\.ps1'\) -Keep \`$Out"
        $folder = Get-Content -LiteralPath (Join-Path $RepoRoot 'tests' 'folder' 'Invoke-FolderTests.ps1') -Raw
        $folder | Should -Match "-NothingSkipped -Path \(Join-Path \`$PSScriptRoot 'Folder\.Tests\.ps1'\)"
        $folder | Should -Match "-Skipped \`$appSkipped -Path \(Join-Path \`$repo 'tests' 'pester' 'AppShell\.Tests\.ps1'\)"
        $folder | Should -Match '(?m)^\$appSkipped = \d+\r?$'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'tests' 'installer' 'Invoke-InstallerTests.ps1') -Raw) | Should -Match "-NothingSkipped -Path \(Join-Path \`$PSScriptRoot 'Installer\.Tests\.ps1'\)"
    }
}

Describe 'one skipped test makes the run red (the pinned harness itself, in a child, as the installer''s scripts call it)' {
    BeforeAll {
        # The pinned packages this run has checked already, in a folder of the child's own: the modules above are in use.
        $from = $(if ($env:STAMP_RELEASE_TOOLS) { $env:STAMP_RELEASE_TOOLS } else { Split-Path -Parent (Split-Path -Parent (Split-Path -Parent ((Get-Module -Name Pester | Select-Object -First 1).Path))) })
        $script:ChildTools = Join-Path $TestDrive 'psmodules'
        $null = New-Item -ItemType Directory -Path $ChildTools
        Get-ChildItem -LiteralPath $from -Filter '*.nupkg' -File | Copy-Item -Destination $ChildTools
        function Invoke-Harness {
            param([string] $Tests, [string[]] $Arguments = @())
            $file = Join-Path $TestDrive ('twin-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.Tests.ps1')
            Set-Content -LiteralPath $file -Value $Tests
            $said = @(& $Pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 'tests' 'pester' 'Invoke-Tests.ps1') -SkipAnalyzer -ToolsDir $ChildTools -Path $file @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
            return [pscustomobject]@{ exit = $LASTEXITCODE; said = $said }
        }
        $script:OneSkipped = "Describe 'd' { It 'waits' -Skip { 1 | Should -Be 1 }; It 'passes' { 1 | Should -Be 1 } }"
        $script:AllRun = "Describe 'd' { It 'passes' { 1 | Should -Be 1 }; It 'passes too' { 1 | Should -Be 1 } }"
    }
    It 'with -NothingSkipped, one skipped test ends the run with 1 and is named; twin: every test run ends with 0' {
        $r = Invoke-Harness -Tests $OneSkipped -Arguments @('-NothingSkipped')
        $r.exit | Should -Be 1 -Because $r.said
        $r.said | Should -Match 'pester: FAULT: 1 skipped test\(s\) where none may be'
        (Invoke-Harness -Tests $AllRun -Arguments @('-NothingSkipped')).exit | Should -Be 0
    }
    It 'twin: without -NothingSkipped the same skipped test is no fault, so the rule is what makes the run red' {
        (Invoke-Harness -Tests $OneSkipped).exit | Should -Be 0
    }
    It 'with -Skipped n, exactly n skipped tests are no fault and any other number ends the run with 1' {
        (Invoke-Harness -Tests $OneSkipped -Arguments @('-Skipped', '1')).exit | Should -Be 0
        $r = Invoke-Harness -Tests $OneSkipped -Arguments @('-Skipped', '2')
        $r.exit | Should -Be 1
        $r.said | Should -Match 'pester: FAULT: 1 skipped test\(s\), and exactly 2 are skipped by design'
        (Invoke-Harness -Tests $AllRun -Arguments @('-Skipped', '1')).exit | Should -Be 1
    }
}

Describe 'the files of a release and SHA256SUMS' {
    It 'the tested MSI and the folder''s list of contents are kept under data''s names, and nothing else' {
        $folder = Join-Path $TestDrive 'laid-out'; $licences = Join-Path $folder ([string] $Rules.parts.licences)
        $null = New-Item -ItemType Directory -Path $licences -Force
        Set-Content -LiteralPath (Join-Path $licences ([string] $Rules.licences.contents)) -Value '{"contents":[1]}'
        Set-Content -LiteralPath (Join-Path $folder 'Stamp.exe') -Value 'program'
        $msi = Join-Path $TestDrive 'Stamp-1.2.3-UNSIGNED.msi'; Set-Content -LiteralPath $msi -Value 'msi'
        $to = Join-Path $TestDrive 'kept'
        $sha = Get-FileSha256 -Path $msi
        Save-StampReleaseFiles -Msi $msi -Sha256 $sha -Folder $folder -Version '1.2.3' -To $to
        @(Get-ChildItem -LiteralPath $to | Sort-Object Name | ForEach-Object Name) | Should -Be @('Stamp-1.2.3-contents.json', 'Stamp-1.2.3-UNSIGNED.msi')
        (Get-FileSha256 -Path (Join-Path $to 'Stamp-1.2.3-UNSIGNED.msi')) | Should -Be (Get-FileSha256 -Path $msi)
        (Get-FileSha256 -Path (Join-Path $to 'Stamp-1.2.3-contents.json')) | Should -Be (Get-FileSha256 -Path (Join-Path $licences ([string] $Rules.licences.contents)))
        Get-RefusalReason { Save-StampReleaseFiles -Msi $msi -Sha256 $sha -Folder $folder -Version '1.2.3' -To $to } | Should -Be 'folder-not-empty' -Because 'nothing is written over'
        Get-RefusalReason { Save-StampReleaseFiles -Msi $msi -Sha256 $sha -Folder (Join-Path $TestDrive 'nowhere') -Version '1.2.3' -To (Join-Path $TestDrive 'kept-2') } | Should -Be 'folder-file-missing'
        Add-Content -LiteralPath $msi -Value 'one line more'
        Get-RefusalReason { Save-StampReleaseFiles -Msi $msi -Sha256 $sha -Folder $folder -Version '1.2.3' -To (Join-Path $TestDrive 'kept-3') } | Should -Be 'release-msi-changed' -Because 'it is not the MSI that was built any more'
        Test-Path -LiteralPath (Join-Path $TestDrive 'kept-3') | Should -BeFalse
    }
    It 'SHA256SUMS names every other file with its sha256, by name, as sha256sum reads it' {
        $dir = New-ReleaseFolder
        $text = [System.IO.File]::ReadAllText((Join-Path $dir ([string] $Rules.release.sums)))
        $text | Should -BeExactly ("$(Get-FileSha256 -Path (Join-Path $dir 'Stamp-0.1.0-UNSIGNED.msi'))  Stamp-0.1.0-UNSIGNED.msi`n$(Get-FileSha256 -Path (Join-Path $dir 'Stamp-0.1.0-contents.json'))  Stamp-0.1.0-contents.json`n")
        { Assert-StampReleaseSums -Folder $dir } | Should -Not -Throw
    }
    It 'a file that <what> after the sums were written is refused, release-sums' -ForEach @(@{ what = 'changed' }, @{ what = 'was added' }, @{ what = 'is gone' }, @{ what = 'lost its sums' }) {
        $dir = New-ReleaseFolder
        switch ($what) {
            'changed' { Add-Content -LiteralPath (Join-Path $dir 'Stamp-0.1.0-contents.json') -Value ' ' }
            'was added' { Set-Content -LiteralPath (Join-Path $dir 'more.txt') -Value 'more' }
            'is gone' { Remove-Item -LiteralPath (Join-Path $dir 'Stamp-0.1.0-contents.json') }
            'lost its sums' { Remove-Item -LiteralPath (Join-Path $dir ([string] $Rules.release.sums)) }
        }
        Get-RefusalReason { Assert-StampReleaseSums -Folder $dir } | Should -Be 'release-sums'
    }
}

Describe 'the draft (Find-StampRelease, New-StampReleaseDraft): the real transport''s client, a scripted answer on the wire' {
    It 'no release of the tag: one look, one draft, one upload for each file; the token goes with each, and the upload''s address is data''s, never the answer''s' {
        $dir = New-ReleaseFolder
        $s = New-Scripted @(@{ status = 200; body = (Get-ListBody -Count 3) }, @{ status = 201; body = $Made }, @{ status = 201; body = '{}' }, @{ status = 201; body = '{}' }, @{ status = 201; body = '{}' })
        New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder $dir | Should -Be 77
        $s.Seen.Count | Should -Be 5
        $s.Seen[0].method | Should -Be 'GET'
        $s.Seen[0].url | Should -BeExactly "https://api.github.com/repos/$Repository/releases?per_page=100&page=1"
        $s.Seen[1].method | Should -Be 'POST'
        $s.Seen[1].url | Should -BeExactly "https://api.github.com/repos/$Repository/releases"
        $sent = $s.Seen[1].body | ConvertFrom-Json
        $sent.draft | Should -BeTrue -Because 'it is made as a draft: a person publishes it'
        $sent.tag_name | Should -BeExactly 'v0.1.0'
        $sent.name | Should -BeExactly 'Stamp 0.1.0'
        $names = @('SHA256SUMS', 'Stamp-0.1.0-contents.json', 'Stamp-0.1.0-UNSIGNED.msi')
        foreach ($n in 0..2) {
            $u = $s.Seen[2 + $n]
            $u.method | Should -Be 'POST'
            $u.url | Should -BeLike "https://uploads.github.com/repos/$Repository/releases/77/assets?name=*"
            $u.content_type | Should -Be 'application/octet-stream'
        }
        @($s.Seen[2..4] | ForEach-Object { ($_.url -split 'name=')[1] } | Sort-Object) | Should -Be @($names | Sort-Object)
        foreach ($u in $s.Seen[2..4]) { [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($u.bytes)).ToLowerInvariant() | Should -Be (Get-FileSha256 -Path (Join-Path $dir (($u.url -split 'name=')[1]))) }
        foreach ($q in $s.Seen) {
            $q.headers['Authorization'] | Should -BeExactly 'Bearer the-test-token'
            $q.headers['Accept'] | Should -Be 'application/vnd.github+json'
            $q.url | Should -Not -Match 'evil'
            $q.method | Should -BeIn @('GET', 'POST') -Because 'nothing is changed and nothing is deleted'
        }
    }
    It 'a <kind> of that tag is there already: refused, release-exists, after the one look; nothing is written' -ForEach @(@{ kind = 'draft'; draft = $true; tag = 'v0.1.0' }, @{ kind = 'published release'; draft = $false; tag = 'v0.1.0' }, @{ kind = 'draft with other capitals'; draft = $true; tag = 'V0.1.0' }) {
        $s = New-Scripted @(@{ status = 200; body = (Get-ListBody -Count 2 -Tags @($tag) -Draft $draft) })
        Get-RefusalReason { New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder (New-ReleaseFolder) } | Should -Be 'release-exists'
        $s.Seen.Count | Should -Be 1
        $s.Seen[0].method | Should -Be 'GET'
        $LastRefusal | Should -Not -Match 'the-test-token'
    }
    It 'twin: releases of other tags only, and the draft is made' {
        $s = New-Scripted @(@{ status = 200; body = (Get-ListBody -Tags @('v0.1.00', 'v0.1.0-rc1', 'v0.1')) }, @{ status = 201; body = $Made }, @{ status = 201; body = '{}' }, @{ status = 201; body = '{}' }, @{ status = 201; body = '{}' })
        New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder (New-ReleaseFolder) | Should -Be 77
    }
    It 'the draft stands on the second page of the list: found, and refused' {
        $s = New-Scripted @(@{ status = 200; body = (Get-ListBody -Count 100) }, @{ status = 200; body = (Get-ListBody -Count 4 -Tags @('v0.1.0')) })
        @(Find-StampRelease -Client (New-Scripted @(@{ status = 200; body = (Get-ListBody -Count 100) }, @{ status = 200; body = (Get-ListBody -Count 4 -Tags @('v0.1.0')) })).Client -Tag 'v0.1.0').Count | Should -Be 1
        Get-RefusalReason { New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder (New-ReleaseFolder) } | Should -Be 'release-exists'
        $s.Seen.Count | Should -Be 2
        $s.Seen[1].url | Should -BeLike '*&page=2'
    }
    It 'more full pages than data allows: refused, release-list-cap, never a list read as complete' {
        $pages = @(1..([int] $Rules.release.max_pages) | ForEach-Object { @{ status = 200; body = (Get-ListBody -Count ([int] $Rules.release.per_page)) } })
        $s = New-Scripted $pages
        Get-RefusalReason { New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder (New-ReleaseFolder) } | Should -Be 'release-list-cap'
        @($s.Seen | Where-Object { $_.method -cne 'GET' }).Count | Should -Be 0
    }
    It 'the look is answered <status>: refused (<reason>), and no draft is made' -ForEach @(@{ status = 404; reason = 'not-found' }, @{ status = 403; reason = 'forbidden' }, @{ status = 401; reason = 'unauthorized' }, @{ status = 500; reason = 'http-500' }) {
        $s = New-Scripted @(@{ status = $status; body = '{"message":"no"}' })
        Get-RefusalReason { New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder (New-ReleaseFolder) } | Should -Be $reason
        $s.Seen.Count | Should -Be 1
        Get-RefusalReason { Find-StampRelease -Client (New-Scripted @(@{ status = $status; body = '{"message":"no"}' })).Client -Tag 'v0.1.0' } | Should -Be $reason
    }
    It 'the look is answered with <what>: refused (<reason>), and no draft is made' -ForEach @(@{ what = 'something that is no list'; body = '{"message":"hello"}'; reason = 'response-shape' }, @{ what = 'a row without a tag'; body = '[{"id":1}]'; reason = 'response-shape' }, @{ what = 'no JSON'; body = '<html>'; reason = 'response-not-json' }) {
        $s = New-Scripted @(@{ status = 200; body = $body })
        Get-RefusalReason { New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder (New-ReleaseFolder) } | Should -Be $reason
        $s.Seen.Count | Should -Be 1
    }
    It 'making the draft is answered <status>: refused (<reason>), and no file is sent' -ForEach @(@{ status = 404; reason = 'not-found' }, @{ status = 403; reason = 'forbidden' }, @{ status = 422; reason = 'http-422' }) {
        $s = New-Scripted @(@{ status = 200; body = '[]' }, @{ status = $status; body = '{"message":"no"}' })
        Get-RefusalReason { New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder (New-ReleaseFolder) } | Should -Be $reason
        $s.Seen.Count | Should -Be 2
    }
    It 'GitHub''s answer does not say draft: refused, release-not-draft, and no file is sent' {
        $s = New-Scripted @(@{ status = 200; body = '[]' }, @{ status = 201; body = '{"id":77,"draft":false}' })
        Get-RefusalReason { New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder (New-ReleaseFolder) } | Should -Be 'release-not-draft'
        $s.Seen.Count | Should -Be 2
    }
    It 'an upload is answered <status>: refused (<reason>); the run is red and the draft stays as it is, for a person to look at' -ForEach @(@{ status = 404; reason = 'not-found' }, @{ status = 403; reason = 'forbidden' }) {
        $s = New-Scripted @(@{ status = 200; body = '[]' }, @{ status = 201; body = $Made }, @{ status = 201; body = '{}' }, @{ status = $status; body = '{"message":"no"}' })
        Get-RefusalReason { New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder (New-ReleaseFolder) } | Should -Be $reason
        $s.Seen.Count | Should -Be 4
        @($s.Seen | Where-Object { $_.method -cnotin @('GET', 'POST') }).Count | Should -Be 0 -Because 'nothing is deleted to tidy up: a person decides'
    }
    It 'files that are not what their SHA256SUMS says: refused, release-sums, before anything is asked' {
        $dir = New-ReleaseFolder
        Add-Content -LiteralPath (Join-Path $dir 'Stamp-0.1.0-contents.json') -Value ' '
        $s = New-Scripted @()
        Get-RefusalReason { New-StampReleaseDraft -Client $s.Client -Tag 'v0.1.0' -Version '0.1.0' -Folder $dir } | Should -Be 'release-sums'
        $s.Seen.Count | Should -Be 0
    }
}

Describe 'the workflow file keeps its own rules (.github/workflows/release.yml)' {
    BeforeAll {
        $script:WorkflowPath = Join-Path $RepoRoot '.github' 'workflows' 'release.yml'
        # A tree without the file is a fault, and every test below says so.
        $script:WorkflowLines = @(if (Test-Path -LiteralPath $WorkflowPath -PathType Leaf) { Get-Content -LiteralPath $WorkflowPath })
        function Get-WorkflowFaults {
            # One line for each rule the workflow's text breaks; none for a file that keeps them all. Comment lines do not count.
            param([string[]] $Text)
            $lines = @($Text | Where-Object { $_ -notmatch '^\s*#' })
            $all = $lines -join "`n"
            if (@($lines | Where-Object { $_ -match '^\s+runs-on:' }).Count -ne 1) { 'not one job: something would be handed from job to job' }
            if ($all -notmatch '(?m)^permissions: \{\}$') { 'the workflow itself has rights' }
            $rights = @($lines | Where-Object { $_ -match '^\s+[a-z-]+: (write|read)\b' } | ForEach-Object { ($_ -replace '#.*$', '').Trim() })
            if (($rights -join ', ') -cne 'contents: write, id-token: write, attestations: write') { "the job's rights are not the three it needs: $($rights -join ', ')" }
            if ($all -match 'upload-artifact|download-artifact|actions/cache|(?m)^\s+cache:') { 'an artifact or a cache' }
            $uses = @($lines | Where-Object { $_ -match '^\s+(- )?uses:' })
            if ($uses.Count -ne 2) { "$($uses.Count) actions, not the checkout and the attestation" }
            foreach ($u in $uses) { if ($u -notmatch 'uses: [A-Za-z0-9_./-]+@[0-9a-f]{40}( |$)') { "an action that is not named by its commit: $($u.Trim())" } }
            if ($all -notmatch 'persist-credentials: false') { 'the checkout keeps its credentials' }
            if (@($lines | Where-Object { $_ -match 'github\.token|secrets\.|GITHUB_TOKEN' }).Count -ne 1) { 'the token is not in exactly one step' }
            foreach ($run in @($lines | Where-Object { $_ -match '^\s+run:' })) { if ($run -match '\$\{\{') { "GitHub's words in a script's text: $($run.Trim())" } }
            if ($all -match '(?m)^\s+run: [|>]') { 'a step that is more than one call of the one script' }
            $steps = @($lines | Where-Object { $_ -match '^\s+- (name|uses):' })
            if ($steps.Count -lt 2 -or $steps[-1] -notmatch 'attestation' -or $steps[-2] -notmatch 'draft') { 'the last two steps are not the draft and then the attestation' }
            if ($all -notmatch '(?s)-Step check.*-Step build.*-Step draft.*attest-build-provenance@') { 'the order is not check, build, draft, attestation' }
            if (@($lines | Where-Object { $_ -match "^\s+if: steps\.plan\.outputs\.publish == 'true'$" }).Count -ne 2) { 'the draft and the attestation are not both bound to a tag' }
        }
    }
    It 'one job; its three rights and no other; no artifact and no cache; actions by commit; no credentials kept; the token in one step; nothing of GitHub''s in a script''s text; the draft before the attestation, and that one last' {
        $WorkflowLines.Count | Should -BeGreaterThan 0 -Because 'without .github/workflows/release.yml there is no release workflow, and that is a fault'
        @(Get-WorkflowFaults -Text $WorkflowLines) | Should -BeNullOrEmpty
    }
    It 'twin: the same file with <what> breaks a rule, and the rule is named' -ForEach @(
        @{ what = 'an uploaded artifact'; find = '^      - name: The draft'; put = "      - uses: actions/upload-artifact@$('a' * 40)`n"; fault = 'an artifact or a cache' }
        @{ what = 'an action named by a tag'; find = '^      - name: The draft'; put = "      - uses: actions/setup-dotnet@v5`n"; fault = 'not named by its commit' }
        @{ what = 'the token in a second step'; find = '^          STAMP_RELEASE_EVENT'; put = "          GH_TOKEN: `${{ github.token }}`n"; fault = 'the token is not in exactly one step' }
        @{ what = 'the tag''s name in a script''s text'; find = '^        run: pwsh -NoProfile -File build/New-StampRelease\.ps1 -Step check'; put = "        run: echo `${{ github.ref_name }}`n"; fault = 'in a script''s text' }
        @{ what = 'one more right'; find = '^      contents: write'; put = "      packages: write`n"; fault = 'not the three it needs' }
        @{ what = 'a second job'; find = '^    steps:'; put = "    runs-on: ubuntu-latest`n"; fault = 'not one job' }
    ) {
        $WorkflowLines.Count | Should -BeGreaterThan 0 -Because 'without .github/workflows/release.yml there is no release workflow, and that is a fault'
        $at = @(0..($WorkflowLines.Count - 1) | Where-Object { $WorkflowLines[$_] -match $find })[0]
        $at | Should -Not -BeNullOrEmpty -Because "the twin puts its line before the one that matches $find"
        $changed = @($WorkflowLines[0..($at - 1)]) + @($put.TrimEnd("`n")) + @($WorkflowLines[$at..($WorkflowLines.Count - 1)])
        (@(Get-WorkflowFaults -Text $changed) -join ' | ') | Should -Match ([regex]::Escape($fault))
    }
    It 'twin: the same file <what> breaks a rule, and the rule is named' -ForEach @(
        @{ what = 'without persist-credentials: false'; drop = 'persist-credentials: false'; fault = 'keeps its credentials' }
        @{ what = 'with the attestation on every run'; drop = "if: steps\.plan\.outputs\.publish == 'true'"; fault = 'not both bound to a tag' }
        @{ what = 'without the draft step''s name and call'; drop = 'The draft \(|-Step draft'; fault = 'the last two steps are not the draft' }
    ) {
        $WorkflowLines.Count | Should -BeGreaterThan 0 -Because 'without .github/workflows/release.yml there is no release workflow, and that is a fault'
        $changed = @($WorkflowLines | Where-Object { $_ -notmatch $drop })
        $changed.Count | Should -BeLessThan $WorkflowLines.Count
        (@(Get-WorkflowFaults -Text $changed) -join ' | ') | Should -Match ([regex]::Escape($fault))
    }
}
