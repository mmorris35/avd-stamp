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
    It 'what a killed run left beside it goes with the next write; twin: a file of this moment may be another writer''s and stays' {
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
        { Write-WholeFile -Path $dir -Text 'new' } | Should -Throw
        Get-Content -LiteralPath (Join-Path $dir 'x') | Should -Be 'x'
        @(Get-ChildItem -LiteralPath $TestDrive -Filter '*.tmp').Count | Should -Be 0
    }
    It 'a reader beside a writer never sees half a record; twin: written in place, it does' {
        $big = @{ rows = @(1..4000 | ForEach-Object { "row $_ " + ('x' * 60) }) }
        Write-JsonFile -Path $f -Value $big
        $reader = {
            param($Path, $Stop)
            $bad = 0; $n = 0
            while (-not (Test-Path -LiteralPath $Stop)) {
                try { $s = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite,Delete'); try { $t = [System.IO.StreamReader]::new($s).ReadToEnd() } finally { $s.Dispose() }; $n++; if (-not $t.TrimEnd().EndsWith('}')) { $bad++ } } catch { $null = $_ }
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
