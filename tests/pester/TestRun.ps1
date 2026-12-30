# What makes a Pester run bad, in one place (Invoke-Tests.ps1 and its own test). A failed test is only one way: a file that
# can't be read (a syntax error) or a BeforeAll that fails runs no test at all, and then FailedCount stays 0.
Set-StrictMode -Version Latest

function Get-TestRunFaults {
    # The faults of a finished run as text lines; none is a good run. Callers wrap in @().
    # -NothingSkipped: a test that was skipped, came out inconclusive or was not run is a fault too (the installer's tests,
    # which a release is made from). -Skipped n: exactly n tests are skipped by design, and any other number is a fault,
    # as is an inconclusive one and one that was not run.
    param([Parameter(Mandatory)] $Result, [Parameter(Mandatory)][int] $Files, [switch] $NothingSkipped, [int] $Skipped = -1)
    if ([int] $Result.FailedCount -gt 0) { "$($Result.FailedCount) failed test(s)" }
    $not = [ordered]@{}
    foreach ($kind in 'Skipped', 'Inconclusive', 'NotRun') { $p = $Result.PSObject.Properties["${kind}Count"]; $not[$kind] = $(if ($null -ne $p) { [int] $p.Value } else { 0 }) }
    if ($NothingSkipped -and $not.Skipped -gt 0) { "$($not.Skipped) skipped test(s) where none may be" }
    if ($Skipped -ge 0 -and $not.Skipped -ne $Skipped) { "$($not.Skipped) skipped test(s), and exactly $Skipped are skipped by design here" }
    if ($NothingSkipped -or $Skipped -ge 0) {
        if ($not.Inconclusive -gt 0) { "$($not.Inconclusive) inconclusive test(s) where none may be" }
        if ($not.NotRun -gt 0) { "$($not.NotRun) test(s) not run where every one must be" }
    }
    foreach ($c in @($Result.FailedContainers | Where-Object { $null -ne $_ })) { "a test file did not run: $(Split-Path -Leaf ([string] $c.Item))" }
    foreach ($b in @($Result.FailedBlocks | Where-Object { $null -ne $_ })) { "a block did not run: $($b.ExpandedPath)" }
    if (@($Result.Containers).Count -ne $Files) { "$(@($Result.Containers).Count) of $Files test files were found by the run" }
    if ([string] $Result.Result -cne 'Passed') { "the run's own result is '$($Result.Result)'" }
}

function Save-TestModule {
    # One package from the PowerShell Gallery into a file. The gallery sometimes turns a machine away for a moment, so a failed
    # download is tried again after each of $Waits (seconds); then it fails with the gallery's own words. Only the download: the
    # caller compares the SHA-512 once, and a wrong one is never tried again. The file gets its name when it is whole.
    param([Parameter(Mandatory)][string] $Url, [Parameter(Mandatory)][string] $Path, [int[]] $Waits = @(5, 20, 60), [scriptblock] $Fetch = { param($From, $To) Invoke-WebRequest -Uri $From -OutFile $To -UseBasicParsing }, [scriptblock] $Sleeper = { param($Seconds) Start-Sleep -Seconds $Seconds })
    for ($try = 0; ; $try++) {
        try { & $Fetch $Url "$Path.part"; Move-Item -LiteralPath "$Path.part" -Destination $Path -Force; return }
        catch {
            if (Test-Path -LiteralPath "$Path.part") { Remove-Item -LiteralPath "$Path.part" -Force }
            if ($try -ge $Waits.Count) { throw }
            Write-Host "$(Split-Path -Leaf $Path): the download failed ($($_.Exception.Message)); again in $($Waits[$try]) seconds"
            & $Sleeper $Waits[$try]
        }
    }
}

function Get-TestPart {
    # The test files of part k of n ('2/3'): every file is in exactly one part, on every machine the same one. The longest
    # file goes first, each to the part that has the least to do. $Times is tests/pester/parts.json.
    param([Parameter(Mandatory)][string[]] $Files, [Parameter(Mandatory)][string] $Part, [Parameter(Mandatory)] $Times)
    if ($Part -notmatch '^([1-9])/([1-9])$' -or [int] $Matches[1] -gt [int] $Matches[2]) { throw "part '$Part' is not k/n, for example 2/3" }
    $k = [int] $Matches[1]; $n = [int] $Matches[2]
    $load = [double[]]::new($n); $load[0] = [double] $Times.first_part_minutes
    $rows = @(foreach ($f in $Files) {
            $name = (Split-Path -Leaf $f) -replace '\.Tests\.ps1$', ''
            [pscustomobject]@{ File = $f; Name = $name; Minutes = [double] $(if ($Times.minutes.ContainsKey($name)) { $Times.minutes[$name] } else { $Times.other_minutes }) }
        })
    foreach ($r in @($rows | Sort-Object -Property @{ Expression = 'Minutes'; Descending = $true }, @{ Expression = 'Name' } -Culture 'en-US')) {
        $least = 0
        for ($i = 1; $i -lt $n; $i++) { if ($load[$i] -lt $load[$least]) { $least = $i } }
        $load[$least] += $r.Minutes
        if ($least -eq $k - 1) { $r.File }
    }
}
