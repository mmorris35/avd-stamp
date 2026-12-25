# What makes a Pester run bad, in one place (Invoke-Tests.ps1 and its own test). A failed test is only one way: a file that
# can't be read (a syntax error) or a BeforeAll that fails runs no test at all, and then FailedCount stays 0.
Set-StrictMode -Version Latest

function Get-TestRunFaults {
    # The faults of a finished run as text lines; none is a good run. Callers wrap in @().
    param([Parameter(Mandatory)] $Result, [Parameter(Mandatory)][int] $Files, [switch] $NothingSkipped)
    if ([int] $Result.FailedCount -gt 0) { "$($Result.FailedCount) failed test(s)" }
    if ($NothingSkipped -and [int] $Result.SkippedCount -gt 0) { "$($Result.SkippedCount) skipped test(s) where none may be" }
    foreach ($c in @($Result.FailedContainers | Where-Object { $null -ne $_ })) { "a test file did not run: $(Split-Path -Leaf ([string] $c.Item))" }
    foreach ($b in @($Result.FailedBlocks | Where-Object { $null -ne $_ })) { "a block did not run: $($b.ExpandedPath)" }
    if (@($Result.Containers).Count -ne $Files) { "$(@($Result.Containers).Count) of $Files test files were found by the run" }
    if ([string] $Result.Result -cne 'Passed') { "the run's own result is '$($Result.Result)'" }
}
