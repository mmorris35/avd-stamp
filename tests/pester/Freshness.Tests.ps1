# The settings review (lib/Freshness.ps1): what it covers, the fingerprint, the shipped record against the data in both
# directions, the gate in plan, apply, enforce and bootstrap, and a person's own entry.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Rules = Get-ReviewRules
    $script:Record = Read-JsonFile (Join-Path $RepoRoot 'data' 'settings-review.json')
    $script:Day = ConvertTo-ReviewDay $Record.day
    function New-DataCopy {
        # The data folder in a place of its own, with one text changed in one file.
        param([string] $File, [string] $Old, [string] $New)
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory -Path $root
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'data') -Destination $root -Recurse
        if ($File) {
            $path = Join-Path $root 'data' "$File.json"; $text = [System.IO.File]::ReadAllText($path)
            $at = $text.IndexOf($Old, [System.StringComparison]::Ordinal); $at | Should -BeGreaterOrEqual 0 -Because $Old
            [System.IO.File]::WriteAllText($path, $text.Substring(0, $at) + $New + $text.Substring($at + $Old.Length))
        }
        return $root
    }
    function New-StampCopy {
        # A whole stamp with one text changed, for runs from end to end.
        param([string] $File, [string] $Old, [string] $New)
        $root = New-DataCopy -File $File -Old $Old -New $New
        foreach ($n in 'lib', 'signers', 'modules', 'tests', 'stamp.ps1', 'readback.schema.json', 'main.tf', 'variables.tf') { Copy-Item -LiteralPath (Join-Path $RepoRoot $n) -Destination $root -Recurse }
        return $root
    }
    function Invoke-StampAt { param([string] $Root, [string] $Verb, $World, [string[]] $Typed = @(), [string[]] $More = @()) $saved = $script:StampScript; $fakes = $env:STAMP_FAKE_CLIENTS; try { $script:StampScript = Join-Path $Root 'stamp.ps1'; $env:STAMP_FAKE_CLIENTS = Join-Path $Root 'tests' 'pester' 'fakes' 'Clients.ps1'; Invoke-Stamp -Verb $Verb -Values $World.values -Typed $Typed -ExtraArgs $More } finally { $script:StampScript = $saved; $env:STAMP_FAKE_CLIENTS = $fakes } }
    function Set-OwnReview { param($World, [object[]] $Entries) @{ entries = $Entries } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path (Split-Path -Parent $World.values) ([string] $Rules.own_record)) }
}

