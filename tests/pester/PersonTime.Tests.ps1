# The one way a stored time becomes the time a person sees (lib/Common.ps1 Format-PersonTime). Kind: unit. Zones and "now" are
# given, so the answers don't depend on the PC that runs this.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:West = [System.TimeZoneInfo]::CreateCustomTimeZone('west', [timespan]::FromHours(-8), 'west', 'west')
    $script:East = [System.TimeZoneInfo]::CreateCustomTimeZone('east', [timespan]::FromHours(9), 'east', 'east')
    $script:Us = [cultureinfo]::GetCultureInfo('en-US')
    $script:De = [cultureinfo]::GetCultureInfo('de-DE')
    function Get-Utc { param([string] $Text) [datetime]::Parse($Text, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind) }
}

Describe 'Format-PersonTime' {
    It '<now> <zone> <culture>: <want>' -ForEach @(
        @{ now = '2026-12-24T21:00:00Z'; zone = 'West'; culture = 'Us'; want = '12:12:03 PM' }
        @{ now = '2026-12-24T21:00:00Z'; zone = 'West'; culture = 'De'; want = '12:12:03' }
        @{ now = '2026-12-24T21:00:00Z'; zone = 'East'; culture = 'De'; want = '05:12:03' }
        @{ now = '2026-12-25T07:59:00Z'; zone = 'West'; culture = 'Us'; want = '12:12:03 PM' }
        @{ now = '2026-12-25T08:01:00Z'; zone = 'West'; culture = 'Us'; want = 'Thu Dec 24, 12:12:03 PM' }
        @{ now = '2026-12-24T14:00:00Z'; zone = 'East'; culture = 'De'; want = 'Fri Dec 25, 05:12:03' }
        @{ now = '2027-01-01T08:01:00Z'; zone = 'West'; culture = 'Us'; want = 'Thu Dec 24 2026, 12:12:03 PM' }
    ) {
        Format-PersonTime -Time (Get-Utc '2026-12-24T20:12:03Z') -Now (Get-Utc $now) -Zone (Get-Variable $zone -ValueOnly) -Culture (Get-Variable $culture -ValueOnly) | Should -BeExactly $want
    }
    It 'the space before AM and PM is a plain one: another kind does not survive a pipe' {
        $t = Format-PersonTime -Time (Get-Utc '2026-12-24T20:12:03Z') -Now (Get-Utc '2026-12-24T21:00:00Z') -Zone $West -Culture $Us -Day
        @($t.ToCharArray() | Where-Object { [int] $_ -gt 126 }).Count | Should -Be 0
        $t | Should -BeExactly 'Thu Dec 24, 12:12:03 PM'
    }
}

Describe 'the log: local for the person, UTC in what is kept' {
    It 'the line on the screen has this PC''s time, in front and inside; the line for the bundle keeps both in UTC' {
        Start-StampLogCapture
        $shown = [string] (Write-StampLog 'heartbeat before 2026-01-02T03:04:05.6780000Z, now none' 6>&1)
        $kept = @(Get-StampLogLines)[-1]
        $shown | Should -Not -Match '\dZ'
        $shown | Should -Match ([regex]::Escape("heartbeat before $(Format-PersonTime -Time (Get-Utc '2026-01-02T03:04:05.678Z')), now none"))
        $kept | Should -Match '^\[stamp \d\d:\d\d:\d\dZ\] heartbeat before 2026-01-02T03:04:05\.6780000Z, now none$'
    }
    It 'a time that can''t be stays as it is and ends nothing' {
        Convert-LineTimes -Line 'at 2026-02-30T10:00Z and 2026-01-01T99:00:00Z' | Should -BeExactly 'at 2026-02-30T10:00Z and 2026-01-01T99:00:00Z'
    }
    It 'no script of the page works out a time' {
        Get-Content -LiteralPath (Join-Path $RepoRoot 'ui' 'ui.js') -Raw | Should -Not -Match 'toLocale|new Date\(|Intl\.|getHours'
    }
}
