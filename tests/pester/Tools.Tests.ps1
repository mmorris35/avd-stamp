# Part D: the programs the stamp needs and does not ship (stamp tools, lib/clients/Tools.ps1, data/tools.json), the file
# download of the one transport (lib/clients/Http.ps1 Save-LiveFile), which copy of a tool a verb uses, Terraform's own
# folder (TF_DATA_DIR), and the page's line. The downloads here come from a small server of the test's own on 127.0.0.1,
# through the real client and the real transport. ONE test fetches the real archives, on CI's Windows leg only, and then
# asks both programs for their version: nothing else. No tenant and no sign-in anywhere.
BeforeDiscovery {
    # For -Skip, which is read before any function is loaded: is this a system the list has programs for (64-bit Windows)?
    $script:FitsHere = [bool] ($IsWindows -and [string] [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ceq 'X64')
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    . (Join-Path $RepoRoot 'lib' 'ui' 'Server.ps1')
    $script:Rules = Get-StampData 'tools'
    $script:Pwsh = (Get-Process -Id $PID).Path

    function New-TestZip {
        # An archive like a tool's: the program inside, and 200 KB that do not shrink, so that half of it is a real half.
        param([string] $Path, [string[]] $Program, [string[]] $Extra = @())
        $zip = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            $filler = [byte[]]::new(200000); [System.Random]::new(7).NextBytes($filler)
            foreach ($name in @(($Program -join '/'), 'filler.bin') + $Extra) {
                $e = $zip.CreateEntry($name, [System.IO.Compression.CompressionLevel]::NoCompression)
                $s = $e.Open(); try { $s.Write($filler, 0, $filler.Length) } finally { $s.Dispose() }
            }
        } finally { $zip.Dispose() }
        return $Path
    }
    function New-TestRow {
        # The row of a real tool, pointed at the test's own server and archive.
        param([string] $Name = 'terraform', [string] $Route = 'file', [string] $Zip = $script:GoodZip, [int] $Port = $script:Port)
        $row = Get-StampToolRow -Name $Name
        $row.address = "http://127.0.0.1:$Port/$Route/$(Split-Path -Leaf $Zip)"; $row.host = '127.0.0.1'
        $row.size = [long] (Get-Item -LiteralPath $Zip).Length; $row.sha256 = Get-FileSha256 -Path $Zip; $row.listed = $true
        return $row
    }
    function New-ToolsFolder { $f = Join-Path $TestDrive ('tools-' + [guid]::NewGuid().ToString('N').Substring(0, 8)); return $f }
    function Get-Reason { param([scriptblock] $Do) return [string] ($Do | Should -Throw -PassThru).Exception.Reason }
    function Get-Asked { if (Test-Path -LiteralPath (Join-Path $script:Served 'asked.txt')) { return @(Get-Content -LiteralPath (Join-Path $script:Served 'asked.txt')) }; return @() }
    function Get-Leftovers { param([string] $Folder) if (-not (Test-Path -LiteralPath $Folder)) { return @() }; return @(Get-ChildItem -LiteralPath $Folder -Force | ForEach-Object Name) }
    function New-FakeProgram {
        # A file that Get-Command finds as a program on this system, in a folder of its own.
        param([string] $Dir, [string] $Name)
        $null = New-Item -ItemType Directory -Path $Dir -Force
        $file = Join-Path $Dir $(if ($IsWindows -and $Name -notmatch '\.') { "$Name.cmd" } else { $Name })
        Set-Content -LiteralPath $file -Value $(if ($IsWindows) { '@exit /b 0' } else { "#!/bin/sh`nexit 0" })
        if (-not $IsWindows) { chmod 755 $file }
        return $file
    }
    function Invoke-WithPath {
        # The body with PATH set to these folders alone, then PATH as it was.
        param([string[]] $Dirs, [scriptblock] $Body)
        $saved = $env:PATH
        try { $env:PATH = ($Dirs -join [System.IO.Path]::PathSeparator); & $Body } finally { $env:PATH = $saved }
    }

    # The test's own server: a child process, so that the client's blocking calls have somebody to talk to.
    $script:Served = Join-Path $TestDrive 'served'; $null = New-Item -ItemType Directory -Path $script:Served
    $script:GoodZip = New-TestZip -Path (Join-Path $script:Served 'good.zip') -Program @('terraform.exe')
    $script:AzZip = New-TestZip -Path (Join-Path $script:Served 'az.zip') -Program @('bin', 'az.cmd')
    $script:SlipZip = New-TestZip -Path (Join-Path $script:Served 'slip.zip') -Program @('terraform.exe') -Extra @('../outside.txt')
    $script:NoProgramZip = New-TestZip -Path (Join-Path $script:Served 'noprogram.zip') -Program @('other.exe')
    $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $l.Start(); $script:Port = $l.LocalEndpoint.Port; $l.Stop()
    $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $l.Start(); $script:ClosedPort = $l.LocalEndpoint.Port; $l.Stop()
    $serverScript = Join-Path $TestDrive 'server.ps1'
    Set-Content -LiteralPath $serverScript -Value @'
param([string] $Dir, [int] $Port, [string] $Ready)
$l = [System.Net.HttpListener]::new(); $l.Prefixes.Add("http://127.0.0.1:$Port/"); $l.Start()
Set-Content -LiteralPath $Ready -Value 'ready'
while ($true) {
    $c = $l.GetContext(); $r = $c.Response
    $parts = @($c.Request.Url.AbsolutePath.Trim('/') -split '/')
    [System.IO.File]::AppendAllText((Join-Path $Dir 'asked.txt'), $c.Request.Url.AbsolutePath + "`n")
    try {
        if ($parts[0] -ceq 'status') {
            $r.StatusCode = [int] $parts[1]
            if ($parts[1] -ceq '302') { $r.RedirectLocation = "http://127.0.0.1:$Port/file/$($parts[2])" }
            $r.Close(); continue
        }
        $bytes = [System.IO.File]::ReadAllBytes((Join-Path $Dir $parts[1])); $half = [int] ($bytes.Length / 2)
        switch ($parts[0]) {
            'file' { $r.ContentLength64 = $bytes.Length; $r.OutputStream.Write($bytes, 0, $bytes.Length); $r.Close() }
            'more' { $r.SendChunked = $true; $r.OutputStream.Write($bytes, 0, $bytes.Length); $r.OutputStream.Write([byte[]]::new(4096), 0, 4096); $r.Close() }
            'stall' { $r.ContentLength64 = $bytes.Length; $r.OutputStream.Write($bytes, 0, $half); $r.OutputStream.Flush(); Start-Sleep -Seconds 4; $r.OutputStream.Write($bytes, $half, $bytes.Length - $half); $r.Close() }
            'slow' {
                $r.ContentLength64 = $bytes.Length; $step = [int] [math]::Ceiling($bytes.Length / 12)
                for ($at = 0; $at -lt $bytes.Length; $at += $step) { $n = [math]::Min($step, $bytes.Length - $at); $r.OutputStream.Write($bytes, $at, $n); $r.OutputStream.Flush(); Start-Sleep -Milliseconds 500 }
                $r.Close()
            }
            'broken' { $r.ContentLength64 = $bytes.Length; $r.OutputStream.Write($bytes, 0, $half); $r.OutputStream.Flush(); Start-Sleep -Milliseconds 300; $r.Abort() }
        }
    } catch { try { $r.Abort() } catch { $null = $_ } }
}
'@
    $ready = Join-Path $TestDrive 'ready.txt'
    $si = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh); $si.UseShellExecute = $false; $si.CreateNoWindow = $true
    foreach ($a in '-NoProfile', '-NonInteractive', '-File', $serverScript, '-Dir', $script:Served, '-Port', [string] $script:Port, '-Ready', $ready) { $si.ArgumentList.Add($a) }
    $script:ServerProcess = [System.Diagnostics.Process]::Start($si)
    $until = [datetime]::UtcNow.AddSeconds(60)
    while (-not (Test-Path -LiteralPath $ready)) { if ([datetime]::UtcNow -gt $until -or $script:ServerProcess.HasExited) { throw 'the test server did not start' }; Start-Sleep -Milliseconds 100 }
    $script:Client = (New-LiveToolsClient -Folder (Join-Path $TestDrive 'unused')).Transport   # the real transport, with no token
}

AfterAll {
    if ($null -ne $script:ServerProcess) { try { if (-not $script:ServerProcess.HasExited) { $script:ServerProcess.Kill() } } catch { $null = $_ }; $script:ServerProcess.Dispose() }
}

