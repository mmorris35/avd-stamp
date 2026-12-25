# stamp stop, stamp start, and the start that stamp connect does first when the desktop is off. One reader of the power state,
# one waiter and one start: the page and the terminal run the same verbs. Success is what Azure answers afterwards, never that
# a request was accepted, and nothing about the power state is stored: the next read asks Azure again.
#
# The two ARM actions run as the stamp identity (Contributor on the stamp's resource group, data/identity-permissions.json: no
# new role), on the ONE virtual machine that carries the stamp's tag. Each runs under the state account's run lock
# (lib/StateFirewall.ps1 Lock-StateAccount), so it never overlaps a plan, an apply, an undo or the workstation step.
#
# What this file reads, and who can edit it (rule 7):
#   data/connect.json (power, card, connect_ready), data/avd.json, data/confirmations.json    reviewed pull request only
#   the values file (resource_group_name)                                                     the operator
#   ARM (the stamp identity, inside its resource group)
Set-StrictMode -Version Latest

function Get-PowerRules { return (Get-ConnectRules).power }

function Write-PowerStep {
    # One step of a stop or a start: its line in the log, and its id as a stage event, so a page can say what it waits for.
    param([Parameter(Mandatory)][string] $Step)
    $row = (Get-PowerRules).steps[$Step]
    Write-StampLog ([string] $row.line)
    Write-StampProgress -Kind ([string] (Get-StampData 'terraform').progress.stage_kind) -Id ([string] $row.id) -State started
}

function Get-DesktopPower {
    # The one virtual machine's power word, read now. '' when a read failed or held none: the caller decides what that means.
    param([Parameter(Mandatory)] $Arm, [Parameter(Mandatory)][string] $VmId)
    try { $vm = $Arm.GetVirtualMachine($VmId) } catch { Write-StampLog "power: $(Get-ReadFailure -ErrorRecord $_)"; return '' }
    if ($null -eq $vm) { return '' }
    return [string] $vm.power_state
}

function Wait-DesktopPower {
    # Reads the power state until it is one of -Until, for at most -CapMinutes. Returns the word, or '' when the time ran out.
    # -FellBack: words that mean the action failed when they come AFTER a word on the way (Azure takes a start, finds no room
    # for the machine and turns it off again).
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][string] $VmId, [Parameter(Mandatory)][string[]] $Until, [Parameter(Mandatory)][int] $CapMinutes, [string[]] $FellBack = @())
    $rules = Get-PowerRules
    $waited = 0; $moved = $false
    while ($true) {
        $word = Get-DesktopPower -Arm $Clients.arm -VmId $VmId
        if ($Until -ccontains $word) { return $word }
        if (@($rules.moving) -ccontains $word) { $moved = $true }
        elseif ($moved -and $FellBack -ccontains $word) { throw (New-Refusal 'desktop-start-failed' ([string] $rules.refusals.start_failed)) }
        if ($waited -ge 60 * $CapMinutes) { return '' }
        $Clients.clock.Sleep([int] $rules.poll_seconds)
        $waited += [int] $rules.poll_seconds
    }
}

function Get-SettledPower {
    # The power word once the machine is not on its way anywhere: someone else's start or stop is waited for, never cut short.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][string] $VmId)
    $rules = Get-PowerRules
    $word = Get-DesktopPower -Arm $Clients.arm -VmId $VmId
    if (@($rules.moving) -ccontains $word) {
        Write-PowerStep -Step 'settling'
        $word = Wait-DesktopPower -Clients $Clients -VmId $VmId -Until (@($rules.on) + @($rules.off)) -CapMinutes ([int] $rules.stop_minutes)
        if (-not $word) { throw (New-Refusal 'desktop-settle-late' ([string] $rules.refusals.settle_late).Replace('{minutes}', [string] $rules.stop_minutes)) }
    }
    if ([string]::IsNullOrEmpty($word)) { throw (New-Refusal 'desktop-power-unread' ([string] $rules.refusals.unread)) }
    if ((@($rules.on) + @($rules.off)) -cnotcontains $word) { throw (New-Refusal 'desktop-power-unknown' ([string] $rules.refusals.unknown).Replace('{value}', $word)) }
    return $word
}

function Invoke-PowerAction {
    # The one place that asks Azure to change the power. A 403 names the role that is missing; anything else is the refusal it was.
    param([Parameter(Mandatory)] $Arm, [Parameter(Mandatory)][ValidateSet('DeallocateVirtualMachine', 'StartVirtualMachine', 'RestartVirtualMachine')][string] $Action, [Parameter(Mandatory)][string] $VmId)
    try { $null = $Arm.PSObject.Methods[$Action].Invoke($VmId) }
    catch {
        $ex = $_.Exception
        while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
        if ($ex -is [StampRefusal] -and [string] $ex.Reason -ceq 'forbidden') { throw (New-Refusal 'desktop-power-role' ([string] (Get-PowerRules).refusals.role)) }
        throw
    }
}