Describe 'what the review covers' {
    It 'every file in data/ is covered, or is on the list of files that hold no setting with its reason; twin: one in neither fails' {
        $files = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'data') -Filter '*.json' | ForEach-Object BaseName | Sort-Object)
        $known = @(@($Rules.covered) + @($Rules.no_setting.Keys) | Sort-Object)
        $known | Should -Be $files
        @($known | Select-Object -Unique).Count | Should -Be $known.Count
        foreach ($k in $Rules.no_setting.Keys) { ([string] $Rules.no_setting[$k]).Length | Should -BeGreaterThan 10 }
    }
    It 'the shipped review fits the data: every fingerprint, every setting under one entry, every entry with as many settings as it says' {
        $prints = Get-SettingsFingerprints
        @($Record.files.Keys | Sort-Object) | Should -Be @($prints.Keys | Sort-Object)
        foreach ($name in $prints.Keys) { $Record.files[$name] | Should -Be $prints[$name] -Because "data/$name.json was changed without a new review (or the review names another version of it)" }
        $settings = @(foreach ($name in $Rules.covered) { (Get-CoveredSettings -Name $name).settings.Keys })
        $settings.Count | Should -BeGreaterThan 500
        @(Get-ReviewEntryProblems -Record $Record -Settings $settings) | Should -BeNullOrEmpty
        foreach ($n in @($Record.recommended_not_done)) { $n.what | Should -Not -BeNullOrEmpty; $n.learn | Should -Match '^https://learn\.microsoft\.com/' }
    }
    It 'twins: a new value, a value that is gone, an entry that holds nothing and a security entry without a page are all found' {
        $rec = @{ entries = @(@{ path = 'a.b'; settings = 2; kind = 'working'; why = 'x' }, @{ path = 'a.b.c'; settings = 1; kind = 'security'; learn = 'https://x'; found = 'y' }) }
        @(Get-ReviewEntryProblems -Record $rec -Settings @('a.b.x', 'a.b[0]', 'a.b.c')) | Should -BeNullOrEmpty
        @(Get-ReviewEntryProblems -Record $rec -Settings @('a.b.x', 'a.b[0]', 'a.b.c', 'a.b.new')) | Should -Match 'holds 3 setting\(s\), the entry says 2'
        @(Get-ReviewEntryProblems -Record $rec -Settings @('a.b.x', 'a.b.c')) | Should -Match 'holds 1 setting'
        @(Get-ReviewEntryProblems -Record $rec -Settings @('a.b.x', 'a.b[0]', 'a.b.c', 'a.bc')) | Should -Match 'a\.bc: no entry names it'
        $rec.entries[1].learn = ''
        @(Get-ReviewEntryProblems -Record $rec -Settings @('a.b.x', 'a.b[0]', 'a.b.c')) | Should -Match 'needs its page'
    }
    It 'what the fingerprint leaves out: no left-out name is read by the code, and a left-out path holds texts only and exists' {
        $code = @(Get-ChildItem -Path (Join-Path $RepoRoot 'lib'), (Join-Path $RepoRoot 'signers'), (Join-Path $RepoRoot 'modules'), (Join-Path $RepoRoot 'rehearsal') -Recurse -Include '*.ps1', '*.tf' -File) + @('stamp.ps1', 'cycle.ps1', 'main.tf' | ForEach-Object { Get-Item -LiteralPath (Join-Path $RepoRoot $_) })
        $code = @($code | Where-Object { $_.Name -cne 'Freshness.ps1' })   # it reads the review's own pages, not the settings'
        # Comment lines out; the check that every permission names its page reads learn and does nothing else with it.
        $lines = @(foreach ($f in $code) { Get-Content -LiteralPath $f.FullName | Where-Object { $_ -notmatch '^\s*#' -and $_ -notmatch 'Test-IdentityCitation' } })
        foreach ($name in @($Rules.left_out_names)) { @($lines | Where-Object { $_ -match "(?<![#A-Za-z])[\w\])]\.$name\b(?!\.ps1)|\['$name'\]" -and $_ -notmatch "#.*\.$name\b" }) | Should -BeNullOrEmpty -Because "$name is left out of the fingerprint" }
        $met = @(foreach ($c in $Rules.covered) { (Get-CoveredSettings -Name $c).used })
        @($met | Sort-Object) | Should -Be @($Rules.left_out_paths.Keys | Sort-Object)
        $texts = { param($Value) if ($Value -is [System.Collections.IDictionary]) { foreach ($v in $Value.Values) { & $texts $v } } elseif ($Value -is [array]) { foreach ($v in $Value) { & $texts $v } } elseif ($Value -isnot [string]) { $false } }
        foreach ($path in $Rules.left_out_paths.Keys) {
            $parts = $path -split '\.'; $node = Get-StampData $parts[0]
            foreach ($p in $parts[1..($parts.Count - 1)]) { $node = $node[$p] }
            @(& $texts $node) | Should -BeNullOrEmpty -Because "$path may hold words only"
        }
    }
}

