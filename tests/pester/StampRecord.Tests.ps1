# The stamp's current record (lib/Common.ps1 Read-StampRecord): a damaged one never reads as "nothing is stamped", and no run
# works from one that it knows is not the latest without saying so. undo always works.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Phrases = (Get-StampData 'confirmations').phrases
    function New-BuiltWorld {
        return New-StampedTestWorld   # built once for this file, put back for each test
    }
    function Get-RecordPath { param($World) return (Join-Path $World.state 'current.json') }
    function New-StateDir { $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8)); $null = New-Item -ItemType Directory -Path $dir; return $dir }
    function Set-Kept {
        # A file beside the record, as a run leaves it: Base is the text it was meant to replace.
        param([string] $Dir, [string] $Text, [AllowNull()][string] $Base, [int] $Run = 111, [string] $Ending = '.not-written')
        $mark = $(if ($Base) { Get-TextMark -Bytes ([System.Text.Encoding]::UTF8.GetBytes($Base)) } else { 'new' })
        $path = Join-Path $Dir "current.json.$Run.$mark$Ending"
        [System.IO.File]::WriteAllText($path, $Text)
        return $path
    }
    $script:Damaged = [ordered]@{ empty = [byte[]]::new(0); zeros = [byte[]]::new(300); half = [System.Text.Encoding]::UTF8.GetBytes('{ "state": "appl') }
}

Describe 'the desktop that is built once for a file (Helpers.ps1 New-StampedTestWorld)' {
    It 'nothing of an earlier test stays: not in the folder, not in what is returned, not in the environment (twin: the changes were there before the next call)' {
        $files = { param($World) @(Get-ChildItem -LiteralPath $World.root -Recurse -File -Force | Sort-Object FullName | ForEach-Object { "$($_.FullName) $(Get-FileSha256 -Path $_.FullName)" }) }
        $one = New-StampedTestWorld
        $before = & $files $one
        $location = [string] $one.valuesObject.location
        $one.valuesObject.location = 'elsewhere'; $one['mine'] = 'left behind'
        Set-Content -LiteralPath (Join-Path $one.state 'extra.txt') -Value 'x'
        Remove-Item -LiteralPath (Get-RecordPath $one)
        $env:STAMP_FAKE_STATE_DIR = 'elsewhere'
        @(Compare-Object -ReferenceObject $before -DifferenceObject @(& $files $one)).Count | Should -Be 2 -Because 'twin: one file more and one less'
        $two = New-StampedTestWorld
        $two.root | Should -BeExactly $one.root -Because 'the fake tenant and the values file name the folder'
        @(Compare-Object -ReferenceObject $before -DifferenceObject @(& $files $two)) | Should -BeNullOrEmpty
        [string] $two.valuesObject.location | Should -BeExactly $location
        $two.Contains('mine') | Should -BeFalse
        $env:STAMP_FAKE_STATE_DIR | Should -BeExactly $two.fake
    }
}

Describe 'Read-JsonFile and an empty file' {
    It 'a file that holds nothing is refused as no JSON; twin: an empty object is one' {
        foreach ($k in $Damaged.Keys) {
            $f = Join-Path $TestDrive "$k.json"; [System.IO.File]::WriteAllBytes($f, $Damaged[$k])
            ({ Read-JsonFile $f } | Should -Throw -PassThru).Exception.Reason | Should -Be 'file-invalid' -Because $k
        }
        Set-Content -LiteralPath (Join-Path $TestDrive 'object.json') -Value '{}'
        (Read-JsonFile (Join-Path $TestDrive 'object.json')).Count | Should -Be 0
    }
}

