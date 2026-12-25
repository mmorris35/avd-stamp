# Records are written whole or not at all (lib/Common.ps1 Write-WholeFile): a run that is killed leaves the old record.
BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1') }

Describe 'Write-WholeFile' {
    BeforeEach { $script:f = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json" }
    It 'writes a new file and replaces an old one, and leaves nothing beside it' {
        Write-JsonFile -Path $f -Value @{ a = 1 }
        Write-JsonFile -Path $f -Value @{ a = 2 }
        (Read-JsonFile $f).a | Should -Be 2
        @(Get-ChildItem -LiteralPath $TestDrive -Filter "$(Split-Path -Leaf $f)*").Count | Should -Be 1
    }
    It 'a file that was closed further than its folder stays so' {
        Write-JsonFile -Path $f -Value @{ a = 1 }
        if ($IsWindows) {
            $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            $rules = [System.Security.AccessControl.FileSecurity]::new(); $rules.SetAccessRuleProtection($true, $false)
            $rules.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($me, 'FullControl', 'Allow'))
            [System.IO.FileSystemAclExtensions]::SetAccessControl([System.IO.FileInfo]::new($f), $rules)
            $read = { $acl = [System.IO.FileSystemAclExtensions]::GetAccessControl([System.IO.FileInfo]::new($f), 'Access'); "$($acl.AreAccessRulesProtected) $(@($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])).Count)" }
        } else {
            [System.IO.File]::SetUnixFileMode($f, [System.IO.UnixFileMode] 'UserRead, UserWrite')
            $read = { [string] [System.IO.File]::GetUnixFileMode($f) }
        }
        $before = & $read
        Write-JsonFile -Path $f -Value @{ a = 2 }
        (Read-JsonFile $f).a | Should -Be 2
        & $read | Should -Be $before
        $before | Should -Be $(if ($IsWindows) { 'True 1' } else { 'UserWrite, UserRead' }) -Because 'or the test proves nothing'
    }
    It 'what a killed run left beside it goes with the next write when it is half; twin: a file of this moment may be another writer''s and stays' {
        Write-JsonFile -Path $f -Value @{ a = 1 }
        Set-Content -LiteralPath "$f.111.tmp" -Value 'half'; (Get-Item -LiteralPath "$f.111.tmp").LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-2)
        Set-Content -LiteralPath "$f.222.tmp" -Value 'half'
        Write-JsonFile -Path $f -Value @{ a = 2 }
        Test-Path -LiteralPath "$f.111.tmp" | Should -BeFalse
        Test-Path -LiteralPath "$f.222.tmp" | Should -BeTrue
        Remove-Item -LiteralPath "$f.222.tmp"
    }
    It 'when it can''t be put in place, the old record is whole and the error is not swallowed' {
        $dir = "$f.d"; $null = New-Item -ItemType Directory -Path $dir; Set-Content -LiteralPath (Join-Path $dir 'x') -Value 'x'
        $e = { Write-WholeFile -Path $dir -Text 'new' -Waits @(1, 1) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'record-not-written'
        Get-Content -LiteralPath (Join-Path $dir 'x') | Should -Be 'x'
        $kept = "$dir.$PID.new.not-written"
        Get-Content -LiteralPath $kept | Should -Be 'new' -Because 'the work it records is done: the text is kept'
        $e.Exception.Message | Should -Match ([regex]::Escape($kept))
        $e.Exception.Message | Should -Not -Match '\{\w+\}'
        @(Get-ChildItem -LiteralPath $TestDrive -Filter '*.tmp').Count | Should -Be 0
    }
    It 'when the other name is blocked too, the text stays where it is, and the refusal names that file' {
        $dir = "$f.d"; $null = New-Item -ItemType Directory -Path $dir, "$dir.$PID.new.not-written"
        foreach ($d in $dir, "$dir.$PID.new.not-written") { Set-Content -LiteralPath (Join-Path $d 'x') -Value 'x' }
        $e = { Write-WholeFile -Path $dir -Text '{ "a": 7 }' -Waits @(1) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'record-not-written'
        $left = @(Get-ChildItem -LiteralPath $TestDrive -Filter "$(Split-Path -Leaf $dir).*.tmp")
        $left.Count | Should -Be 1
        (Read-JsonFile $left[0].FullName).a | Should -Be 7
        $e.Exception.Message | Should -Match ([regex]::Escape($left[0].FullName))
        # hours later another run writes that record: a whole text stays
        Remove-Item -LiteralPath $dir -Recurse; $left[0].LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-3); $script:KeptRecords = @{}
        Write-JsonFile -Path $dir -Value @{ a = 8 }
        (Read-JsonFile $left[0].FullName).a | Should -Be 7
    }
    It 'this run removes what it kept once a later write works; twin: another run''s file stays' {
        $null = New-Item -ItemType Directory -Path $f; Set-Content -LiteralPath (Join-Path $f 'x') -Value 'x'
        { Write-WholeFile -Path $f -Text '{ "a": 1 }' -Waits @(1) } | Should -Throw
        Set-Content -LiteralPath "$f.1.not-written" -Value '{ "a": 0 }'
        Test-Path -LiteralPath "$f.$PID.new.not-written" | Should -BeTrue -Because 'or the test proves nothing'
        Remove-Item -LiteralPath $f -Recurse
        Write-JsonFile -Path $f -Value @{ a = 2 }
        Test-Path -LiteralPath "$f.$PID.new.not-written" | Should -BeFalse
        Test-Path -LiteralPath "$f.1.not-written" | Should -BeTrue
    }
    It 'the text is on the disk before it takes its place (a power cut would leave zeros otherwise)' {
        $code = [regex]::Match((Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'Common.ps1') -Raw), '(?s)function Write-WholeFile \{.*?\n\}').Value
        $code.IndexOf('.Flush($true)') | Should -BeGreaterThan 0
        $code.IndexOf('.Flush($true)') | Should -BeLessThan $code.IndexOf('::Move($new, $Path')
    }
    It 'the refusal carries what the system said' {
        $null = New-Item -ItemType Directory -Path $f; Set-Content -LiteralPath (Join-Path $f 'x') -Value 'x'
        $said = try { [System.IO.File]::WriteAllText("$f.t", 'x'); [System.IO.File]::Move("$f.t", $f, $true) } catch { $_.Exception.InnerException.Message.TrimEnd('.') }
        $said | Should -Not -BeNullOrEmpty
        ({ Write-WholeFile -Path $f -Text 'x' -Waits @(1) } | Should -Throw -PassThru).Exception.Message | Should -Match ([regex]::Escape(($said -split "'")[0].Trim()))
    }
    It 'a program that holds the file for two seconds is waited for; twin: with one second of patience it is not (Windows; elsewhere nobody can hold it)' -Skip:(-not $IsWindows) {
        Write-JsonFile -Path $f -Value @{ a = 1 }
        foreach ($c in @(@{ waits = $null; ok = $true }, @{ waits = [int[]] (@(50) * 10); ok = $false })) {
            $held = [System.IO.File]::Open($f, 'Open', 'Read', 'Read')
            $ps = [powershell]::Create().AddScript({ param($File) Start-Sleep -Seconds 2; $File.Dispose() }).AddArgument($held)
            $h = $ps.BeginInvoke()
            try {
                if ($c.ok) { Write-WholeFile -Path $f -Text '{ "a": 2 }'; (Read-JsonFile $f).a | Should -Be 2 }
                else { ({ Write-WholeFile -Path $f -Text '{ "a": 3 }' -Waits $c.waits } | Should -Throw -PassThru).Exception.Reason | Should -Be 'record-not-written' }
            } finally { $null = $ps.EndInvoke($h); $ps.Dispose() }
        }
        (Read-JsonFile $f).a | Should -Be 2 -Because 'the old record is whole'
        (Read-JsonFile "$f.$PID.$(Get-TextMark -Bytes ([System.IO.File]::ReadAllBytes($f))).not-written").a | Should -Be 3
    }
    It 'the patience in data is about half a minute, with short pauses first' {
        $all = @(foreach ($w in @((Get-StampData 'files').waits)) { @([int] $w.ms) * [int] $w.tries })
        ($all | Measure-Object -Sum).Sum | Should -BeGreaterThan 20000
        ($all | Measure-Object -Sum).Sum | Should -BeLessThan 60000
        ($all -join ',') | Should -Be (@($all | Sort-Object) -join ',')
    }
    It 'a reader beside a writer never sees half a record; twin: written in place, it does' {
        $big = @{ rows = @(1..4000 | ForEach-Object { "row $_ " + ('x' * 60) }) }
        Write-JsonFile -Path $f -Value $big
        $reader = {
            param($Path, $Stop)
            $bad = 0; $n = 0
            while (-not (Test-Path -LiteralPath $Stop)) {
                try { $s = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite,Delete'); try { $t = [System.IO.StreamReader]::new($s).ReadToEnd() } finally { $s.Dispose() }; $n++; if (-not $t.TrimEnd().EndsWith('}')) { $bad++ } } catch { $null = $_ }
                [Threading.Thread]::Sleep(1)   # a reader, not a wall: a real one leaves gaps
            }
            return @{ bad = $bad; read = $n }
        }
        $run = { param([scriptblock] $Write)
            $stop = "$f.$([guid]::NewGuid().ToString('N')).stop"
            $ps = [powershell]::Create().AddScript($reader).AddArgument($f).AddArgument($stop)
            $h = $ps.BeginInvoke()
            try { foreach ($i in 1..150) { & $Write } } finally { Set-Content -LiteralPath $stop -Value '' }
            $r = $ps.EndInvoke($h)[0]; $ps.Dispose(); return $r
        }
        $text = ($big | ConvertTo-Json -Depth 5)
        $whole = & $run { Write-WholeFile -Path $f -Text $text }
        $whole.read | Should -BeGreaterThan 5
        $whole.bad | Should -Be 0
        $inPlace = & $run { try { $s = [System.IO.File]::Open($f, 'Create', 'Write', 'ReadWrite'); try { $b = [Text.Encoding]::UTF8.GetBytes($text); $s.Write($b, 0, 1000); $s.Flush(); [Threading.Thread]::Sleep(5); $s.Write($b, 1000, $b.Length - 1000) } finally { $s.Dispose() } } catch { $null = $_ } }
        $inPlace.bad | Should -BeGreaterThan 0 -Because 'or the test above proves nothing'
    }
}