Describe 'D1: data/tools.json is the only list' {
    It 'two tools, each with its maker''s address over https, a size, a sha256, a licence and the program inside' {
        @($Rules.tools.Keys | Sort-Object) | Should -Be @('az', 'terraform')
        foreach ($name in @($Rules.tools.Keys)) {
            $row = Get-StampToolRow -Name $name
            $row.listed | Should -BeTrue -Because "$name $($row.version) has its size and sha256 in the list"
            $row.address | Should -Match '^https://(releases\.hashicorp\.com|azcliprod\.blob\.core\.windows\.net)/'
            $row.address | Should -Match ([regex]::Escape($row.version))
            $row.size | Should -BeGreaterThan 1000000
            $row.sha256 | Should -MatchExactly '^[0-9a-f]{64}$'
            $row.licence.Length | Should -BeGreaterThan 2
            @($row.program).Count | Should -BeGreaterThan 0
        }
    }
    It 'Terraform''s version has one owner: the list takes it from data/terraform.json and writes no number of its own' {
        (Get-StampToolRow -Name 'terraform').version | Should -Be ([string] (Get-StampData 'terraform').cli.version)
        $Rules.tools.terraform.ContainsKey('version') | Should -BeFalse
        $Rules.tools.terraform.address | Should -Match '\{version\}'
    }
    It 'twin: a version the list has no size and sha256 for is refused by name, and nothing is asked of anybody' {
        $row = New-TestRow; $row.listed = $false
        $before = @(Get-Asked).Count
        Get-Reason { Save-StampTool -Client $Client -Name 'terraform' -Folder (New-ToolsFolder) -Row $row } | Should -Be 'tools-not-listed'
        @(Get-Asked).Count | Should -Be $before
    }
    It 'the list names no wait of its own: the folder''s rename and its removal use data/files.json waits, the list the records use' {
        ($Rules | ConvertTo-Json -Depth 8) | Should -Not -Match '"(waits|tries)"'
        $code = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'clients' 'Tools.ps1') -Raw
        $code | Should -Match "Get-StampData 'files'\)\.waits"
        @([regex]::Matches($code, 'Start-Sleep')).Count | Should -Be 2 -Because 'the rename and the removal'
        @([regex]::Matches($code, 'Start-Sleep -Milliseconds \$Waits\[\$try\]')).Count | Should -Be 2
    }
    It 'the list is for 64-bit Windows; on <os> <arch> it fits: <fits>' -ForEach @(
        @{ os = 'windows'; arch = 'X64'; fits = $true }, @{ os = 'windows'; arch = 'Arm64'; fits = $false }, @{ os = 'linux'; arch = 'X64'; fits = $false }, @{ os = 'macos'; arch = 'Arm64'; fits = $false }
    ) {
        Test-StampToolsSystem -Os $os -Architecture $arch | Should -Be $fits
        if ($os -ceq 'windows' -and $arch -ceq 'X64') { Test-StampToolsSystem | Should -Be ([bool] ($IsWindows -and [string] [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ceq 'X64')) -Because 'the test file''s own skip rule is the same rule' }
    }
}

