#!/usr/bin/env pwsh
<#
.SYNOPSIS
  One local page to run the stamp: sign in, plan, build with live progress, check, connect and remove.
.DESCRIPTION
  ui.ps1 -Values <path> [-NoBrowser]
  Starts a server on 127.0.0.1 (a free port) and opens the page in a window of its own, with no tabs and no address bar
  (Edge; the program and its arguments are data/ui.json window), or in the default browser where Edge is missing. The
  address works once; it is printed only when the page has no window of its own.
  The page starts `stamp.ps1 <verb>` as a child process and shows what the verb wrote; it calls nothing else and decides
  nothing: every label, order, state sentence and allowed action is data/ui.json. It never starts enforce, bootstrap or
  breakglass. Press Enter in this window to open the page again (the old window stops working; a run in progress goes on
  and the page shows it). Closing the page does not stop a run. There is no Stop: a killed run leaves the state
  locked. Ctrl+C during a run warns once first.

  ui.ps1 -Offline [-NoBrowser]
  The same page on the fakes, in the offline world cycle.ps1 -Offline builds. A banner across the top of every screen
  says: "Practice mode: made-up data. Nothing here touches a tenant". Connect says what it would open and opens nothing.
  ui.ps1 -App (-Values <path> | -Offline)
  For a program that owns the server and shows the page itself: standard input and output are pipes, no window is opened and
  the address is printed. An empty line on standard input: a new one-time address. The line `close`: nothing is running, so
  the server stops; a run waits for a person's answer, so the answer is "no" and the server stops when the run has ended; a sign-in is
  waiting, so it is ended and the server stops; or
  something is running, so the server answers with one line and goes on. When standard input ends the owner is gone: the run
  in progress is finished (a sign-in is ended instead: it changes nothing, and nobody is left to finish it), every question it asks is answered with "no", nothing new starts, and the server stops. The lines
  the server writes for its owner are data/ui.json app.
  One server for each state folder: a second start is refused (ui-already-running).
  Exit codes: 0 stopped; 2 refused (by name).
#>
[CmdletBinding()]
param(
    [string] $Values,
    [switch] $Offline,
    [switch] $NoBrowser,
    [switch] $App
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'
foreach ($f in 'Common', 'PriorRecords') { . (Join-Path $PSScriptRoot 'lib' "$f.ps1") }
. (Join-Path $PSScriptRoot 'lib' 'ui' 'Server.ps1')

try {
    # The whole PC can see that a Stamp runs, for as long as this server lives (lib/Common.ps1 Enter-StampRunning).
    $script:StampRunning = Enter-StampRunning
    Write-Debug "running mark held: $($null -ne $script:StampRunning)"
    if ($Offline) {
        if ($Values) { throw (New-Refusal 'ui-offline-with-values' 'refused: -Offline makes its own practice world; give -Offline or -Values <path>, not both') }
        # The ONE offline world (tests/pester/fakes/OfflineWorld.ps1, the function cycle.ps1 -Offline calls), built by a child
        # process so that this one loads no gate, undo or client code.
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-practice-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $made = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $PSScriptRoot 'tests' 'pester' 'fakes' 'New-PracticeWorld.ps1') -Root $root
        if ($LASTEXITCODE -ne 0) { throw (New-Refusal 'ui-practice-world' 'refused: the practice world could not be made') }
        $world = (@($made)[-1]) | ConvertFrom-Json -AsHashtable
        $env:STAMP_FAKE_CLIENTS = Join-Path $PSScriptRoot 'tests' 'pester' 'fakes' 'Clients.ps1'
        $env:STAMP_FAKE_STATE_DIR = [string] $world.fake_dir
        if (-not $env:STAMP_FAKE_EVENT_DELAY_MS) { $env:STAMP_FAKE_EVENT_DELAY_MS = [string] (Get-UiData).practice.event_delay_ms }
        $Values = [string] $world.values
        Write-Information -MessageData ([string] (Get-UiData).practice.banner)
    } else {
        if ($env:STAMP_FAKE_CLIENTS) { throw (New-Refusal 'ui-live-with-fakes' 'refused: STAMP_FAKE_CLIENTS is set; the page never runs a tenant on the fakes (unset it, or use -Offline)') }
        if (-not $Values) { $Values = Join-Path '.stamp' 'values.json' }
    }
    $session = New-UiSession -ValuesPath $Values -Practice:$Offline -RepoRoot $PSScriptRoot
    Start-UiServer -Session $session -NoBrowser:$NoBrowser -App:$App
} catch {
    $ex = $_.Exception
    while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
    # The owning program gets the refusal's name as a line of its own; its words for it are data/ui.json refusals.
    if ($App -and $ex -is [StampRefusal]) { Write-UiLine -Text "$([string] (Get-UiData).app.lines.refused) $(@{ name = [string] $ex.Reason } | ConvertTo-Json -Compress)" }
    try { Write-Error -Message $ex.Message -ErrorAction Continue } catch { Write-Debug 'nobody is left to read it' }
    exit $(if ($ex -is [StampRefusal]) { 2 } else { 1 })
}
exit 0