function Get-DesktopIds {
    # The ARM ids of the stamp's desktop: exactly one tagged virtual machine (Find-StampAvdResources refuses two), or a refusal.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [AllowNull()] $Current)
    if ($null -eq $Current) { throw (New-Refusal 'nothing-stamped' 'refused: nothing is stamped (no current record), so there is no desktop') }
    $ids = Find-StampAvdResources -Arm $Clients.arm -V $V
    if (-not $ids.virtual_machine) { throw (New-Refusal 'desktop-missing' ([string] (Get-PowerRules).refusals.missing)) }
    return $ids
}

function Get-StopPhraseName {
    # Which question to ask before a stop: nobody is on the desktop, somebody has work open there, or nobody could tell. The
    # count goes to the log, never a name. A disconnected session counts: its programs are still running.
    param([Parameter(Mandatory)] $Arm, [AllowNull()][string] $HostPoolId)
    $rules = (Get-PowerRules).sessions
    if (-not $HostPoolId) { Write-StampLog ([string] $rules.unread_line); return [string] $rules.phrases.unread }
    try { $states = @($Arm.ListUserSessionStates($HostPoolId)) }
    catch { Write-StampLog "$([string] $rules.unread_line): $(Get-ReadFailure -ErrorRecord $_)"; return [string] $rules.phrases.unread }
    $open = @($states | Where-Object { @($rules.not_open) -cnotcontains [string] $_ }).Count
    Write-StampLog ([string] $rules.count_line).Replace('{count}', [string] $open)
    return [string] $(if ($open -gt 0) { $rules.phrases.open } else { $rules.phrases.none })
}

function Invoke-StampStop {
    <#
      .SYNOPSIS
      stamp stop: turns the stamp's one desktop off so that Azure stops charging for the machine (deallocate). It asks once,
      saying whether somebody has work open there. A desktop that was shut down from inside Windows is still charged for;
      this ends that too, without a question. It ends well only when Azure answers that the machine is deallocated. Under the run lock.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir, [switch] $Asked)
    $rules = Get-PowerRules
    $lock = Lock-StateAccount -Account $Account -StateDir $StateDir
    try {
        $ids = Get-DesktopIds -Clients $Clients -V $V -Current $Current
        $word = Get-SettledPower -Clients $Clients -VmId $ids.virtual_machine
        if ($word -ceq [string] $rules.released) { Write-StampLog ([string] $rules.lines.already_off) }
        else {
            # A desktop that Windows has shut down holds nobody's work any more: ending its charge needs no question.
            # -Asked: the sign-out has asked its own question already.
            if (-not $Asked -and @($rules.on) -ccontains $word) { Confirm-TypedPhrase -Name (Get-StopPhraseName -Arm $Clients.arm -HostPoolId $ids.host_pool) | Out-Null }
            Write-PowerStep -Step 'stopping'
            try {
                Invoke-PowerAction -Arm $Clients.arm -Action DeallocateVirtualMachine -VmId $ids.virtual_machine
                if (-not (Wait-DesktopPower -Clients $Clients -VmId $ids.virtual_machine -Until @([string] $rules.released) -CapMinutes ([int] $rules.stop_minutes))) {
                    throw (New-Refusal 'desktop-stop-late' ([string] $rules.refusals.stop_late).Replace('{minutes}', [string] $rules.stop_minutes))
                }
            } catch { Write-StatusCard -Card (Get-StatusCard -Clients $Clients -V $V -Current $Current) -Readback $Readback; throw }   # what is true now, not what was asked for
            Write-StampLog ([string] $rules.lines.off)
        }
        Write-StatusCard -Card (Get-StatusCard -Clients $Clients -V $V -Current $Current) -Readback $Readback
    } finally { $lock.Dispose() }
}