Describe 'D2: a file straight to disk through the one transport (Save-LiveFile)' {
    BeforeEach { $script:Target = Join-Path $TestDrive ('dl-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
    BeforeAll {
        function Save-Test {
            param([string] $Route, [string] $File = 'good.zip', [long] $Max = (Get-Item -LiteralPath $GoodZip).Length, [int] $Stall = 2, [int] $OnPort = $Port)
            $request = New-LiveRequest -Method 'GET' -Url "http://127.0.0.1:$OnPort/$Route/$File" -Resource 'none' -What 'the test archive'
            return (Save-LiveFile -Client $Client -Request $request -Path $Target -MaxBytes $Max -StallSeconds $Stall)
        }
    }
    It 'a 200: the bytes are on the disk, counted, and they are the file' {
        Save-Test -Route 'file' | Should -Be (Get-Item -LiteralPath $GoodZip).Length
        Get-FileSha256 -Path $Target | Should -Be (Get-FileSha256 -Path $GoodZip)
    }
    It 'a 404 is not-found and a 403 is forbidden, by the transport''s own names, and no file is written' {
        Get-Reason { Save-Test -Route 'status' -File '404' } | Should -Be 'not-found'
        Get-Reason { Save-Test -Route 'status' -File '403' } | Should -Be 'forbidden'
        Test-Path -LiteralPath $Target | Should -BeFalse
    }
    It 'a redirect stays refused: the other address is never asked' {
        $before = @(Get-Asked | Where-Object { $_ -ceq '/file/good.zip' }).Count
        Get-Reason { Save-Test -Route 'status' -File '302/good.zip' } | Should -Be 'redirected'
        @(Get-Asked | Where-Object { $_ -ceq '/file/good.zip' }).Count | Should -Be $before
    }
    It 'more bytes than it may have: stopped, and nothing past the limit is on the disk; twin: with room for them it ends well' {
        $size = (Get-Item -LiteralPath $GoodZip).Length
        Get-Reason { Save-Test -Route 'more' } | Should -Be 'download-too-large'
        (Get-Item -LiteralPath $Target).Length | Should -BeLessOrEqual $size
        Remove-Item -LiteralPath $Target
        Save-Test -Route 'more' -Max ($size + 5000) | Should -Be ($size + 4096)
    }
    It 'a download that stands still is given up after the time without a byte; twin: with more patience the same download ends well' {
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        Get-Reason { Save-Test -Route 'stall' -Stall 2 } | Should -Be 'download-stalled'
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 3.9 -Because 'the server goes on only after 4 seconds'
        Remove-Item -LiteralPath $Target
        Start-Sleep -Seconds 3   # the server is still in its pause
        Save-Test -Route 'stall' -Stall 20 | Should -Be (Get-Item -LiteralPath $GoodZip).Length
    }
    It 'a slow download that takes longer than the client''s whole timeout ends well: the limit is a time without progress; twin: read as text, the same answer is cut off' {
        $saved = $script:LiveClientRules; $savedClient = $script:LiveHttpClient
        try {
            $rules = Get-StampData 'live-clients'; $rules.http.timeout_seconds = 2
            $script:LiveClientRules = $rules; $script:LiveHttpClient = $null
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            Save-Test -Route 'slow' -Stall 3 | Should -Be (Get-Item -LiteralPath $GoodZip).Length
            $clock.Elapsed.TotalSeconds | Should -BeGreaterThan 4 -Because 'the whole took twice the timeout and more'
            Get-FileSha256 -Path $Target | Should -Be (Get-FileSha256 -Path $GoodZip)
            $text = New-LiveRequest -Method 'GET' -Url "http://127.0.0.1:$Port/slow/good.zip" -Resource 'none' -What 'the test archive as text'
            Get-Reason { Send-LiveRequest -Client $Client -Request $text } | Should -Be 'request-failed'
        } finally { $script:LiveClientRules = $saved; $script:LiveHttpClient = $savedClient }
    }
    It 'a download that breaks off is said by name' {
        Get-Reason { Save-Test -Route 'broken' } | Should -Be 'download-broken'
    }
    It 'no network: nobody answers, and that is request-failed' {
        Get-Reason { Save-Test -Route 'file' -OnPort $ClosedPort } | Should -Be 'request-failed'
    }
    It 'only a GET is saved, the file must be new, and no token is ever asked for' {
        $post = New-LiveRequest -Method 'POST' -Url "http://127.0.0.1:$Port/file/good.zip" -Resource 'none' -What 'a post'
        Get-Reason { Save-LiveFile -Client $Client -Request $post -Path $Target -MaxBytes 10 -StallSeconds 2 } | Should -Be 'request-method'
        $null = Save-Test -Route 'file'
        Get-Reason { Save-Test -Route 'file' } | Should -Be 'request-failed' -Because 'a file that is there is never written over'
        $withToken = New-LiveRequest -Method 'GET' -Url "http://127.0.0.1:$Port/file/good.zip" -Resource 'https://example.invalid' -What 'a request that wants a token'
        { Save-LiveFile -Client $Client -Request $withToken -Path (Join-Path $TestDrive 'never') -MaxBytes 10 -StallSeconds 2 } | Should -Throw
        Test-Path -LiteralPath (Join-Path $TestDrive 'never') | Should -BeFalse
    }
}

Describe 'D2: the fetch (Save-StampTool)' {
    It 'a good archive: checked, unpacked, in <folder>/<name>-<version>; nothing else is left; the steps say how far it is' {
        $folder = New-ToolsFolder; $row = New-TestRow
        $steps = [System.Collections.Generic.List[string]]::new()
        Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row -StallSeconds 5 -OnStep { param($Step, $Percent, $Tool) $steps.Add("$Tool $Step $Percent") } | Should -Be 'fetched'
        Test-Path -LiteralPath (Join-Path $folder "terraform-$($row.version)" 'terraform.exe') -PathType Leaf | Should -BeTrue
        Get-Leftovers -Folder $folder | Should -Be @("terraform-$($row.version)")
        $steps[0] | Should -Be 'terraform fetch 0'
        $steps | Should -Contain 'terraform fetch 100'
        $steps[-1] | Should -Be 'terraform unpack 100'
        (Get-StampToolPath -Name 'terraform' -Values @{} -Folder $folder).source | Should -Be 'own'
    }
    It 'a tool already there: nothing is asked of anybody; twin: without it the archive is fetched' {
        $folder = New-ToolsFolder; $row = New-TestRow
        $null = Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row
        $before = @(Get-Asked).Count
        Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row | Should -Be 'there'
        @(Get-Asked).Count | Should -Be $before
        Save-StampTool -Client $Client -Name 'terraform' -Folder (New-ToolsFolder) -Row $row | Should -Be 'fetched'
        @(Get-Asked).Count | Should -Be ($before + 1)
    }
    It 'a wrong sha256: refused by name, the file deleted, nothing unpacked; twin: the right one is taken' {
        $folder = New-ToolsFolder; $row = New-TestRow; $right = $row.sha256
        $row.sha256 = ('0' * 64)
        Get-Reason { Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row } | Should -Be 'tools-sha256'
        Get-Leftovers -Folder $folder | Should -Be @()
        $row.sha256 = $right
        Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row | Should -Be 'fetched'
    }
    It 'a wrong size: an archive shorter than the list says is refused by name and deleted' {
        $folder = New-ToolsFolder; $row = New-TestRow; $row.size = $row.size + 10
        Get-Reason { Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row } | Should -Be 'tools-size'
        Get-Leftovers -Folder $folder | Should -Be @()
    }
    It '<what>: refused as <reason>, and nothing is left behind' -ForEach @(
        @{ what = 'more bytes than the size says'; route = 'more'; reason = 'download-too-large' },
        @{ what = 'a download that stands still'; route = 'stall'; reason = 'download-stalled' },
        @{ what = 'a broken download'; route = 'broken'; reason = 'download-broken' },
        @{ what = 'a proxy that refuses (403)'; route = 'status/403'; reason = 'tools-download-blocked' },
        @{ what = 'a proxy that asks for a sign-in (407)'; route = 'status/407'; reason = 'tools-download-blocked' },
        @{ what = 'an answer that sends the request elsewhere (302)'; route = 'status/302'; reason = 'tools-download-blocked' },
        @{ what = 'an address that is not there (404)'; route = 'status/404'; reason = 'not-found' }
    ) {
        $folder = New-ToolsFolder; $row = New-TestRow -Route $route
        $thrown = ({ Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row -StallSeconds 2 } | Should -Throw -PassThru).Exception
        $thrown.Reason | Should -Be $reason
        if ($reason -ceq 'tools-download-blocked') { $thrown.Message | Should -Match 'Ask your administrator to allow 127\.0\.0\.1, or to install Terraform' }
        Get-Leftovers -Folder $folder | Should -Be @()
        if ($route -ceq 'stall') { Start-Sleep -Seconds 3 }   # let the server finish its pause before the next test
    }
    It 'no network: its own refusal with the next step; twin: the same row with a server that answers is fetched' {
        $folder = New-ToolsFolder; $row = New-TestRow -Port $ClosedPort
        $thrown = ({ Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row } | Should -Throw -PassThru).Exception
        $thrown.Reason | Should -Be 'tools-no-connection'
        $thrown.Message | Should -Match 'ask your administrator to allow 127\.0\.0\.1, or to install Terraform .* one on PATH is enough'
        Get-Leftovers -Folder $folder | Should -Be @()
        Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row (New-TestRow) | Should -Be 'fetched'
    }
    It 'broken off half way: what an earlier try left is gone before the next one starts, and that one ends well' {
        $folder = New-ToolsFolder; $row = New-TestRow
        $left = Join-Path $folder '.get-terraform-0badc0de'; $null = New-Item -ItemType Directory -Path (Join-Path $left 'unpacked') -Force
        Set-Content -LiteralPath (Join-Path $left 'archive.zip') -Value 'half'
        $other = Join-Path $folder '.get-az-0badc0de'; $null = New-Item -ItemType Directory -Path $other   # another tool's: not this get's to remove
        Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row | Should -Be 'fetched'
        Test-Path -LiteralPath $left | Should -BeFalse
        Test-Path -LiteralPath $other | Should -BeTrue
    }
    It 'an archive with a path that leads out of the folder is refused whole: nothing outside, nothing kept; twin: the same archive without that entry is taken' {
        $folder = New-ToolsFolder
        Get-Reason { Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row (New-TestRow -Zip $SlipZip) } | Should -Be 'tools-archive-path'
        Get-Leftovers -Folder $folder | Should -Be @()
        @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Filter 'outside.txt').Count | Should -Be 0
        Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row (New-TestRow) | Should -Be 'fetched'
    }
    It 'every way out is seen before a file is written: <entry>' -ForEach @(@{ entry = '../x' }, @{ entry = 'a/../../x' }, @{ entry = '/x' }, @{ entry = 'C:/x' }, @{ entry = '..\x' }) {
        $zip = New-TestZip -Path (Join-Path $TestDrive ('e-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.zip')) -Program @('terraform.exe') -Extra @($entry)
        $to = Join-Path $TestDrive ('x-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        Get-Reason { Expand-StampToolArchive -Archive $zip -To $to -Row (Get-StampToolRow -Name 'terraform') } | Should -Be 'tools-archive-path'
        Test-Path -LiteralPath $to | Should -BeFalse
    }
    It 'an archive without the program inside is refused by name' {
        $folder = New-ToolsFolder
        Get-Reason { Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row (New-TestRow -Zip $NoProgramZip) } | Should -Be 'tools-archive-layout'
        Get-Leftovers -Folder $folder | Should -Be @()
    }
    It 'two gets at once: the second is refused by name while the first one works, and the first one ends well; twin: afterwards a get finds it there' {
        $folder = New-ToolsFolder; $row = New-TestRow -Route 'slow'
        $child = Join-Path $TestDrive 'first-get.ps1'
        Set-Content -LiteralPath $child -Value @'
param([string] $Helpers, [string] $RowFile, [string] $Folder)
. $Helpers
$row = Get-Content -LiteralPath $RowFile -Raw | ConvertFrom-Json -AsHashtable
$client = (New-LiveToolsClient -Folder $Folder).Transport
$done = Save-StampTool -Client $client -Name ([string] $row.name) -Folder $Folder -Row $row -StallSeconds 10
if ($done -ceq 'fetched') { exit 0 }
exit 1
'@
        $rowFile = Join-Path $TestDrive 'row.json'; $row | ConvertTo-Json | Set-Content -LiteralPath $rowFile
        $si = [System.Diagnostics.ProcessStartInfo]::new($Pwsh); $si.UseShellExecute = $false; $si.CreateNoWindow = $true
        foreach ($a in '-NoProfile', '-NonInteractive', '-File', $child, '-Helpers', (Join-Path $PSScriptRoot 'Helpers.ps1'), '-RowFile', $rowFile, '-Folder', $folder) { $si.ArgumentList.Add($a) }
        $first = [System.Diagnostics.Process]::Start($si)
        try {
            $until = [datetime]::UtcNow.AddSeconds(90)
            while (@(Get-Leftovers -Folder $folder | Where-Object { $_ -like '.get-terraform-*' }).Count -eq 0) { if ([datetime]::UtcNow -gt $until -or $first.HasExited) { throw 'the first get never began' }; Start-Sleep -Milliseconds 100 }
            Get-Reason { Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row } | Should -Be 'tools-get-running'
            @(Get-Leftovers -Folder $folder | Where-Object { $_ -like '.get-terraform-*' }).Count | Should -Be 1 -Because 'the second get removed nothing of the first'
            $first.WaitForExit(120000) | Should -BeTrue
            $first.ExitCode | Should -Be 0
        } finally { if (-not $first.HasExited) { $first.Kill() }; $first.Dispose() }
        Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row | Should -Be 'there'
    }
    It 'the rename is tried again with the waits it is given; twin: without waits the same refusal of another program is tools-folder-held, with the reason' {
        $row = Get-StampToolRow -Name 'terraform'
        $state = @{ tries = 0 }
        $mover = { param($a, $b) $null = $a, $b; $state.tries++; if ($state.tries -le 3) { throw [System.IO.IOException]::new('The process cannot access the file because it is being used by another process.') } }
        Move-StampToolFolder -From 'a' -To 'b' -Row $row -Waits @(1, 1, 1) -Mover $mover
        $state.tries | Should -Be 4
        $state.tries = 0
        $thrown = ({ Move-StampToolFolder -From 'a' -To 'b' -Row $row -Waits @() -Mover $mover } | Should -Throw -PassThru).Exception
        $thrown.Reason | Should -Be 'tools-folder-held'
        $thrown.Message | Should -Match 'being used by another process'
        $state.tries | Should -Be 1
    }
    It 'Windows: a program holds one unpacked file open for two seconds, and the folder still gets its name; twin: without the waits it is refused' -Skip:(-not $IsWindows) {
        $row = Get-StampToolRow -Name 'terraform'
        foreach ($kind in 'twin', 'real') {
            $from = Join-Path $TestDrive "held-$kind-from"; $to = Join-Path $TestDrive "held-$kind-to"
            $null = New-Item -ItemType Directory -Path $from; $file = Join-Path $from 'terraform.exe'; Set-Content -LiteralPath $file -Value 'example'
            $flag = Join-Path $TestDrive "held-$kind.flag"
            $si = [System.Diagnostics.ProcessStartInfo]::new($Pwsh); $si.UseShellExecute = $false; $si.CreateNoWindow = $true
            foreach ($a in '-NoProfile', '-NonInteractive', '-Command', "`$f = [System.IO.File]::Open('$file', 'Open', 'Read', 'Read'); Set-Content -LiteralPath '$flag' -Value held; Start-Sleep -Seconds 2; `$f.Dispose()") { $si.ArgumentList.Add($a) }
            $holder = [System.Diagnostics.Process]::Start($si)
            try {
                $until = [datetime]::UtcNow.AddSeconds(60)
                while (-not (Test-Path -LiteralPath $flag)) { if ([datetime]::UtcNow -gt $until) { throw 'the holder never held the file' }; Start-Sleep -Milliseconds 50 }
                if ($kind -ceq 'twin') { Get-Reason { Move-StampToolFolder -From $from -To $to -Row $row -Waits @() } | Should -Be 'tools-folder-held' }
                else {
                    $clock = [System.Diagnostics.Stopwatch]::StartNew()
                    Move-StampToolFolder -From $from -To $to -Row $row   # the waits of data/files.json
                    $clock.Elapsed.TotalSeconds | Should -BeGreaterThan 1
                    Test-Path -LiteralPath (Join-Path $to 'terraform.exe') | Should -BeTrue
                }
            } finally { $null = $holder.WaitForExit(20000); $holder.Dispose() }
        }
    }
    It 'a fetched program that does not run here (<what>): its own refusal with the next step, its folder is gone, and the one on PATH is used; twin: one that says the listed version stays' -ForEach @(
        @{ what = 'not let to start'; run = { param($StartInfo) $null = $StartInfo; throw [System.ComponentModel.Win32Exception]::new(1260, 'This program is blocked by group policy') }; why = 'blocked by group policy' },
        @{ what = 'it ends with an error'; run = { param($StartInfo) $null = $StartInfo; @{ exit = 1; stdout = ''; stderr = 'no' } }; why = 'ended with code 1' },
        @{ what = 'it says another version'; run = { param($StartInfo) $null = $StartInfo; @{ exit = 0; stdout = '{"terraform_version":"0.0.1"}'; stderr = '' } }; why = 'says it is 0\.0\.1' },
        @{ what = 'it says nothing'; run = { param($StartInfo) $null = $StartInfo; @{ exit = 0; stdout = '{}'; stderr = '' } }; why = 'did not say its version' }
    ) {
        $folder = New-ToolsFolder; $row = New-TestRow
        $version = [string] (Get-StampData 'terraform').cli.version
        $good = { param($StartInfo) $null = $StartInfo; @{ exit = 0; stdout = (@{ terraform_version = $version } | ConvertTo-Json); stderr = '' } }
        $null = Save-StampTool -Client $Client -Name 'terraform' -Folder $folder -Row $row
        { Assert-StampToolStarts -Name 'terraform' -Folder $folder -Runner $good } | Should -Not -Throw
        $dir = Join-Path $TestDrive 'admin-path'; $onPath = New-FakeProgram -Dir $dir -Name 'terraform'
        Invoke-WithPath -Dirs @($dir) -Body {
            (Get-StampToolPath -Name 'terraform' -Values @{} -Folder $folder).source | Should -Be 'own'
            $thrown = ({ Assert-StampToolStarts -Name 'terraform' -Folder $folder -Runner $run -Waits @() } | Should -Throw -PassThru).Exception
            $thrown.Reason | Should -Be 'tools-program-blocked'
            $thrown.Message | Should -Match "$why.*Ask your administrator to allow that folder, or to install Terraform"
            Get-Leftovers $folder | Should -BeNullOrEmpty
            $at = Get-StampToolPath -Name 'terraform' -Values @{} -Folder $folder
            $at.source | Should -Be 'path'; $at.path | Should -Be $onPath
        }
        Invoke-WithPath -Dirs @($folder) -Body { (Get-StampToolStatus -Name 'terraform' -Values @{} -Folder $folder -Runner $good).state | Should -Be 'missing' -Because 'nothing on PATH: Get is offered again' }
    }
}

Describe 'D3: which copy is used: the values file, then the stamp''s own folder, then PATH' {
    BeforeAll {
        $script:Version = [string] (Get-StampData 'terraform').cli.version
        $script:OnPath = Join-Path $TestDrive 'on-path'
        $script:PathProgram = New-FakeProgram -Dir $OnPath -Name 'terraform'
        $script:Named = New-FakeProgram -Dir (Join-Path $TestDrive 'named') -Name 'terraform-of-mine'
        $script:Own = Join-Path $TestDrive 'own-tools'
        $ownHome = Join-Path $Own "terraform-$Version"; $null = New-Item -ItemType Directory -Path $ownHome -Force
        $script:OwnProgram = Join-Path $ownHome 'terraform.exe'; Set-Content -LiteralPath $OwnProgram -Value 'example'
        $script:Empty = Join-Path $TestDrive 'empty-tools'
    }
    It 'all three are there: the values file''s; twin: without that line, the stamp''s own; twin: without that, the one on PATH; twin: without that, none' {
        Invoke-WithPath -Dirs @($OnPath) -Body {
            $a = Get-StampToolPath -Name 'terraform' -Values @{ terraform_path = $Named } -Folder $Own
            $a.source | Should -Be 'values'; $a.path | Should -Be (Resolve-Path -LiteralPath $Named).Path
            $b = Get-StampToolPath -Name 'terraform' -Values @{} -Folder $Own
            $b.source | Should -Be 'own'; $b.path | Should -Be $OwnProgram
            $c = Get-StampToolPath -Name 'terraform' -Values @{} -Folder $Empty
            $c.source | Should -Be 'path'; $c.path | Should -Be $PathProgram
        }
        Invoke-WithPath -Dirs @($Empty) -Body {
            $d = Get-StampToolPath -Name 'terraform' -Values @{} -Folder $Empty
            $d.source | Should -Be ''; $d.path | Should -BeNullOrEmpty
        }
    }
    It 'the Terraform client asks that one function: the stamp''s own folder wins over PATH for every verb, and nothing on either refuses terraform-missing with the way to get it' {
        $code = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'clients' 'Terraform.ps1') -Raw
        $code | Should -Match "Get-StampToolPath -Name 'terraform'"
        $code | Should -Not -Match 'Get-Command'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'clients' 'AzCli.ps1') -Raw) | Should -Not -Match 'Get-Command'
        Invoke-WithPath -Dirs @($OnPath) -Body { Get-TerraformBinary -Values @{ terraform_path = $Named } | Should -Be (Resolve-Path -LiteralPath $Named).Path; Get-TerraformBinary -Values @{ other = 'x' } | Should -Be $(if (Test-Path -LiteralPath (Join-Path (Get-StampToolsFolder) "terraform-$Version" 'terraform.exe')) { Join-Path (Get-StampToolsFolder) "terraform-$Version" 'terraform.exe' } else { $PathProgram }) }
        Invoke-WithPath -Dirs @($Empty) -Body {
            if (-not (Test-Path -LiteralPath (Join-Path (Get-StampToolsFolder) "terraform-$Version" 'terraform.exe'))) {
                $thrown = ({ Get-TerraformBinary -Values @{ other = 'x' } } | Should -Throw -PassThru).Exception
                $thrown.Reason | Should -Be 'terraform-missing'
                $thrown.Message | Should -Match 'stamp tools -Get'
            }
        }
    }
    It 'a values file that names a file that is not there is refused by the tool''s own name, never passed over' {
        Get-Reason { Get-StampToolPath -Name 'terraform' -Values @{ terraform_path = (Join-Path $TestDrive 'not-there') } -Folder $Own } | Should -Be 'terraform-missing'
        Get-Reason { Get-StampToolPath -Name 'az' -Values @{ az_path = (Join-Path $TestDrive 'not-there') } -Folder $Own } | Should -Be 'az-cli-missing'
    }
    It 'the look itself does not refuse for it: missing, with the values file as its source; twin: without that line it is found on PATH' {
        $runner = { param($StartInfo) $null = $StartInfo; @{ exit = 0; stdout = (@{ terraform_version = $Version } | ConvertTo-Json); stderr = '' } }
        Invoke-WithPath -Dirs @($OnPath) -Body {
            $s = Get-StampToolStatus -Name 'terraform' -Values @{ terraform_path = (Join-Path $TestDrive 'not-there') } -Folder $Empty -Runner $runner
            $s.state | Should -Be 'missing'; $s.source | Should -Be 'values'; $s.needed | Should -BeTrue; $s.path | Should -BeNullOrEmpty
            (Get-StampToolStatus -Name 'terraform' -Values @{} -Folder $Empty -Runner $runner).state | Should -Be 'right'
        }
    }
    It 'Terraform on PATH in <found>: <state>, and Get is offered: <needed>' -ForEach @(
        @{ found = 'the pinned version'; other = $false; state = 'right'; needed = $false },
        @{ found = 'another version'; other = $true; state = 'other-version'; needed = $true }
    ) {
        $says = $(if ($other) { '0.0.1' } else { $Version })
        $runner = { param($StartInfo) $null = $StartInfo; @{ exit = 0; stdout = (@{ terraform_version = $says } | ConvertTo-Json); stderr = '' } }
        Invoke-WithPath -Dirs @($OnPath) -Body {
            $s = Get-StampToolStatus -Name 'terraform' -Values @{} -Folder $Empty -Runner $runner
            $s.state | Should -Be $state; $s.needed | Should -Be $needed; $s.source | Should -Be 'path'; $s.found | Should -Be $says
        }
    }
    It 'missing is missing; a copy in the stamp''s own folder is right without being started; one that does not say its version is not right' {
        $never = { param($StartInfo) $null = $StartInfo; throw 'the own copy is not started' }
        Invoke-WithPath -Dirs @($Empty) -Body {
            $m = Get-StampToolStatus -Name 'terraform' -Values @{} -Folder $Empty -Runner $never
            $m.state | Should -Be 'missing'; $m.needed | Should -BeTrue; $m.path | Should -BeNullOrEmpty
            $o = Get-StampToolStatus -Name 'terraform' -Values @{} -Folder $Own -Runner $never
            $o.state | Should -Be 'right'; $o.source | Should -Be 'own'; $o.needed | Should -BeFalse
        }
        Invoke-WithPath -Dirs @($OnPath) -Body {
            $u = Get-StampToolStatus -Name 'terraform' -Values @{} -Folder $Empty -Runner { param($StartInfo) $null = $StartInfo; @{ exit = 1; stdout = ''; stderr = 'no' } }
            $u.state | Should -Be 'other-version'; $u.found | Should -Be ''; $u.needed | Should -BeTrue
        }
    }
    It 'an Azure CLI an administrator installed is found on PATH and is enough, in the listed version or another; twin: a Terraform in another version is not' {
        $dir = Join-Path $TestDrive 'az-on-path'; $bin = Join-Path $dir 'bin'
        $null = New-Item -ItemType Directory -Path $bin -Force
        if ($IsWindows) {
            Set-Content -LiteralPath (Join-Path $bin 'az.cmd') -Value "@IF EXIST `"%~dp0\..\python.exe`" (`r`n  SET AZ_INSTALLER=MSI`r`n  `"%~dp0\..\python.exe`" -IBm azure.cli %*`r`n)"
            Set-Content -LiteralPath (Join-Path $dir 'python.exe') -Value 'example'
        } else { $null = New-FakeProgram -Dir $bin -Name 'az' }
        foreach ($says in '2.60.0', [string] $Rules.tools.az.version) {
            $seen = @{ arguments = @() }
            $runner = { param($StartInfo) $seen.arguments = @($StartInfo.ArgumentList); @{ exit = 0; stdout = (@{ 'azure-cli' = $says } | ConvertTo-Json); stderr = '' } }
            Invoke-WithPath -Dirs @($bin) -Body {
                $s = Get-StampToolStatus -Name 'az' -Values @{} -Folder $Empty -Runner $runner
                $s.source | Should -Be 'path'; $s.found | Should -Be $says; $s.needed | Should -BeFalse
                $s.state | Should -Be $(if ($says -ceq [string] $Rules.tools.az.version) { 'right' } else { 'other-version' })
            }
            ($seen.arguments -join ' ') | Should -Match 'version --output json$'
        }
        $Rules.tools.az.other_version | Should -Be 'enough'
        $Rules.tools.terraform.other_version | Should -Be 'missing'
    }
}