Describe 'which record is the latest (Read-StampRecord)' {
    BeforeEach { $script:dir = New-StateDir; $script:old = '{ "applied_run_id": "old" }'; $script:newer = '{ "applied_run_id": "newer" }'; $script:path = Join-Path $dir 'current.json' }
    It 'no file: none; a whole one alone: good' {
        (Read-StampRecord -StateDir $dir).state | Should -Be 'none'
        [System.IO.File]::WriteAllText($path, $old)
        $r = Read-StampRecord -StateDir $dir
        "$($r.state) $($r.record.applied_run_id)" | Should -Be 'good old'
    }
    It 'a kept file that was meant to replace what lies there is the newer one, whatever the clock says; Move puts it in place and leaves nothing beside it' {
        [System.IO.File]::WriteAllText($path, $old)
        $k = Set-Kept -Dir $dir -Text $newer -Base $old
        (Get-Item -LiteralPath $k).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-3)
        $r = Read-StampRecord -StateDir $dir
        "$($r.state) $($r.record.applied_run_id)" | Should -Be 'newer newer'
        [System.IO.File]::ReadAllText($path) | Should -Be $old -Because 'reading changes nothing'
        Move-NewerRecord -StateDir $dir | Should -BeTrue
        [System.IO.File]::ReadAllText($path) | Should -Be $newer
        @(Get-ChildItem -LiteralPath $dir).Count | Should -Be 1
        Move-NewerRecord -StateDir $dir | Should -BeFalse
    }
    It 'another run wrote since: unclear, with the record in its place; so are two kept files that differ, and a kept file with no record' {
        [System.IO.File]::WriteAllText($path, '{ "applied_run_id": "b" }')
        $null = Set-Kept -Dir $dir -Text $newer -Base $old
        $r = Read-StampRecord -StateDir $dir
        "$($r.state) $($r.record.applied_run_id)" | Should -Be 'unclear b'
        Move-NewerRecord -StateDir $dir | Should -BeFalse
        [System.IO.File]::WriteAllText($path, $old)
        $null = Set-Kept -Dir $dir -Text '{ "applied_run_id": "c" }' -Base $old -Run 222
        (Read-StampRecord -StateDir $dir).state | Should -Be 'unclear'
        Remove-Item -LiteralPath $path
        $r = Read-StampRecord -StateDir $dir
        $r.state | Should -Be 'unclear'; $r.record | Should -BeNullOrEmpty
    }
    It 'the same text twice is one record; what is in its place already is nothing beside it' {
        [System.IO.File]::WriteAllText($path, $old)
        $null = Set-Kept -Dir $dir -Text $newer -Base $old
        $null = Set-Kept -Dir $dir -Text $newer -Base $old -Run 222
        (Read-StampRecord -StateDir $dir).state | Should -Be 'newer'
        [System.IO.File]::WriteAllText($path, $newer)
        (Read-StampRecord -StateDir $dir).state | Should -Be 'good'
    }
    It 'a run that was killed before the last step leaves a whole .tmp: it is the newer one; half of one is nothing' {
        [System.IO.File]::WriteAllText($path, $old)
        $t = Set-Kept -Dir $dir -Text $newer -Base $old -Ending '.0a1b2c3d.tmp'
        (Read-StampRecord -StateDir $dir).state | Should -Be 'newer'
        [System.IO.File]::WriteAllText($t, '{ "applied_r')
        (Read-StampRecord -StateDir $dir).state | Should -Be 'good'
    }
    It 'a damaged record is never "nothing"' {
        foreach ($k in $Damaged.Keys) { [System.IO.File]::WriteAllBytes($path, $Damaged[$k]); $r = Read-StampRecord -StateDir $dir; $r.state | Should -Be 'damaged' -Because $k; $r.record | Should -BeNullOrEmpty }
    }
    It 'a record that another program holds is held, not damaged, and nothing is said about it; twin: let go, it is good' {
        [System.IO.File]::WriteAllText($path, $old)
        $hold = [System.IO.File]::Open($path, 'Open', 'Read', 'None')
        try { $r = Read-StampRecord -StateDir $dir -Waits @(1, 1) } finally { $hold.Dispose() }
        $r.state | Should -Be 'held'; $r.record | Should -BeNullOrEmpty
        (Read-StampRecord -StateDir $dir).state | Should -Be 'good'
    }
    It 'reading waits about five seconds for a program that lets go' {
        $all = @(foreach ($w in @((Get-StampData 'files').read_waits)) { @([int] $w.ms) * [int] $w.tries })
        ($all | Measure-Object -Sum).Sum | Should -BeGreaterThan 3000
        ($all | Measure-Object -Sum).Sum | Should -BeLessThan 10000
    }
    It 'a damaged record names the whole ones beside it, and not a half one' {
        [System.IO.File]::WriteAllBytes($path, $Damaged.zeros)
        $k = Set-Kept -Dir $dir -Text $newer -Base $old
        $null = Set-Kept -Dir $dir -Text '{ "applied_r' -Base $old -Run 222
        $r = Read-StampRecord -StateDir $dir
        $r.state | Should -Be 'damaged'
        @($r.whole) | Should -Be @($k)
    }
    It 'the run lock is given only while the record is the one this run read; twin: nobody wrote, or this verb read none' {
        [System.IO.File]::WriteAllText($path, $old)
        (Lock-StateAccount -Account 'none' -StateDir $dir).Dispose()
        $null = Read-StampRecord -StateDir $dir
        (Lock-StateAccount -Account 'none' -StateDir $dir).Dispose()
        [System.IO.File]::WriteAllText($path, $newer)
        ({ Lock-StateAccount -Account 'none' -StateDir $dir } | Should -Throw -PassThru).Exception.Reason | Should -Be 'record-changed'
        $null = Read-StampRecord -StateDir $dir
        (Lock-StateAccount -Account 'none' -StateDir $dir).Dispose()   # and the refusal has let go of the lock
        Remove-Item -LiteralPath $path
        ({ Lock-StateAccount -Account 'none' -StateDir $dir } | Should -Throw -PassThru).Exception.Reason | Should -Be 'record-changed' -Because 'an undo ended in between'
    }
    It 'a kept file names the record this run last read, not the one that lies there when the write fails' {
        [System.IO.File]::WriteAllText($path, $old)
        $null = Read-StampRecord -StateDir $dir
        # another run writes, then this one can't: a folder with something in it lies in the way
        Remove-Item -LiteralPath $path; $null = New-Item -ItemType Directory -Path $path; Set-Content -LiteralPath (Join-Path $path 'x') -Value 'x'
        { Write-WholeFile -Path $path -Text $newer -Waits @(1) } | Should -Throw
        Remove-Item -LiteralPath $path -Recurse; [System.IO.File]::WriteAllText($path, '{ "applied_run_id": "b" }')
        (Read-StampRecord -StateDir $dir).state | Should -Be 'unclear'
        [System.IO.File]::WriteAllText($path, $old)
        (Read-StampRecord -StateDir $dir).state | Should -Be 'newer' -Because 'twin: nobody wrote in between'
    }
}