function Wait-DesktopReady {
    # After a start: Azure Virtual Desktop must say the desktop is ready, and mean THIS start. Right after a stop it can still
    # say Available from before, so the word counts only once one of three things is true: a word that is not ready has been
    # read since the desktop was off (-SeenNotReady); the heartbeat differs from the one read while it was off (-Before; $null
    # when nothing was read then, and the first one read here becomes the mark); or the word has stood without a break for
    # steady_minutes, longer than an old word lasts. The third is there because a heartbeat has been seen to stand still.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][string] $HostPoolId, [AllowNull()] $Before, [bool] $SeenNotReady)
    $rules = Get-PowerRules
    $ready = @((Get-ConnectRules).connect_ready.ready_statuses)
    $name = [string] (Get-StampData 'avd').session_host.vm_name
    $waited = 0; $since = $null
    while ($true) {
        $h = $null
        try { $h = $Clients.arm.GetSessionHost($HostPoolId, $name) } catch { Write-StampLog "desktop ready: $(Get-ReadFailure -ErrorRecord $_)" }
        if ($null -eq $h) { $since = $null }
        elseif ($ready -cnotcontains [string] $h.status) { $SeenNotReady = $true; $since = $null }
        else {
            $beat = [string] $h.last_heartbeat
            if ($null -eq $since) { $since = $waited }
            $why = if ($SeenNotReady) { 'word' } elseif ($null -ne $Before -and $beat -cne [string] $Before) { 'heartbeat' } elseif ($waited - $since -ge 60 * [int] $rules.steady_minutes) { 'steady' } else { '' }
            if ($why) { Write-StampLog ([string] $rules.lines.ready_by[$why]).Replace('{seconds}', [string] $waited).Replace('{before}', [string] $Before).Replace('{now}', $beat); return }
            if ($null -eq $Before) { $Before = $beat }
        }
        if ($waited -ge 60 * [int] $rules.ready_minutes) { throw (New-Refusal 'desktop-ready-late' ([string] $rules.refusals.ready_late).Replace('{minutes}', [string] $rules.ready_minutes)) }
        $Clients.clock.Sleep([int] $rules.poll_seconds)
        $waited += [int] $rules.poll_seconds
    }
}

function Start-StampDesktop {
    <#
      .SYNOPSIS
      The ONE start, for stamp start and for stamp connect: waits for a start or stop that is on its way, asks Azure to start
      the machine only when it is off, waits until it runs, then until Azure Virtual Desktop says it is ready. A desktop that
      already runs is not started again. Under the run lock. Writes the card, also when it stops half way, and returns it.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir)
    $rules = Get-PowerRules
    $lock = Lock-StateAccount -Account $Account -StateDir $StateDir
    try {
        $ids = Get-DesktopIds -Clients $Clients -V $V -Current $Current
        if (-not $ids.host_pool) { throw (New-Refusal 'desktop-missing' ([string] $rules.refusals.missing)) }
        try {
            $first = Get-DesktopPower -Arm $Clients.arm -VmId $ids.virtual_machine
            $word = Get-SettledPower -Clients $Clients -VmId $ids.virtual_machine
            if (@($rules.on) -ccontains $word -and @($rules.moving) -cnotcontains $first) { Write-StampLog ([string] $rules.lines.already_on) }
            else {
                $sessionHost = $null
                try { $sessionHost = $Clients.arm.GetSessionHost($ids.host_pool, [string] (Get-StampData 'avd').session_host.vm_name) } catch { Write-StampLog "desktop ready: $(Get-ReadFailure -ErrorRecord $_)" }
                $before = if ($null -ne $sessionHost) { [string] $sessionHost.last_heartbeat } else { $null }
                $notReady = ($null -ne $sessionHost -and @((Get-ConnectRules).connect_ready.ready_statuses) -cnotcontains [string] $sessionHost.status)
                if (@($rules.off) -ccontains $word) {
                    Write-PowerStep -Step 'starting'
                    Invoke-PowerAction -Arm $Clients.arm -Action StartVirtualMachine -VmId $ids.virtual_machine
                    if (-not (Wait-DesktopPower -Clients $Clients -VmId $ids.virtual_machine -Until @($rules.on) -CapMinutes ([int] $rules.start_minutes) -FellBack @($rules.off))) {
                        throw (New-Refusal 'desktop-start-late' ([string] $rules.refusals.start_late).Replace('{minutes}', [string] $rules.start_minutes))
                    }
                }
                Write-PowerStep -Step 'readying'
                Wait-DesktopReady -Clients $Clients -HostPoolId $ids.host_pool -Before $before -SeenNotReady $notReady
                Write-StampLog ([string] $rules.lines.on)
            }
        } catch { Write-StatusCard -Card (Get-StatusCard -Clients $Clients -V $V -Current $Current) -Readback $Readback; throw }   # what is true now, not what was asked for
        $card = Get-StatusCard -Clients $Clients -V $V -Current $Current
        Write-StatusCard -Card $card -Readback $Readback
        return $card
    } finally { $lock.Dispose() }
}