Describe 'D2: the Azure CLI says itself how it was installed' {
    BeforeAll {
        function New-AzLayout {
            param([string] $Word)
            $dir = Join-Path $TestDrive ('azl-' + [guid]::NewGuid().ToString('N').Substring(0, 6)); $null = New-Item -ItemType Directory -Path (Join-Path $dir 'bin') -Force
            $set = $(if ($Word) { "  SET AZ_INSTALLER=$Word`r`n" } else { '' })
            Set-Content -LiteralPath (Join-Path $dir 'bin' 'az.cmd') -NoNewline -Value "::`r`n@IF EXIST `"%~dp0\..\python.exe`" (`r`n$set  `"%~dp0\..\python.exe`" -IBm azure.cli %*`r`n) ELSE (`r`n  echo Failed to load python executable.`r`n  exit /b 1`r`n)`r`n"
            Set-Content -LiteralPath (Join-Path $dir 'python.exe') -Value 'example'
            return (Join-Path $dir 'bin' 'az.cmd')
        }
    }
    It 'the archive''s az.cmd sets ZIP, and so does the stamp; twin: the installer''s sets MSI; twin: a file without the line sets nothing' {
        (Resolve-AzCliStart -AzCmdPath (New-AzLayout -Word 'ZIP') -OnWindows $true).env['AZ_INSTALLER'] | Should -Be 'ZIP'
        (Resolve-AzCliStart -AzCmdPath (New-AzLayout -Word 'MSI') -OnWindows $true).env['AZ_INSTALLER'] | Should -Be 'MSI'
        (Resolve-AzCliStart -AzCmdPath (New-AzLayout -Word '') -OnWindows $true).env.ContainsKey('AZ_INSTALLER') | Should -BeFalse
    }
    It 'the word reaches the az process, and no word is written in the code' {
        $psi = New-AzProcessStartInfo -Start (Resolve-AzCliStart -AzCmdPath (New-AzLayout -Word 'ZIP') -OnWindows $true) -Arguments @('version')
        $psi.Environment['AZ_INSTALLER'] | Should -Be 'ZIP'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'clients' 'AzCli.ps1') | Where-Object { $_ -notmatch '^\s*#' }) -join "`n" | Should -Not -Match 'MSI|ZIP'
    }
}