Describe 'the verbs, from end to end' {
    It 'a damaged record: plan, apply and enforce refuse by name and change nothing; status goes on; undo removes everything, and nothing is left' {
        $w = New-BuiltWorld
        foreach ($k in $Damaged.Keys) {
            [System.IO.File]::WriteAllBytes((Get-RecordPath $w), $Damaged[$k])
            $before = @((Read-FakeState).calls | Where-Object { $_ -match '^(PATCH|POST|DELETE|terraform) ' }).Count
            foreach ($verb in 'plan', 'apply', 'enforce') {
                $r = Invoke-Stamp -Verb $verb -Values $w.values -Typed @($Typed.apply)
                $r.exit | Should -Be 2 -Because "$k $verb $($r.output)"
                (Get-LatestReadback $w).refusal | Should -Be 'record-damaged' -Because "$k $verb"
            }
            @((Read-FakeState).calls | Where-Object { $_ -match '^(PATCH|POST|DELETE|terraform) ' }).Count | Should -Be $before
        }
        $s = Invoke-Stamp -Verb status -Values $w.values
        $s.exit | Should -Be 0 -Because $s.output
        $s.output | Should -Match 'can''t be read\. Going on without it'
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed @([string] $Phrases.undo)
        $u.exit | Should -Be 0 -Because $u.output
        Test-Path -LiteralPath (Get-RecordPath $w) | Should -BeFalse
        (Invoke-Stamp -Verb verify-clean -Values $w.values).exit | Should -Be 0
    }
    It 'a held record: plan, apply and undo ask to try again and change nothing, status goes on; let go, undo works from it' {
        $w = New-BuiltWorld
        $before = @((Read-FakeState).calls | Where-Object { $_ -match '^(PATCH|POST|DELETE|terraform) ' }).Count
        $hold = [System.IO.File]::Open((Get-RecordPath $w), 'Open', 'Read', 'None')
        try {
            foreach ($verb in 'plan', 'apply', 'undo') {
                $r = Invoke-Stamp -Verb $verb -Values $w.values -Typed @([string] $Phrases[$(if ($verb -ceq 'undo') { 'undo' } else { 'apply' })])
                $r.exit | Should -Be 2 -Because "$verb $($r.output)"
                (Get-LatestReadback $w).refusal | Should -Be 'record-held' -Because $verb
            }
            (Invoke-Stamp -Verb status -Values $w.values).exit | Should -Be 0
        } finally { $hold.Dispose() }
        @((Read-FakeState).calls | Where-Object { $_ -match '^(PATCH|POST|DELETE|terraform) ' }).Count | Should -Be $before
        (Invoke-Stamp -Verb undo -Values $w.values -Typed @([string] $Phrases.undo)).exit | Should -Be 0
    }
    It 'a damaged record with a whole one beside it: the refusal names that file' {
        $w = New-BuiltWorld; $whole = [System.IO.File]::ReadAllText((Get-RecordPath $w))
        [System.IO.File]::WriteAllBytes((Get-RecordPath $w), $Damaged.zeros)
        $k = Set-Kept -Dir $w.state -Text $whole -Base 'something else'
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        ($r.output -replace '\s+', '') | Should -Match ([regex]::Escape((Split-Path -Leaf $k)))
        $r.output | Should -Not -Match 'your backup has one'
    }
    It 'a newer record beside it is put in place by the next verb, which says so and works from it' {
        $w = New-BuiltWorld; $p = Get-RecordPath $w
        $whole = [System.IO.File]::ReadAllText($p)
        $r = $whole | ConvertFrom-Json -AsHashtable; $r.state = 'applying'
        $old = $r | ConvertTo-Json -Depth 8
        [System.IO.File]::WriteAllText($p, $old)
        $null = Set-Kept -Dir $w.state -Text $whole -Base $old
        $s = Invoke-Stamp -Verb status -Values $w.values
        $s.exit | Should -Be 0 -Because $s.output
        $s.output | Should -Match 'an earlier run could not put its record in place\. It is there now'
        [System.IO.File]::ReadAllText($p) | Should -Be $whole
        @(Get-KeptRecordFiles -Path $p).Count | Should -Be 0
    }
    It 'unclear: apply and enforce refuse, plan says it; undo works, and afterwards nothing speaks of a desktop that is gone' {
        $w = New-BuiltWorld
        $null = Set-Kept -Dir $w.state -Text '{ "applied_run_id": "another", "state": "applied" }' -Base 'something else'
        $pl = Invoke-Stamp -Verb plan -Values $w.values
        $pl.exit | Should -Be 0 -Because $pl.output
        $pl.output | Should -Match 'lies a record of another run'
        foreach ($verb in 'apply', 'enforce') {
            $r = Invoke-Stamp -Verb $verb -Values $w.values -Typed @($Typed.apply)
            $r.exit | Should -Be 2
            (Get-LatestReadback $w).refusal | Should -Be 'record-unclear' -Because $verb
        }
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed @([string] $Phrases.undo)
        $u.exit | Should -Be 0 -Because $u.output
        @(Get-ChildItem -LiteralPath $w.state -Filter 'current.json*').Count | Should -Be 0
        (Read-StampRecord -StateDir $w.state).state | Should -Be 'none' -Because 'read afresh, as the next start does'
        (Invoke-Stamp -Verb undo -Values $w.values).output | Should -Match 'nothing is stamped \(no current record at '
    }
    It 'the verbs named in data are verbs of the stamp, and undo is never refused' {
        $rules = (Get-StampData 'files').record
        $line = [regex]::Match((Get-Content -LiteralPath $StampScript -Raw), '(?m)^\$Verbs = @\((?<v>[^)]+)\)')
        $verbs = @([regex]::Matches($line.Groups['v'].Value, "'([a-z-]+)'") | ForEach-Object { $_.Groups[1].Value })
        $verbs.Count | Should -BeGreaterThan 10
        foreach ($v in @($rules.without) + @($rules.go_on_without) + @($rules.refuse_unclear)) { $verbs | Should -Contain $v }
        @($rules.go_on_without) | Should -Contain 'undo'
        @($rules.refuse_unclear) | Should -Not -Contain 'undo'
    }
    It 'an address record of an earlier run that can''t be read stops nothing and is named' {
        $w = New-BuiltWorld
        $bad = Join-Path $w.state 'firewall' 'broken.json'; [System.IO.File]::WriteAllBytes($bad, $Damaged.zeros)
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed @([string] $Phrases.undo)
        $u.exit | Should -Be 0 -Because $u.output
        $u.output | Should -Match 'the record of an earlier run can''t be read'
        Test-Path -LiteralPath $bad | Should -BeTrue
    }
}