Describe 'the fingerprint' {
    It 'one fixed input has one fixed fingerprint, on every system' {
        $root = Join-Path $TestDrive 'fixed'; $null = New-Item -ItemType Directory -Path (Join-Path $root 'data')
        [System.IO.File]::WriteAllText((Join-Path $root 'data' 'x.json'), "{`r`n `"b`": [1, 2.50, `"$([char] 0xE9)<`"], `"comment`": `"out`", `"a`": { `"learn`": { `"k`": true }, `"Z`": null, `"z`": [ {`"n`": 1} ] } }")
        $s = Get-CoveredSettings -Name 'x' -Root $root
        @($s.settings.Keys) | Should -Be @('x.a.Z', 'x.a.learn.k', 'x.a.z[0].n', 'x.b')
        $s.settings['x.b'] | Should -BeExactly ('[1,2.50,"#u00E9#u003C",]'.Replace('#', [string] [char] 92))   # every special character as its number
        $s.fingerprint | Should -BeExactly '6867c9014cbe7f7f7e233939a5e8e8d4c5c0ff06f40fffe7b04ff8502d72588b'
    }
    It '<file>: a changed value is another fingerprint; twin: a changed note is not' -ForEach @(
        @{ file = 'ca-templates'; old = '"hours": 12'; new = '"hours": 13' }
        @{ file = 'auth-strength'; old = '"fido2",'; new = '' }
        @{ file = 'intune'; old = '"default": 14'; new = '"default": 8' }
        @{ file = 'avd'; old = '"secure_boot": true'; new = '"secure_boot": false' }
        @{ file = 'singletons'; old = '"documented_default": true'; new = '"documented_default": false' }
        @{ file = 'identity-permissions'; old = '"scope": "resource-group"'; new = '"scope": "subscription"' }
        @{ file = 'bootstrap'; old = '"TLS1_2"'; new = '"TLS1_0"' }
        @{ file = 'state-firewall'; old = '"Disabled"'; new = '"Enabled"' }
        @{ file = 'breakglass'; old = '"password_length": 48'; new = '"password_length": 8' }
        @{ file = 'signers'; old = '"NonExportable"'; new = '"Exportable"' }
        @{ file = 'profiles'; old = '"long-lived"'; new = '"temporary"' }
    ) {
        $was = (Get-CoveredSettings -Name $file).fingerprint
        (Get-CoveredSettings -Name $file -Root (New-DataCopy -File $file -Old $old -New $new)).fingerprint | Should -Not -Be $was
        (Get-CoveredSettings -Name $file -Root (New-DataCopy -File $file -Old '"comment": "' -New '"comment": "Another note. ')).fingerprint | Should -Be $was
        $status = Get-SettingsReviewStatus -Now $Day -Root (New-DataCopy -File $file -Old $old -New $new)
        $status.state | Should -Be 'changed'
        $status.changed | Should -Be @($file)
    }
    It 'an object under a note''s name counts, and a covered file without a setting refuses' {
        $root = Join-Path $TestDrive 'empty'; $null = New-Item -ItemType Directory -Path (Join-Path $root 'data')
        [System.IO.File]::WriteAllText((Join-Path $root 'data' 'x.json'), '{ "comment": "only words" }')
        ({ Get-CoveredSettings -Name 'x' -Root $root } | Should -Throw -PassThru).Exception.Reason | Should -Be 'settings-file-empty'
        [System.IO.File]::WriteAllText((Join-Path $root 'data' 'x.json'), '{ "comment": { "a": 1 } }')
        (Get-CoveredSettings -Name 'x' -Root $root).settings.Count | Should -Be 1
        [System.IO.File]::WriteAllText((Join-Path $root 'data' 'x.json'), '{ "Z": 1, "z": 2 }')
        (Get-CoveredSettings -Name 'x' -Root $root).settings.Count | Should -Be 2 -Because 'upper and lower case are two names'
    }
}

Describe 'the oldest Windows version that is let through' {
    It 'is the security update of the month before the review: each review raises it' {
        $u = (Get-StampData 'intune').updates
        $released = ConvertTo-ReviewDay $u.os_minimum_released
        $released.DayOfWeek | Should -Be 'Tuesday'
        $released.Day | Should -BeGreaterThan 7; $released.Day | Should -BeLessThan 15 -Because 'the second Tuesday'
        $before = $Day.AddMonths(-1)
        "$($released.Year)-$($released.Month)" | Should -Be "$($before.Year)-$($before.Month)"
        [string] $u.os_minimum_version | Should -Match '^10\.0\.\d{5}\.\d{1,5}$'
    }
}

Describe 'how old it is' {
    It '<days> day(s) after the review it is <state>' -ForEach @(@{ days = 0; state = 'good' }, @{ days = 30; state = 'good' }, @{ days = 31; state = 'old' }, @{ days = -1; state = 'good' }, @{ days = -3; state = 'future' }) {
        (Get-SettingsReviewStatus -Now $Day.AddDays($days)).state | Should -Be $state
    }
    It 'a review that is gone, or has no day, is missing' {
        $root = New-DataCopy; Remove-Item -LiteralPath (Join-Path $root 'data' 'settings-review.json')
        (Get-SettingsReviewStatus -Now $Day -Root $root).state | Should -Be 'missing'
        (Get-SettingsReviewStatus -Now $Day -Root (New-DataCopy -File 'settings-review' -Old '"day": "' -New '"day": "about ')).state | Should -Be 'missing'
    }
}

Describe 'CI asks how old it is (ci/settings_review.ps1)' {
    BeforeAll {
        function Invoke-ReviewAge { param([string] $For, [datetime] $Now, [string] $Root = $RepoRoot) $out = & (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $RepoRoot 'ci' 'settings_review.ps1') -For $For -Now $Now.ToString('o') -Root $Root 2>&1 | Out-String; return @{ code = $LASTEXITCODE; out = $out } }
    }
    It '<for>, <days> day(s) after the review: exit <code>' -ForEach @(
        @{ for = 'watch'; days = 19; code = 0 }, @{ for = 'watch'; days = 20; code = 1 },
        @{ for = 'release'; days = 20; code = 0 }, @{ for = 'release'; days = 30; code = 0 }, @{ for = 'release'; days = 31; code = 1 }) {
        $r = Invoke-ReviewAge -For $for -Now $Day.AddDays($days)
        $r.code | Should -Be $code -Because $r.out
        $r.out | Should -Match "$days day\(s\) ago"
    }
    It 'a changed setting, a review that is gone and one dated ahead fail for both' {
        $changed = New-DataCopy -File 'avd' -Old '"size": "Standard_D4as_v5"' -New '"size": "Standard_D8as_v5"'
        $gone = New-DataCopy; Remove-Item -LiteralPath (Join-Path $gone 'data' 'settings-review.json')
        foreach ($for in 'watch', 'release') {
            (Invoke-ReviewAge -For $for -Now $Day -Root $changed).out | Should -Match 'FAIL .*data/avd\.json'
            (Invoke-ReviewAge -For $for -Now $Day -Root $changed).code | Should -Be 1
            (Invoke-ReviewAge -For $for -Now $Day -Root $gone).code | Should -Be 1
            (Invoke-ReviewAge -For $for -Now $Day.AddDays(-3)).code | Should -Be 1
        }
    }
    It 'the days are counted in UTC, whatever zone the PC is in (a time with an offset, late in the evening)' {
        $late = [datetimeoffset]::new($Day.AddDays(20).AddHours(3), [timespan]::Zero).ToOffset([timespan]::FromHours(-8))   # still the 19th day on the west coast
        $out = & (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $RepoRoot 'ci' 'settings_review.ps1') -For watch -Now $late.ToString('o') 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 1 -Because $out
        $out | Should -Match '20 day\(s\) ago'
    }
    It 'the daily job goes red before a build asks, with time for a new review' {
        [int] $Rules.watch_days | Should -BeLessOrEqual ([int] $Rules.max_age_days - 10)
    }
}

Describe 'the row on the status card' {
    It '<days> day(s) after the review: <value>' -ForEach @(@{ days = 0; value = 'review-good' }, @{ days = 22; value = 'review-good' }, @{ days = 23; value = 'review-ends-soon' }, @{ days = 30; value = 'review-ends-soon' }, @{ days = 31; value = 'review-old' }) {
        $w = New-TestWorld; Edit-FakeState { param($s) $s.review_age_days = $days }
        $row = Get-SettingsReviewRow -Clients (New-FakeClients) -V @{ values_path = $w.values } -ReadUtc ([datetime]::UtcNow)
        $row.value | Should -Be $value
        $row.text | Should -Match ([regex]::Escape([string] $Record.day))
        (Get-StampData 'ui').desktop.value_tones[$value] | Should -Not -BeNullOrEmpty
    }
}

Describe 'the gate, from end to end' {
    BeforeEach { $script:w = New-TestWorld }
    It 'nothing changed and in time: no word about it, and the run''s record holds the day; twin: 31 days asks for the words with the day' {
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $p.output | Should -Not -Match 'last checked'
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $a.exit | Should -Be 0 -Because $a.output
        $review = (Get-Content -LiteralPath (Join-Path $w.state 'current.json') -Raw | ConvertFrom-Json -AsHashtable).settings_review
        "$($review.day) $($review.accepted_old)" | Should -Be "$($Record.day) False"
        Edit-FakeState { param($s) $s.review_age_days = 31 }
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because 'a plan changes nothing'
        ($p.output -replace '\s+', ' ') | Should -Match "last checked on $($Record.day)\. Update Stamp"
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @('build it anyway', $Typed.apply)).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-phrase-mismatch'
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed @("build with settings last checked on $($Record.day)", $Typed.apply)
        $a.exit | Should -Be 0 -Because $a.output
        (Get-Content -LiteralPath (Join-Path $w.state 'current.json') -Raw | ConvertFrom-Json -AsHashtable).settings_review.accepted_old | Should -BeTrue
    }
    It 'a changed setting: plan says it, apply, enforce and bootstrap refuse by name and say how to go on; with an own entry apply goes on and says whose review it is' {
        $copy = New-StampCopy -File 'avd' -Old '"retention_days": 30' -New '"retention_days": 31'
        $p = Invoke-StampAt -Root $copy -Verb plan -World $w
        $p.exit | Should -Be 0 -Because $p.output
        ($p.output -replace '\s+', ' ') | Should -Match 'nobody has reviewed them: data/avd\.json'
        foreach ($verb in 'apply', 'enforce', 'bootstrap') {
            $r = Invoke-StampAt -Root $copy -Verb $verb -World $w -Typed @($Typed.apply)
            $r.exit | Should -Be 2 -Because "$verb $($r.output)"
            (Get-LatestReadback $w).refusal | Should -Be 'settings-review-changed' -Because $verb
        }
        $print = [string] (Get-CoveredSettings -Name 'avd' -Root $copy).fingerprint
        ($r.output -replace '\s+', '') | Should -Match "avd$print"
        Test-Path -LiteralPath (Join-Path $w.state 'current.json') | Should -BeFalse
        foreach ($bad in @(@{ file = 'avd'; fingerprint = ('0' * 64); day = [string] $Record.day; checked = 'x' }, @{ file = 'avd'; fingerprint = $print; day = [string] $Record.day; checked = ' ' }, @{ file = 'intune'; fingerprint = $print; day = [string] $Record.day; checked = 'x' })) {
            Set-OwnReview $w @($bad)
            (Invoke-StampAt -Root $copy -Verb apply -World $w -Typed @($Typed.apply)).exit | Should -Be 2
        }
        Set-OwnReview $w @(@{ file = 'avd'; fingerprint = $print; day = [string] $Record.day; checked = 'a day more of logs is fine for me' })
        $a = Invoke-StampAt -Root $copy -Verb apply -World $w -Typed @($Typed.apply)
        $a.exit | Should -Be 0 -Because $a.output
        ($a.output -replace '\s+', ' ') | Should -Match 'data/avd\.json: reviewed by you, not by the makers of Stamp'
    }
    It 'breakglass -Create refuses on a changed setting before it makes anybody; twin: without -Create it reads and goes on' {
        $copy = New-StampCopy -File 'breakglass' -Old '"password_length": 48' -New '"password_length": 16'
        $before = @((Read-FakeState).calls).Count
        $r = Invoke-StampAt -Root $copy -Verb breakglass -World $w -More @('-Create')
        $r.exit | Should -Be 2 -Because $r.output
        (Get-LatestReadback $w).refusal | Should -Be 'settings-review-changed'
        @((Read-FakeState).calls).Count | Should -Be $before -Because 'nothing was asked of the tenant yet'
        $r = Invoke-StampAt -Root $copy -Verb breakglass -World $w
        ($r.output -replace '\s+', ' ') | Should -Not -Match 'nobody has reviewed'
        (Get-LatestReadback $w).refusal | Should -Not -Be 'settings-review-changed'
    }
    It 'an own entry that does not count is named with what is missing; an own file that is no JSON stops plan before anything is planned' {
        Set-OwnReview $w @(@{ file = 'avd'; fingerprint = ('0' * 64); day = 'yesterday'; checked = 'x' })
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        ($p.output -replace '\s+', ' ') | Should -Match 'your entry for avd does not count: look at its day'
        Set-Content -LiteralPath (Join-Path (Split-Path -Parent $w.values) ([string] $Rules.own_record)) -Value '{ "entries": ['
        $before = @((Read-FakeState).calls | Where-Object { $_ -like 'plan:*' }).Count
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'file-invalid'
        @((Read-FakeState).calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be $before
    }
    It 'settings that changed after the plan refuse, also when they are reviewed; twin: a new plan goes on' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $copy = New-StampCopy -File 'avd' -Old '"retention_days": 30' -New '"retention_days": 31'
        Set-OwnReview $w @(@{ file = 'avd'; fingerprint = [string] (Get-CoveredSettings -Name 'avd' -Root $copy).fingerprint; day = [string] $Record.day; checked = 'fine' })
        (Invoke-StampAt -Root $copy -Verb apply -World $w -Typed @($Typed.apply)).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'settings-changed-since-plan'
        (Invoke-StampAt -Root $copy -Verb plan -World $w).exit | Should -Be 0
        (Invoke-StampAt -Root $copy -Verb apply -World $w -Typed @($Typed.apply)).exit | Should -Be 0
        # and back again: the plan was made with the other settings
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'settings-changed-since-plan'
    }
    It 'an old values file that still names its private record goes on, and is told once that it is not read' {
        Set-TestValues $w @{ freshness_record = (Join-Path $w.root 'absent.json') }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $a.exit | Should -Be 0 -Because $a.output
        @([regex]::Matches(($a.output -replace '\s+', ' '), 'names a freshness_record')).Count | Should -Be 1
    }
}