Describe 'D3: Terraform''s own folder is under the state folder, never beside stamp.ps1' {
    It 'every run of the client gets TF_DATA_DIR under the values file''s state folder; twin: the variable is the one Terraform reads' {
        $w = New-TestWorld
        $seen = [System.Collections.Generic.List[object]]::new()
        $version = [string] (Get-StampData 'terraform').cli.version
        $runner = { param($StartInfo) $seen.Add(@{ data = [string] $StartInfo.Environment['TF_DATA_DIR']; cwd = [string] $StartInfo.WorkingDirectory; arguments = @($StartInfo.ArgumentList) }); @{ exit = 0; stdout = (@{ terraform_version = $version } | ConvertTo-Json); stderr = '' } }
        $values = Get-StampValues -Path $w.values
        $values['terraform_path'] = $PSCommandPath   # a file that is there; the runner stands in for the program
        $client = New-LiveTerraformClient -Values $values -Runner $runner
        Initialize-TerraformClient -Client $client
        $seen.Count | Should -Be 1
        $seen[0].data | Should -Be (Join-Path $w.state 'terraform-data')
        $seen[0].data.StartsWith($RepoRoot) | Should -BeFalse
        (Get-StampData 'terraform').cli.data_dir_variable | Should -Be 'TF_DATA_DIR'
        (Get-Command New-TerraformStartInfo).Parameters['DataDir'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeTrue -Because 'no run can be described without it'
    }
    It 'a client made by hand around its own root, with no values, gets that root''s own folder said aloud (the moves check); one with values never does' {
        $root = Join-Path $TestDrive 'own-root'
        Get-TerraformClientDataDir -Client ([pscustomobject]@{ Binary = 'x'; RootDir = $root; Runner = {} }) | Should -Be (Join-Path $root '.terraform')
        $w = New-TestWorld
        Get-TerraformClientDataDir -Client ([pscustomobject]@{ RootDir = $root; Values = (Get-StampValues -Path $w.values) }) | Should -Be (Join-Path $w.state 'terraform-data')
        { Get-TerraformClientDataDir -Client ([pscustomobject]@{ RootDir = $root; Values = @{} }) } | Should -Throw -Because 'a live client without a state folder is refused, not sent to the program''s folder'
    }
    It 'the program''s folder is read-only and stamp plan still reaches its sign-in; afterwards the folder is byte for byte the same' {
        # A copy of what a run reads, made read-only; fakes unset; an Azure folder that is empty, so nothing can be signed in.
        $root = Join-Path $TestDrive 'program'; $null = New-Item -ItemType Directory -Path $root
        foreach ($item in 'stamp.ps1', 'lib', 'data', 'signers', 'modules', 'readback.schema.json', 'main.tf', 'providers.tf', 'variables.tf', 'versions.tf', '.terraform.lock.hcl') {
            if (Test-Path -LiteralPath (Join-Path $RepoRoot $item)) { Copy-Item -LiteralPath (Join-Path $RepoRoot $item) -Destination $root -Recurse }
        }
        $print = { @(Get-ChildItem -LiteralPath $root -Recurse -Force | Sort-Object FullName | ForEach-Object { if ($_.PSIsContainer) { "$($_.FullName.Substring($root.Length))/" } else { "$($_.FullName.Substring($root.Length)) $((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)" } }) }
        $before = & $print
        $before.Count | Should -BeGreaterThan 100
        if ($IsWindows) { Get-ChildItem -LiteralPath $root -Recurse -File -Force | ForEach-Object { $_.IsReadOnly = $true } } else { chmod -R a-w $root }
        try {
            $world = Join-Path $TestDrive 'ro-world'; $azure = Join-Path $world 'no-azure'; $null = New-Item -ItemType Directory -Path $azure -Force
            $values = Join-Path $world 'values.json'
            [ordered]@{
                profile = 'personal-research'; mode = 'CMMC'; prior_records_dir = (Join-Path $world 'prior'); state_dir = (Join-Path $world 'state'); state_storage_account = 'ststampexample'
                tenant_id = '11111111-2222-3333-4444-555555555555'; subscription_id = '44444444-4444-4444-4444-444444444444'
                stamp_admin_group_id = '22222222-2222-2222-2222-222222222222'; operator_user_object_id = '77777777-7777-7777-7777-777777777777'
                device_group_id = '33333333-3333-3333-3333-333333333333'; resource_group_name = 'rg-stamp-example'
                state_resource_group_name = 'rg-stamp-state-example'; location = 'eastus'
            } | ConvertTo-Json | Set-Content -LiteralPath $values -Encoding utf8
            $savedFake = $env:STAMP_FAKE_CLIENTS; $savedAzure = $env:AZURE_CONFIG_DIR
            try {
                $env:STAMP_FAKE_CLIENTS = $null; $env:AZURE_CONFIG_DIR = $azure
                # First: with that folder nothing is signed in (where there is an Azure CLI at all).
                $az = @(Get-Command -Name $(if ($IsWindows) { 'az.cmd' } else { 'az' }) -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
                if ($az.Count -gt 0) { $null = & $az[0].Source account show 2>&1; $LASTEXITCODE | Should -Not -Be 0 -Because 'az account show must fail before this test goes on' }
                Push-Location -LiteralPath $world
                try { $out = "`n" | & $Pwsh -NoProfile -NonInteractive -File (Join-Path $root 'stamp.ps1') plan -Values $values 2>&1 | ForEach-Object { "$_" }; $code = $LASTEXITCODE } finally { Pop-Location }
            } finally { $env:STAMP_FAKE_CLIENTS = $savedFake; $env:AZURE_CONFIG_DIR = $savedAzure }
            $code | Should -Be 2 -Because ($out -join "`n")
            ($out -join "`n") | Should -Match 'cannot sign in|not signed in|stamp signin|Azure CLI'
            ($out -join "`n") | Should -Not -Match '(?i)denied|read-only|could not be written'
            (& $print) | Should -Be $before
            Test-Path -LiteralPath (Join-Path $root '.terraform') | Should -BeFalse
        } finally { if ($IsWindows) { Get-ChildItem -LiteralPath $root -Recurse -File -Force | ForEach-Object { $_.IsReadOnly = $false } } else { chmod -R u+w $root } }
    }
    It 'with a real terraform: init and plan in a read-only folder leave it byte for byte the same; twin: without TF_DATA_DIR the same init fails or writes into it' -Skip:($IsWindows -or @(Get-Command -Name 'terraform' -CommandType Application -ErrorAction SilentlyContinue).Count -eq 0) {
        $binary = [string] @(Get-Command -Name 'terraform' -CommandType Application)[0].Source
        $print = { param($root) @(Get-ChildItem -LiteralPath $root -Recurse -Force | Sort-Object FullName | ForEach-Object { if ($_.PSIsContainer) { "$($_.Name)/" } else { "$($_.Name) $((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)" } }) }
        $results = @{}
        foreach ($kind in 'real', 'twin') {
            $root = Join-Path $TestDrive "tf-$kind"; $null = New-Item -ItemType Directory -Path $root
            $state = (Join-Path $TestDrive "tf-$kind-state.tfstate").Replace('\', '/')
            Set-Content -LiteralPath (Join-Path $root 'main.tf') -Value "terraform {`n  backend `"local`" {`n    path = `"$state`"`n  }`n}`nresource `"terraform_data`" `"example`" {}`n"
            $before = & $print $root
            chmod -R a-w $root
            try {
                $codes = @(foreach ($arguments in @('init', '-input=false', '-no-color'), @('plan', '-input=false', '-no-color', '-lock=false')) {
                        $si = New-TerraformStartInfo -Binary $binary -RootDir $root -Arguments $arguments -Environment (Get-TerraformBaseEnvironment) -DataDir (Join-Path $TestDrive "tf-$kind-data")
                        if ($kind -ceq 'twin') { $null = $si.Environment.Remove('TF_DATA_DIR') }
                        [int] (Invoke-TerraformProcess -StartInfo $si).exit
                    })
            } finally { chmod -R u+w $root }
            $results[$kind] = @{ codes = $codes; same = ((& $print $root) -join '|') -ceq ($before -join '|') }
        }
        $results.real.codes | Should -Be @(0, 0)
        $results.real.same | Should -BeTrue
        ($results.twin.codes[0] -ne 0 -or -not $results.twin.same) | Should -BeTrue -Because 'without TF_DATA_DIR terraform init needs to write .terraform into the folder'
    }
}

Describe 'D2: the verb, stamp tools' {
    BeforeAll {
        function Set-FakeToolsMissing { param([string[]] $Names) $s = Read-FakeState; $s['tools_missing'] = @($Names); Save-FakeState $s }
    }
    It 'says for each what is there, writes it into the read-back, and makes no run bundle for the look' {
        $w = New-TestWorld
        Set-FakeToolsMissing -Names @('az')
        $r = Invoke-Stamp -Verb 'tools' -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'tools: Terraform \d+\.\d+\.\d+ is there'
        $r.output | Should -Match 'tools: Azure CLI \d+\.\d+\.\d+ is missing'
        $rb = Get-LatestReadback -World $w
        $rb.verb | Should -Be 'tools'
        @($rb.tools.rows | ForEach-Object { "$($_.name) $($_.state) $($_.needed)" }) | Should -Be @('terraform right False', 'az missing True')
        $rb.tools.rows[1].from | Should -Be 'Microsoft'
        $rb.tools.get_offered | Should -Be (Test-StampToolsSystem)
        $r.output | Should -Not -Match '\] bundle ' -Because 'the look is the page''s own, like a timed read'
        ($rb | ConvertTo-Json -Depth 8) | Should -Not -Match ([regex]::Escape($w.root)) -Because 'the read-back holds no path'
    }
    It 'a damaged record never stops it; twin: a copy of the stamp whose list does not name the verb refuses record-damaged; twin: stamp readback refuses in the same world' {
        $w = New-TestWorld
        $null = New-Item -ItemType Directory -Path $w.state -Force
        Set-Content -LiteralPath (Join-Path $w.state 'current.json') -Value '{ "state": "appl'
        $r = Invoke-Stamp -Verb 'tools' -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Not -Match 'record'
        (Invoke-Stamp -Verb 'readback' -Values $w.values).output | Should -Match "stamp's record can't be read"
        @((Get-StampData 'files').record.without) | Should -Contain 'tools'
        $copy = Join-Path $TestDrive 'stamp-copy'; $null = New-Item -ItemType Directory -Path (Join-Path $copy 'tests' 'pester') -Force
        foreach ($item in 'stamp.ps1', 'lib', 'data', 'signers', 'readback.schema.json') { Copy-Item -LiteralPath (Join-Path $RepoRoot $item) -Destination $copy -Recurse }
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fakes') -Destination (Join-Path $copy 'tests' 'pester') -Recurse
        $files = Join-Path $copy 'data' 'files.json'
        (Get-Content -LiteralPath $files -Raw).Replace('"breakglass", "tools"]', '"breakglass"]') | Set-Content -LiteralPath $files -NoNewline
        $saved = $env:STAMP_FAKE_CLIENTS
        try {
            $env:STAMP_FAKE_CLIENTS = Join-Path $copy 'tests' 'pester' 'fakes' 'Clients.ps1'
            $out = & $Pwsh -NoProfile -NonInteractive -File (Join-Path $copy 'stamp.ps1') tools -Values $w.values 2>&1 | ForEach-Object { "$_" }
            $LASTEXITCODE | Should -Be 2 -Because ($out -join "`n")
            ($out -join "`n") | Should -Match "stamp's record can't be read"
        } finally { $env:STAMP_FAKE_CLIENTS = $saved }
    }
    It '-Get fetches what is missing and says again what is there; on a system the list has no programs for it refuses by name and fetches nothing' {
        $w = New-TestWorld
        Set-FakeToolsMissing -Names @('terraform', 'az')
        $r = Invoke-Stamp -Verb 'tools' -Values $w.values -ExtraArgs @('-Get')
        $calls = @((Read-FakeState).calls | Where-Object { $_ -like 'GET tool *' })
        if (Test-StampToolsSystem) {
            $r.exit | Should -Be 0 -Because $r.output
            $calls | Should -Be @('GET tool terraform', 'GET tool az')
            @((Get-LatestReadback -World $w).tools.rows | Where-Object { $_.needed }).Count | Should -Be 0
        } else {
            $r.exit | Should -Be 2 -Because $r.output
            $r.output | Should -Match 'refused: stamp tools -Get fetches Windows programs for 64-bit Intel or AMD'
            $r.output | Should -Match 'tools: Terraform \d+\.\d+\.\d+ is missing'
            $calls.Count | Should -Be 0
            (Get-LatestReadback -World $w).refusal | Should -Be 'tools-system'
        }
    }
    It 'in the function, on both legs: a system that does not fit refuses before anything is fetched; twin: one that fits fetches each needed tool once, and never one the values file names' {
        $made = { param([string[]] $Missing, [string] $FromValues = '')
            $state = @{ got = @(); missing = @($Missing) }
            $c = [pscustomobject]@{ State = $state; FromValues = $FromValues }
            $c | Add-Member ScriptMethod Status { return @(foreach ($n in 'terraform', 'az') { $gone = ($n -in $this.State.missing); @{ name = $n; label = $n; version = '1.0.0'; state = $(if ($gone) { 'missing' } else { 'right' }); found = ''; source = $(if ($n -ceq $this.FromValues) { 'values' } elseif ($gone) { '' } else { 'own' }); path = $null; needed = $gone } }) }
            $c | Add-Member ScriptMethod Get { param($Name, $OnStep) $null = $OnStep; $this.State.got += @($Name); $this.State.missing = @($this.State.missing | Where-Object { $_ -ne $Name }); return 'fetched' }
            return $c
        }
        $rb = New-Readback -Verb 'tools' -RunId '0123456789ab'
        $c = & $made @('terraform', 'az')
        Get-Reason { Invoke-StampTools -Tools $c -Readback $rb -Get -SystemFits $false } | Should -Be 'tools-system'
        $c.State.got.Count | Should -Be 0
        $rows = Invoke-StampTools -Tools $c -Readback $rb -Get -SystemFits $true
        $c.State.got | Should -Be @('terraform', 'az')
        @($rows | Where-Object { $_.needed }).Count | Should -Be 0
        $rb.tools.get_offered | Should -BeTrue
        $v = & $made @('terraform') 'terraform'
        $null = Invoke-StampTools -Tools $v -Readback $rb -Get -SystemFits $true
        $v.State.got.Count | Should -Be 0 -Because 'the values file wins, so fetching would change nothing'
    }
    It 'on a system that is not 64-bit Windows, with the real client: stamp tools says what is there and what is missing, and -Get refuses by name and makes no folder' -Skip:$FitsHere {
        $w = New-TestWorld
        $azure = Join-Path $w.root 'no-azure'; $null = New-Item -ItemType Directory -Path $azure
        $saved = $env:STAMP_FAKE_CLIENTS; $savedAzure = $env:AZURE_CONFIG_DIR
        $own = Get-StampToolsFolder; $ownBefore = Test-Path -LiteralPath $own
        try {
            $env:STAMP_FAKE_CLIENTS = $null; $env:AZURE_CONFIG_DIR = $azure
            $look = Invoke-Stamp -Verb 'tools' -Values $w.values
            $get = Invoke-Stamp -Verb 'tools' -Values $w.values -ExtraArgs @('-Get')
        } finally { $env:STAMP_FAKE_CLIENTS = $saved; $env:AZURE_CONFIG_DIR = $savedAzure }
        $look.exit | Should -Be 0 -Because $look.output
        $look.output | Should -Match 'clients live'
        foreach ($label in 'Terraform', 'Azure CLI') { $look.output | Should -Match "tools: $label .*(is there|is missing)" }
        $get.exit | Should -Be 2 -Because $get.output
        $get.output | Should -Match 'refused: stamp tools -Get fetches Windows programs'
        Test-Path -LiteralPath $own | Should -Be $ownBefore
    }
    It '-Get belongs to stamp tools: on another verb it is refused before anything is read' {
        $w = New-TestWorld
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values -ExtraArgs @('-Get')
        $r.exit | Should -Be 2
        $r.output | Should -Match 'switch-of-another-verb: -Get belongs to stamp tools'
    }
    It 'the progress events of a fetch name the tool and how far it is, with fields data lists' {
        $file = Join-Path $TestDrive 'tools-progress.jsonl'
        Start-StampProgress -Path $file
        try {
            $c = [pscustomobject]@{ Asked = 0 }
            $c | Add-Member ScriptMethod Status { $this.Asked++; $gone = ($this.Asked -le 1); return @(@{ name = 'terraform'; label = 'Terraform'; version = '1.0.0'; state = $(if ($gone) { 'missing' } else { 'right' }); found = ''; source = ''; path = $null; needed = $gone }) }
            $c | Add-Member ScriptMethod Get { param($Name, $OnStep) & $OnStep 'fetch' 40 $Name; & $OnStep 'unpack' 100 $Name; return 'fetched' }
            $null = Invoke-StampTools -Tools $c -Readback (New-Readback -Verb 'tools' -RunId '0123456789ab') -Get -SystemFits $true
        } finally { Stop-StampProgress }
        $events = @(Get-Content -LiteralPath $file | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable })
        @($events | ForEach-Object { "$($_.kind) $($_.id) $($_.tool) $($_.percent)" }) | Should -Be @('stage tools fetch terraform 40', 'stage tools unpack terraform 100')
        $allowed = @((Get-StampData 'terraform').progress.optional_fields)
        foreach ($e in $events) { @($e.Keys | Where-Object { $_ -notin @('utc', 'kind', 'id', 'state', 'seconds') }) | ForEach-Object { $_ | Should -BeIn $allowed } }
    }
}

Describe 'D4: the page says what is missing, in data''s words, from what the verb wrote' {
    BeforeAll {
        $script:Ui = Get-StampData 'ui'
        function New-ToolsSession {
            param([string[]] $Missing = @(), [bool] $Offered = $true, [switch] $Practice)
            $w = New-TestWorld
            $s = New-UiSession -ValuesPath $w.values -Practice:$Practice
            $s.tools = @{ get_offered = $Offered; rows = @(foreach ($n in 'terraform', 'az') { $row = Get-StampToolRow -Name $n; @{ name = $n; state = $(if ($n -in $Missing) { 'missing' } else { 'right' }); source = ''; needed = ($n -in $Missing); label = $row.label; version = $row.version; from = $row.from; licence = $row.licence; size = $row.size } }) }
            return $s
        }
    }
    It 'two are missing: "Two programs are missing.", one button "Get them", and for each what is fetched, from whom, how large and under which licence' {
        $v = Get-UiToolsView -Session (New-ToolsSession -Missing 'terraform', 'az') -Active $false
        $v.line | Should -Be 'Two programs are missing.'
        $v.button.label | Should -Be 'Get them'; $v.button.action | Should -Be 'tools-get'
        $v.items.Count | Should -Be 2
        $v.items[0] | Should -Match '^Terraform \d+\.\d+\.\d+, from HashiCorp: about \d+ MB, under the Business Source License 1\.1\.$'
        $v.items[1] | Should -Match '^Azure CLI 2\.\d+\.\d+, from Microsoft: about 89 MB, under the MIT License\.$'
        $Ui.actions['tools-get'].verb | Should -Be 'tools'; @($Ui.actions['tools-get'].arguments) | Should -Be @('-Get')
    }
    It 'one is missing: "One program is missing."; twin: none is missing, and there is no line' {
        (Get-UiToolsView -Session (New-ToolsSession -Missing 'az') -Active $false).line | Should -Be 'One program is missing.'
        Get-UiToolsView -Session (New-ToolsSession) -Active $false | Should -BeNullOrEmpty
    }
    It 'in practice mode the line does not appear, and the server starts no look; twin: outside practice mode it does both' {
        $p = New-ToolsSession -Missing 'terraform', 'az' -Practice
        Get-UiToolsView -Session $p -Active $false | Should -BeNullOrEmpty
        $p.tools = $null; $p.read_once = $true
        Start-UiToolsLook -Session $p | Should -BeFalse
        $p.run | Should -BeNullOrEmpty
        (Get-UiState -Session (New-ToolsSession -Missing 'terraform', 'az')).tools.line | Should -Be 'Two programs are missing.'
        (Get-UiState -Session (New-ToolsSession -Missing 'terraform', 'az' -Practice)).tools | Should -BeNullOrEmpty
    }
    It 'on a system that can''t fetch them the line is there and the button is not; while something runs there is no button either' {
        $v = Get-UiToolsView -Session (New-ToolsSession -Missing 'terraform' -Offered $false) -Active $false
        $v.line | Should -Be 'One program is missing.'; $v.button | Should -BeNullOrEmpty; $v.note | Should -Match 'Install them'
        $v.items[0] | Should -Not -Match 'MB'
        (Get-UiToolsView -Session (New-ToolsSession -Missing 'terraform') -Active $true).button | Should -BeNullOrEmpty
    }
    It 'the rows <name> lead to "Get them" where the verb said this system can; twin: where it can''t, or has not said, they stay as they are' -ForEach @(@{ name = 'terraform-missing' }, @{ name = 'terraform-version' }, @{ name = 'az-cli-missing' }) {
        $last = @{ result = 'refused'; refusal = $name }
        $with = Get-UiProblemView -Last $last -Tools @{ get_offered = $true; rows = @() }
        $with.button.action | Should -Be 'tools-get'; $with.button.label | Should -Be 'Get them'
        $with.next | Should -Not -Match '(?i)install'
        foreach ($tools in @{ get_offered = $false; rows = @() }, $null) {
            $without = Get-UiProblemView -Last $last -Tools $tools
            $without.button | Should -BeNullOrEmpty
            $without.next | Should -Be ([string] $Ui.refusals.known[$name].next)
            $without.next | Should -Match '(?i)install'
        }
        $with.message | Should -Be $without.message
    }
    It 'a program the values file names, not there or in another version (<state>): the line to correct instead of a button that can''t help; twin: without that line in the values file the button is there' -ForEach @(@{ state = 'missing' }, @{ state = 'other-version' }) {
        $s = New-ToolsSession -Missing 'terraform'
        $row = $s.tools.rows[0]; $row.values_key = 'terraform_path'
        $last = @{ result = 'refused'; refusal = 'terraform-version' }
        (Get-UiToolsView -Session $s -Active $false).button.action | Should -Be 'tools-get'
        (Get-UiProblemView -Last $last -Tools $s.tools).button.action | Should -Be 'tools-get'
        $row.source = 'values'; $row.state = $state
        $v = Get-UiToolsView -Session $s -Active $false
        $v.button | Should -BeNullOrEmpty; $v.note | Should -BeNullOrEmpty
        $v.items[0] | Should -Match '^The values file names a Terraform .*\(terraform_path\)\. Correct that line or take it out'
        $p = Get-UiProblemView -Last $last -Tools $s.tools
        $p.button | Should -BeNullOrEmpty; $p.next | Should -Be $v.items[0]
        (Get-UiProblemView -Last @{ result = 'refused'; refusal = 'az-cli-missing' } -Tools $s.tools).button.action | Should -Be 'tools-get' -Because 'the other program is a matter of its own'
        # With the Azure CLI missing as well, the button is there for that one.
        $s.tools.rows[1].needed = $true; $s.tools.rows[1].state = 'missing'
        (Get-UiToolsView -Session $s -Active $false).button.action | Should -Be 'tools-get'
    }
    It 'end to end: a values file that names a Terraform that is not there gets an answer, and the server asks only once; a look that is refused starts no second one by itself' {
        $w = New-TestWorld
        Set-TestValues -World $w -Changes @{ terraform_path = (Join-Path $w.root 'no-terraform') }
        $saved = @{ clients = $env:STAMP_FAKE_CLIENTS; azure = $env:AZURE_CONFIG_DIR }
        $session = New-UiSession -ValuesPath $w.values
        $wait = { $until = [datetime]::UtcNow.AddSeconds(120); while ($null -ne $session.run -and [datetime]::UtcNow -lt $until) { Update-UiRun -Session $session; Start-Sleep -Milliseconds 100 } }
        $session.read_once = $true
        try {
            $env:STAMP_FAKE_CLIENTS = $null; $env:AZURE_CONFIG_DIR = (Join-Path $w.root 'no-azure')   # the real look: it signs in nowhere
            Start-UiToolsLook -Session $session | Should -BeTrue
            & $wait
        } finally { $env:STAMP_FAKE_CLIENTS = $saved.clients; $env:AZURE_CONFIG_DIR = $saved.azure }
        $row = @($session.tools.rows | Where-Object { $_.name -eq 'terraform' })[0]
        $row.state | Should -Be 'missing'; $row.source | Should -Be 'values'; $row.values_key | Should -Be 'terraform_path'
        @((Get-UiState -Session $session).tools.items | Where-Object { $_ -match 'terraform_path' }).Count | Should -Be 1
        # Refused for another reason: no answer, and no second look by itself.
        $session.tools = $null; $session.tools_clock = $null
        Set-TestValues -World $w -Changes @{ profile = 'no-such-profile' }
        Start-UiToolsLook -Session $session | Should -BeTrue
        & $wait
        $session.tools | Should -BeNullOrEmpty
        $session.tools_clock = $null
        Start-UiToolsLook -Session $session | Should -BeFalse
    }
    It 'while they are fetched the line under the sentence says which one and how far' {
        $s = New-ToolsSession -Missing 'terraform'
        $progress = Join-Path $TestDrive 'ui-tools-progress.jsonl'
        Set-Content -LiteralPath $progress -Value @('{"utc":"2026-01-01T00:00:00Z","kind":"stage","id":"tools","state":"started","seconds":0}', '{"utc":"2026-01-01T00:00:01Z","kind":"stage","id":"tools fetch","state":"working","seconds":0,"tool":"terraform","percent":42}')
        Get-UiRunTitle -Run @{ action = 'tools-get'; progress = $progress } -Tools $s.tools | Should -Be 'Fetching Terraform: 42%'
        Add-Content -LiteralPath $progress -Value '{"utc":"2026-01-01T00:00:02Z","kind":"stage","id":"tools unpack","state":"working","seconds":0,"tool":"terraform","percent":100}'
        Get-UiRunTitle -Run @{ action = 'tools-get'; progress = $progress } -Tools $s.tools | Should -Match '^Unpacking Terraform'
        Get-UiRunTitle -Run @{ action = 'tools-get'; progress = (Join-Path $TestDrive 'none.jsonl') } -Tools $s.tools | Should -Be 'Getting the programs'
    }
    It 'end to end on the fakes: the server''s own look fills the line from the verb''s read-back, and the button''s action empties it (or is refused by name where this system can''t fetch)' {
        $w = New-TestWorld
        $s = Read-FakeState; $s['tools_missing'] = @('terraform', 'az'); Save-FakeState $s
        $session = New-UiSession -ValuesPath $w.values
        $wait = { $until = [datetime]::UtcNow.AddSeconds(120); while ($null -ne $session.run -and [datetime]::UtcNow -lt $until) { Update-UiRun -Session $session; Start-Sleep -Milliseconds 100 } }
        $session.read_once = $true
        Start-UiToolsLook -Session $session | Should -BeTrue
        $session.run.quiet | Should -BeTrue
        Start-UiToolsLook -Session $session | Should -BeFalse -Because 'one look at a time'
        & $wait
        $session.tools | Should -Not -BeNullOrEmpty
        $state = Get-UiState -Session $session
        $state.tools.line | Should -Be 'Two programs are missing.'
        Start-UiToolsLook -Session $session | Should -BeFalse -Because 'the look has answered'
        (Start-UiRun -Session $session -Action 'tools-get').status | Should -Be 202
        & $wait
        if (Test-StampToolsSystem) {
            $session.last.result | Should -Be 'ok'
            (Get-UiState -Session $session).tools | Should -BeNullOrEmpty
        } else {
            $session.last.refusal | Should -Be 'tools-system'
            $after = Get-UiState -Session $session
            $after.problem.message | Should -Be ([string] $Ui.refusals.known['tools-system'].message)
            $after.tools.button | Should -BeNullOrEmpty
        }
    }
    It 'the page shows the line the server sends and adds nothing: one section, one button that starts the action it was given' {
        $js = Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' 'ui.js') -Raw
        $js | Should -Match 'S\.tools\.line'
        $js | Should -Match 'act\(S\.tools\.button\)'
        $js | Should -Not -Match 'tools-get|programs are missing|Get them'
        (Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' 'index.html') -Raw) | Should -Match '<section id="tools" class="notice" aria-live="polite" hidden></section>'
    }
}

Describe 'D: the one real download, on CI''s Windows leg only' {
    It 'both archives arrive from their makers, pass their size and sha256, and each program says the version the list names' -Skip:(-not ($FitsHere -and $env:GITHUB_ACTIONS -ceq 'true')) {
        # A short folder of the runner's own: the Azure CLI's paths are long. Nothing here signs in or touches a tenant.
        $folder = Join-Path $(if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }) ('st' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $azure = Join-Path $TestDrive 'no-azure-real'; $null = New-Item -ItemType Directory -Path $azure
        $savedAzure = $env:AZURE_CONFIG_DIR
        try {
            $env:AZURE_CONFIG_DIR = $azure
            $client = New-LiveToolsClient -Values @{} -Folder $folder
            foreach ($name in 'terraform', 'az') {
                $clock = [System.Diagnostics.Stopwatch]::StartNew()
                $client.Get($name, { param($Step, $Percent, $Tool) $null = $Step, $Percent, $Tool }) | Should -Be 'fetched'
                Write-Host "real download: $name fetched, checked and unpacked in $([int] $clock.Elapsed.TotalSeconds) s"
            }
            $rows = @($client.Status())
            @($rows | ForEach-Object { "$($_.name) $($_.state) $($_.source)" }) | Should -Be @('terraform right own', 'az right own')
            $runner = { param($StartInfo) Invoke-ToolProcess -StartInfo $StartInfo }
            foreach ($name in 'terraform', 'az') {
                $said = Get-StampToolVersion -Name $name -Path ([string] ($rows | Where-Object { $_.name -ceq $name }).path) -Runner $runner
                Write-Host "real download: $name version says $said"
                $said | Should -Be ([string] (Get-StampToolRow -Name $name).version)
            }
            (Resolve-AzCliStart -AzCmdPath ([string] ($rows | Where-Object { $_.name -ceq 'az' }).path) -OnWindows $true).env['AZ_INSTALLER'] | Should -Be 'ZIP'
            Get-Leftovers -Folder $folder | Sort-Object | Should -Be @("az-$((Get-StampToolRow -Name 'az').version)", "terraform-$((Get-StampToolRow -Name 'terraform').version)")
        } finally { $env:AZURE_CONFIG_DIR = $savedAzure; Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'somebody with the Terraform of an earlier Stamp (1.15.1) on PATH: the page says that one program is missing, "Get them" fetches the listed one, and from then on that one is used' -Skip:(-not ($FitsHere -and $env:GITHUB_ACTIONS -ceq 'true')) {
        # The real look, the real button and the real 1.15.1, through the page's own server code: what a person with an older copy
        # sees after an update. No fakes and no sign-in: stamp tools asks no tenant.
        $before = [ordered]@{ name = 'terraform'; label = 'Terraform'; licence = 'Business Source License 1.1'; version = '1.15.1'; host = 'releases.hashicorp.com'; listed = $true; program = @('terraform.exe')
            address = 'https://releases.hashicorp.com/terraform/1.15.1/terraform_1.15.1_windows_amd64.zip'; size = [long] 35595273; sha256 = '3890c08de67ebef2a3f8948b8b0afe53e28ed2f4eb84d1d2246f5b61d8ebd393' }
        $version = [string] (Get-StampToolRow -Name 'terraform').version
        $own = Get-StampToolsFolder
        Test-Path -LiteralPath $own | Should -BeFalse -Because 'this test deletes that folder at the end, so it must be its own'
        $az = [string] @(Get-Command -Name 'az.cmd' -CommandType Application)[0].Source   # the runner's own Azure CLI: enough in any version
        $w = New-TestWorld
        $old = Join-Path $w.root 'old'; $azure = Join-Path $w.root 'no-azure'; $null = New-Item -ItemType Directory -Path $azure
        $null = Save-StampTool -Client (New-LiveToolsClient -Values @{}).Transport -Name 'terraform' -Folder $old -Row $before
        $oldHome = Join-Path $old 'terraform-1.15.1'
        $saved = @{ clients = $env:STAMP_FAKE_CLIENTS; azure = $env:AZURE_CONFIG_DIR; path = $env:PATH }
        try {
            $env:STAMP_FAKE_CLIENTS = $null; $env:AZURE_CONFIG_DIR = $azure
            $env:PATH = @($oldHome, (Split-Path -Parent $az), [Environment]::SystemDirectory) -join [System.IO.Path]::PathSeparator
            $session = New-UiSession -ValuesPath $w.values
            $wait = { $until = [datetime]::UtcNow.AddSeconds(300); while ($null -ne $session.run -and [datetime]::UtcNow -lt $until) { Update-UiRun -Session $session; Start-Sleep -Milliseconds 200 } }
            $session.read_once = $true
            Start-UiToolsLook -Session $session | Should -BeTrue
            & $wait
            $line = (Get-UiState -Session $session).tools
            Write-Host "1.15.1 on PATH: the page says '$($line.line)' '$($line.items -join ' | ')', button '$($line.button.label)'"
            $line.line | Should -Be 'One program is missing.'
            $line.items[0] | Should -Match "^Terraform $([regex]::Escape($version)), from HashiCorp: about \d+ MB"
            $line.button.action | Should -Be 'tools-get'
            (Start-UiRun -Session $session -Action ([string] $line.button.action)).status | Should -Be 202
            & $wait
            $session.last.result | Should -Be 'ok' -Because ($session.log -join "`n")
            (Get-UiState -Session $session).tools | Should -BeNullOrEmpty
            $at = Get-StampToolPath -Name 'terraform' -Values @{}
            $at.source | Should -Be 'own' -Because '1.15.1 still lies on PATH'
            $said = Get-StampToolVersion -Name 'terraform' -Path ([string] $at.path) -Runner { param($StartInfo) Invoke-ToolProcess -StartInfo $StartInfo }
            Write-Host "after Get them: $($at.source), it says $said"
            $said | Should -Be $version
        } finally {
            $env:STAMP_FAKE_CLIENTS = $saved.clients; $env:AZURE_CONFIG_DIR = $saved.azure; $env:PATH = $saved.path
            if (Test-Path -LiteralPath $own) { Remove-Item -LiteralPath $own -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}