Describe 'the page' {
    BeforeAll { . (Join-Path $RepoRoot 'lib' 'ui' 'Server.ps1') }
    It '<name>: <want>, and built is <built>' -ForEach @(
        @{ name = 'no record'; text = $null; want = 'sign_in_first'; built = $false }, @{ name = 'an empty record'; text = ''; want = 'record_unread'; built = $true }, @{ name = 'a whole record'; text = '{ "state": "applied" }'; want = 'built'; built = $true }) {
        $dir = New-StateDir; $values = Join-Path $dir 'values.json'; $state = Join-Path $dir 'state'; $null = New-Item -ItemType Directory -Path (Join-Path $state 'ui') -Force
        @{ state_dir = $state } | ConvertTo-Json | Set-Content -LiteralPath $values
        if ($null -ne $text) { [System.IO.File]::WriteAllText((Join-Path $state 'current.json'), $text) }
        $s = Get-UiState -Session (New-UiSession -ValuesPath $values)
        $s.state | Should -Be $want
        $s.built | Should -Be $built
    }
    It 'while another program holds the record the page goes on with the last one it read' {
        $dir = New-StateDir; $values = Join-Path $dir 'values.json'; $state = Join-Path $dir 'state'; $null = New-Item -ItemType Directory -Path (Join-Path $state 'ui') -Force
        @{ state_dir = $state } | ConvertTo-Json | Set-Content -LiteralPath $values
        $f = Join-Path $state 'current.json'; [System.IO.File]::WriteAllText($f, '{ "state": "applied" }')
        $session = New-UiSession -ValuesPath $values
        (Get-UiState -Session $session).state | Should -Be 'built'
        $hold = [System.IO.File]::Open($f, 'Open', 'Read', 'None')
        try { (Get-UiState -Session $session).state | Should -Be 'built'; (Get-UiState -Session (New-UiSession -ValuesPath $values)).state | Should -Be 'record_unread' -Because 'twin: one that never read it can''t know' } finally { $hold.Dispose() }
    }
}
