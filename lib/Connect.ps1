# stamp status and stamp connect. status reads only: no state account, no firewall change, no write. It writes a `card`
# into its read-back: one row per data/connect.json card.rows entry, each a value word and the time it was read, or the
# no-evidence word and a reason. A failed read is never "off" or "none". connect_ready is decided by the ONE rule in
# data/connect.json connect_ready, from three rows only. stamp connect checks that rule, then opens the desktop on this
# machine through the launcher client (lib/Clients.ps1): the address holds a user name, so it is built in memory, every part
# URL-encoded, and never logged.
#
# What this file reads, and who can edit it (rule 7):
#   data/connect.json, data/avd.json, data/gates.json            reviewed pull request only
#   the values file (resource_group_name, desktop_user_upn)      the operator
#   the stamp's current record (state_dir/current.json)          the operator
#   ARM (the stamp identity, inside its resource group), Graph (the stamp identity; one read under the operator's sign-in)
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'Power.ps1')   # stamp stop, stamp start and the start stamp connect does first

function Get-ConnectRules { return (Get-StampData 'connect') }

function New-CardRow {
    # One row: the value word and the text to show, with the time it was read; or no evidence and why. A row that could not be
    # read only because nobody is signed in is neither: it says "sign in to see this" (data card.sign_in).
    param([Parameter(Mandatory)][string] $Id, [AllowNull()][string] $Value, [AllowNull()][string] $Text, [AllowNull()][string] $Reason, [Parameter(Mandatory)][datetime] $ReadUtc)
    $rules = (Get-ConnectRules).card
    $label = [string] (@($rules.rows | Where-Object { [string] $_.id -ceq $Id })[0].label)
    if ([string]::IsNullOrWhiteSpace($Value) -and $Reason -ceq [string] $rules.sign_in.text) {
        return [ordered]@{ id = $Id; label = $label; value = [string] $rules.sign_in.value; text = [string] $rules.sign_in.text; reason = $null; read_utc = $ReadUtc.ToUniversalTime().ToString('o') }
    }
    if ([string]::IsNullOrWhiteSpace($Value)) {
        return [ordered]@{ id = $Id; label = $label; value = [string] $rules.no_evidence; text = $null; reason = $(if ($Reason) { $Reason } else { [string] $rules.reasons.field_missing }); read_utc = $ReadUtc.ToUniversalTime().ToString('o') }
    }
    return [ordered]@{ id = $Id; label = $label; value = $Value; text = $(if ($Text) { $Text } else { $Value }); reason = $null; read_utc = $ReadUtc.ToUniversalTime().ToString('o') }
}

function Get-ReadFailure {
    # The reason word of a read that failed: the refusal's short name, or 'error'. Never the message (it can hold ids). A read
    # that only lacks the person's sign-in has not failed: it gives data's sentence for that, without a code word.
    param([Parameter(Mandatory)] $ErrorRecord)
    $ex = $ErrorRecord.Exception
    while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
    $name = if ($ex -is [StampRefusal]) { [string] $ex.Reason } else { 'error' }
    if (@((Get-ConnectRules).card.sign_in.refusals) -ccontains $name) { return [string] (Get-ConnectRules).card.sign_in.text }
    return ([string] (Get-ConnectRules).card.reasons.read_failed).Replace('{reason}', $name)
}

function Get-DeviceRulesRow {
    <#
      .SYNOPSIS
      The Device rules row. While the stamp's compliance policy has no assignment the row says "not checked", whatever
      isCompliant says: Intune marks a device no policy targets as compliant by default, so isCompliant alone would claim a
      check that never ran. "Meets the device rules" only when the policy is assigned AND the device reads compliant.
      -PolicyAssignments: the number of assignments of the stamp's compliance policy, or $null when it could not be read.
      -Device: the desktop's Entra device row, or $null. -Failure: why a read failed, or $null.
    #>
    param([AllowNull()] $PolicyAssignments, [AllowNull()] $Device, [AllowNull()][string] $Failure, [Parameter(Mandatory)][datetime] $ReadUtc)
    $rules = (Get-ConnectRules).card
    if ($Failure) { return (New-CardRow -Id 'device_rules' -Value $null -Text $null -Reason $Failure -ReadUtc $ReadUtc) }
    if ($null -eq $PolicyAssignments) { return (New-CardRow -Id 'device_rules' -Value $null -Text $null -Reason ([string] $rules.reasons.compliance_policy_missing) -ReadUtc $ReadUtc) }
    if ([int] $PolicyAssignments -lt 1) { return (New-CardRow -Id 'device_rules' -Value ([string] $rules.device_rules.not_checked.value) -Text ([string] $rules.device_rules.not_checked.text) -Reason $null -ReadUtc $ReadUtc) }
    if ($null -eq $Device) { return (New-CardRow -Id 'device_rules' -Value $null -Text $null -Reason ([string] $rules.reasons.device_missing) -ReadUtc $ReadUtc) }
    $compliant = Get-ReadbackField -Object $Device -Name 'isCompliant'
    if ($null -eq $compliant) { return (New-CardRow -Id 'device_rules' -Value $null -Text $null -Reason ([string] $rules.reasons.field_missing) -ReadUtc $ReadUtc) }
    $word = if ($compliant -eq $true) { $rules.device_rules.meets } else { $rules.device_rules.does_not_meet }
    return (New-CardRow -Id 'device_rules' -Value ([string] $word.value) -Text ([string] $word.text) -Reason $null -ReadUtc $ReadUtc)
}

function Get-ConnectReady {
    <#
      .SYNOPSIS
      The ONE readiness rule (data/connect.json connect_ready), for stamp status and stamp connect. Three rows only:
      Assigned is the required word; and either Power is on and Desktop ready is one of the accepted statuses, or Power is
      off or on its way (stamp connect starts the desktop first). One of the three unread: not ready. -Enforced: the stamp's
      sign-in rules are enforced; until the rule that lets a PC outside the tenant in exists, that is not ready either.
      Returns @{ ready; reasons; start } where start says that connect has to start the desktop, or wait for it, first.
    #>
    param([Parameter(Mandatory)] $Rows, [bool] $Enforced = $false)
    $all = Get-ConnectRules
    $rule = $all.connect_ready
    $noEvidence = [string] $all.card.no_evidence
    $reasons = [System.Collections.Generic.List[string]]::new()
    $byId = @{}
    foreach ($r in @($Rows)) { $byId[[string] $r.id] = $r }
    $unread = $false; $start = $false
    foreach ($id in @($rule.rows_used)) {
        if (-not $byId.ContainsKey([string] $id) -or [string] $byId[[string] $id].value -cin $noEvidence, [string] $all.card.sign_in.value) {
            $label = [string] (@($all.card.rows | Where-Object { [string] $_.id -ceq [string] $id })[0].label)
            $reasons.Add(([string] $rule.reasons.unread).Replace('{label}', $label)); $unread = $true
        }
    }
    if (-not $unread) {
        $assigned = [string] $byId['assigned'].value
        $power = [string] $byId['power'].value
        $status = [string] $byId['desktop_ready'].value
        if ($assigned -cne [string] $rule.assigned_required) { $reasons.Add(([string] $rule.reasons.not_assigned).Replace('{value}', $assigned)) }
        if (@($all.power.on) -ccontains $power) {
            if (@($rule.ready_statuses) -cnotcontains $status) { $reasons.Add(([string] $rule.reasons.not_ready_status).Replace('{value}', $status)) }
        } elseif ((@($all.power.off) + @($all.power.moving)) -ccontains $power) { $start = $true }
        else { $reasons.Add(([string] $rule.reasons.power_other).Replace('{value}', $power)) }
    }
    if ($Enforced -and -not [bool] $rule.outside_pc.rule_exists) { $reasons.Add([string] $rule.outside_pc.reason) }
    return [ordered]@{ ready = ($reasons.Count -eq 0); reasons = @($reasons); start = $start }
}

function Find-StampAvdResources {
    # The four resources status reads, by type among the stamp-tagged resources of the resource group. Returns the ARM id
    # per key (or $null when none carries the tag). Two virtual machines with the tag: refused by name, because no reader and
    # no stop may pick one of them.
    param([Parameter(Mandatory)] $Arm, [Parameter(Mandatory)][hashtable] $V)
    $rg = Get-RequiredValue -V $V -Key 'resource_group_name'
    $rows = @($Arm.ListStampResources($rg, [string] (Get-GateRules).verify_clean.tag_key) | Where-Object { $null -ne $_ })
    $types = (Get-ConnectRules).resource_types
    $out = [ordered]@{}
    foreach ($k in 'virtual_machine', 'host_pool', 'application_group', 'workspace') {
        $hit = @($rows | Where-Object { [string] (Get-ReadbackField -Object $_ -Name 'type') -ieq [string] $types[$k] })
        if ($k -eq 'virtual_machine' -and $hit.Count -gt 1) { throw (New-Refusal 'desktop-ambiguous' ([string] (Get-ConnectRules).power.refusals.ambiguous).Replace('{count}', [string] $hit.Count)) }
        $out[$k] = $(if ($hit.Count -ge 1) { [string] (Get-ReadbackField -Object $hit[0] -Name 'id') } else { $null })
    }
    return $out
}

function Get-RemoteSignIn {
    # Windows Cloud Login's isRemoteDesktopProtocolEnabled, read under the OPERATOR's sign-in (the stamp identity holds no
    # permission for it). Returns @{ value = $true | $false | $null; reason }. A refused or failed read is $null with the
    # reason: "not checked", never "off".
    param([Parameter(Mandatory)] $Operator)
    $rules = (Get-ConnectRules).remote_sign_in
    try {
        $r = $Operator.Invoke('GET', ([string] $rules.url).Replace('{app_id}', [string] $rules.app_id), $null)
        $v = Get-ReadbackField -Object $r -Name ([string] $rules.field)
        if ($null -eq $v) { return [ordered]@{ value = $null; reason = [string] (Get-ConnectRules).card.reasons.field_missing } }
        return [ordered]@{ value = ($v -eq $true); reason = $null }
    } catch { return [ordered]@{ value = $null; reason = (Get-ReadFailure -ErrorRecord $_) } }
}

function Write-RemoteSignInNote {
    # plan and status: one line saying whether remote sign-in is on, with the clicks when it is off or could not be read. With
    # nobody signed in it was not even looked at, so there is nothing to turn on.
    param([Parameter(Mandatory)] $Read)
    $rules = (Get-ConnectRules).remote_sign_in
    $line = if ($null -eq $Read.value -and [string] $Read.reason -ceq [string] (Get-ConnectRules).card.sign_in.text) { [string] $rules.signed_out_line } elseif ($null -eq $Read.value) { ([string] $rules.not_checked_line).Replace('{reason}', [string] $Read.reason) } elseif ($Read.value) { [string] $rules.on_line } else { [string] $rules.off_line }
    Write-StampLog $line.Replace('{clicks}', [string] $rules.clicks)
}

function Get-StatusCard {
    <#
      .SYNOPSIS
      Reads the six rows and decides connect_ready. Returns @{ stamped; rows; connect_ready; ids } where ids holds the ARM
      ids found (for stamp connect; never written to the read-back). Every read is caught on its own: one that fails is a
      no-evidence row with the reason word, and the other rows are still read.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [AllowNull()] $Current)
    $rules = Get-ConnectRules
    $reasons = $rules.card.reasons
    $clock = $Clients.clock
    if ($null -eq $Current) { return [ordered]@{ stamped = $false; rows = @(); connect_ready = [ordered]@{ ready = $false; reasons = @([string] $rules.card.nothing_stamped_line) }; ids = $null } }
    $rows = @()
    $ids = $null; $listFailure = $null
    try { $ids = Find-StampAvdResources -Arm $Clients.arm -V $V } catch { $listFailure = Get-ReadFailure -ErrorRecord $_ }
    $vmName = [string] (Get-StampData 'avd').session_host.vm_name

    # Power: the VM's instance view.
    $now = $clock.Now()
    if ($listFailure) { $rows += , (New-CardRow -Id 'power' -Value $null -Text $null -Reason $listFailure -ReadUtc $now) }
    elseif (-not $ids.virtual_machine) { $rows += , (New-CardRow -Id 'power' -Value $null -Text $null -Reason ([string] $reasons.vm_missing) -ReadUtc $now) }
    else {
        try {
            $vm = $Clients.arm.GetVirtualMachine($ids.virtual_machine)
            if ($null -eq $vm) { $rows += , (New-CardRow -Id 'power' -Value $null -Text $null -Reason ([string] $reasons.vm_missing) -ReadUtc $now) }
            else { $rows += , (New-CardRow -Id 'power' -Value ([string] $vm.power_state) -Text ([string] $rules.card.power.texts[[string] $vm.power_state]) -Reason ([string] $reasons.power_unknown) -ReadUtc $now) }
        } catch { $rows += , (New-CardRow -Id 'power' -Value $null -Text $null -Reason (Get-ReadFailure -ErrorRecord $_) -ReadUtc $now) }
    }

    # Desktop ready and Assigned: the session host (its name is the VM's).
    $now = $clock.Now()
    $sessionHost = $null; $hostReason = $null
    if ($listFailure) { $hostReason = $listFailure }
    elseif (-not $ids.host_pool) { $hostReason = [string] $reasons.host_pool_missing }
    else {
        try { $sessionHost = $Clients.arm.GetSessionHost($ids.host_pool, $vmName); if ($null -eq $sessionHost) { $hostReason = [string] $reasons.session_host_missing } }
        catch { $hostReason = Get-ReadFailure -ErrorRecord $_ }
    }
    if ($null -eq $sessionHost) {
        $rows += , (New-CardRow -Id 'desktop_ready' -Value $null -Text $null -Reason $hostReason -ReadUtc $now)
        $rows += , (New-CardRow -Id 'assigned' -Value $null -Text $null -Reason $hostReason -ReadUtc $now)
    } else {
        # While the machine is off the service can go on saying Available for some minutes: the row says what is true.
        $off = (@($rules.power.off) -ccontains [string] $rows[0].value)
        $rows += , (New-CardRow -Id 'desktop_ready' -Value ([string] $(if ($off) { $rules.card.desktop_ready.while_off.value } else { $sessionHost.status })) -Text ([string] $(if ($off) { $rules.card.desktop_ready.while_off.text } else { '' })) -Reason $null -ReadUtc $now)
        $upn = if ($V.ContainsKey('desktop_user_upn')) { [string] $V['desktop_user_upn'] } else { '' }
        $assignedUser = [string] $sessionHost.assigned_user
        $word = if ([string]::IsNullOrWhiteSpace($assignedUser)) { $rules.card.assigned.nobody } elseif ($upn -and $assignedUser -ieq $upn) { $rules.card.assigned.yours } else { $rules.card.assigned.someone_else }
        $rows += , (New-CardRow -Id 'assigned' -Value ([string] $word.value) -Text ([string] $word.text) -Reason $null -ReadUtc $now)
    }

    # Device rules: the stamp's compliance policy assignments, then the desktop's Entra device.
    $now = $clock.Now()
    $device = $null; $deviceReason = $null
    try {
        $devices = @($Clients.graph.FindDevicesByDisplayName($vmName) | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'displayName') -ieq $vmName })
        if ($devices.Count -eq 1) { $device = $devices[0] } elseif ($devices.Count -eq 0) { $deviceReason = [string] $reasons.device_missing } else { $deviceReason = [string] $reasons.device_ambiguous }
    } catch { $deviceReason = Get-ReadFailure -ErrorRecord $_ }
    $assignments = $null; $policyFailure = $null
    try {
        $policy = @($Clients.graph.ListCompliancePolicies() | Where-Object { $null -ne $_ -and (Test-StampPolicyName -Kind 'intune-compliance' -Name ([string] (Get-ReadbackField -Object $_ -Name 'displayName'))) })
        # The fewest assignments any of the listed ones has: one that is there and not assigned shows. One that is not there
        # yet does not: a copy newer than the last build must not turn red. stamp workstation is what refuses that.
        if ($policy.Count -ge 1) { $assignments = [int] (@($policy | ForEach-Object { @(Get-ReadbackField -Object $_ -Name 'assignments' | Where-Object { $null -ne $_ }).Count }) | Measure-Object -Minimum).Minimum }
    } catch { $policyFailure = Get-ReadFailure -ErrorRecord $_ }
    $deviceFailure = if ($policyFailure) { $policyFailure } elseif ($null -ne $assignments -and $assignments -ge 1 -and $null -eq $device) { $deviceReason } else { $null }
    $rows += , (Get-DeviceRulesRow -PolicyAssignments $assignments -Device $device -Failure $deviceFailure -ReadUtc $now)

    # Remote sign-in: under the operator's sign-in; informs, never blocks.
    $now = $clock.Now()
    $remote = Get-RemoteSignIn -Operator $Clients.bootstrap
    Write-RemoteSignInNote -Read $remote
    if ($null -eq $remote.value) { $rows += , (New-CardRow -Id 'remote_sign_in' -Value $null -Text $null -Reason $(if ([string] $remote.reason -ceq [string] $rules.card.sign_in.text) { [string] $remote.reason } else { "$([string] $reasons.not_checked): $($remote.reason)" }) -ReadUtc $now) }
    else { $w = if ($remote.value) { $rules.card.remote_sign_in.on } else { $rules.card.remote_sign_in.off }; $rows += , (New-CardRow -Id 'remote_sign_in' -Value ([string] $w.value) -Text ([string] $w.text) -Reason $null -ReadUtc $now) }

    # Redirections, Disk and Policies (lib/Workstation.ps1): they inform, and never change connect_ready.
    $rows += @(Get-WorkstationRows -Clients $Clients -V $V -Ids $ids -ListFailure $listFailure)

    # Stamp's own sign-in (lib/identity/Key.ps1): the certificate on this PC, no network call. It informs, and never changes connect_ready.
    $rows += , (Get-StampSignInRow -Clients $Clients -V $V -ReadUtc $clock.Now())
    # When the settings of this copy were last checked (lib/Freshness.ps1): no network call, and it never changes connect_ready.
    $rows += , (Get-SettingsReviewRow -Clients $Clients -V $V -ReadUtc $clock.Now())

    $ready = Get-ConnectReady -Rows $rows -Enforced (Test-StampEnforced -Current $Current)
    return [ordered]@{ stamped = $true; rows = @($rows); connect_ready = $ready; ids = $ids }
}

function Write-StatusCard {
    # The card into the read-back (no ids), and one log line per row.
    param([Parameter(Mandatory)] $Card, [Parameter(Mandatory)] $Readback)
    $rules = Get-ConnectRules
    $Readback.card = [ordered]@{ stamped = [bool] $Card.stamped; rows = @($Card.rows); connect_ready = [ordered]@{ ready = [bool] $Card.connect_ready.ready; reasons = @($Card.connect_ready.reasons) } }
    if (-not $Card.stamped) { Write-StampLog ([string] $rules.card.nothing_stamped_line); return }
    foreach ($r in @($Card.rows)) {
        if ([string] $r.value -ceq [string] $rules.card.no_evidence) { Write-StampLog "status: $($r.label): no evidence ($($r.reason))" }
        else { Write-StampLog "status: $($r.label): $($r.text)" }
    }
    if ($Card.connect_ready.ready) { Write-StampLog 'status: ready to connect' }
    else { Write-StampLog "status: NOT ready to connect: $(@($Card.connect_ready.reasons) -join '; ')" }
}

function New-ConnectAddress {
    # The address stamp connect opens, from the data template, every part URL-encoded. It holds the user name: the caller
    # hands it to the launcher and never logs it.
    param([Parameter(Mandatory)][ValidateSet('ms_avd', 'web')][string] $Way, [Parameter(Mandatory)][string] $DesktopObjectId, [AllowNull()][string] $WorkspaceObjectId, [Parameter(Mandatory)][string] $Upn)
    $rules = (Get-ConnectRules).launcher[$Way]
    if (-not (Test-Guid $DesktopObjectId)) { throw (New-Refusal 'connect-desktop-id' 'refused: the desktop''s object id could not be read from Azure Virtual Desktop') }
    if ($Way -eq 'web' -and -not (Test-Guid $WorkspaceObjectId)) { throw (New-Refusal 'connect-workspace-id' 'refused: the workspace''s object id could not be read from Azure Virtual Desktop') }
    $e = { param([string] $s) [uri]::EscapeDataString($s) }
    $address = ([string] $rules.template).Replace('{desktop_object_id}', (& $e $DesktopObjectId)).Replace('{upn}', (& $e $Upn))
    if ($Way -eq 'web') { $address = $address.Replace('{workspace_object_id}', (& $e $WorkspaceObjectId)) }
    else { $address = $address.Replace('{user_parameter}', (& $e ([string] $rules.user_parameter))) }
    return $address
}

function Assert-ConnectReady {
    param([Parameter(Mandatory)] $Card)
    if (-not $Card.connect_ready.ready) { throw (New-Refusal 'connect-not-ready' "refused: the desktop is not ready to connect: $(@($Card.connect_ready.reasons) -join '; ')") }
}

function Get-DesktopIsOn {
    # For the sign-out's one question: $true only when Azure says that the stamp's desktop runs. A failed read is no reason to ask.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V)
    try {
        $id = (Find-StampAvdResources -Arm $Clients.arm -V $V).virtual_machine
        return [bool] ($id -and @((Get-PowerRules).on) -ccontains (Get-DesktopPower -Arm $Clients.arm -VmId $id))
    } catch { Write-StampLog "power: $(Get-ReadFailure -ErrorRecord $_)"; return $false }
}

function Invoke-StampSignOut {
    # stamp signout: the stamp's own Azure CLI sign-in ends first, so nothing that follows can keep it. Then, when the desktop
    # still runs, one question: turn it off too? No (an empty answer) leaves it on and is not a refusal.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir)
    $lines = (Get-ConnectRules).signout
    Assert-OwnAzureFolder
    # Under the run lock: a plan or an apply that is running opens and closes the state account under this very sign-in.
    $lock = Lock-StateAccount -Account $Account -StateDir $StateDir
    try { $Clients.bootstrap.SignOut() } finally { $lock.Dispose() }
    Write-SignedInAccount -Account $null -V $V
    Write-StampLog ([string] $lines.done)
    if ($null -eq $Current -or -not (Get-DesktopIsOn -Clients $Clients -V $V)) { return }
    try { Confirm-TypedPhrase -Name 'signout_desktop_on' | Out-Null }
    catch {
        if (-not ($_.Exception -is [StampRefusal])) { throw }
        Write-StampLog ([string] $lines.left_on)
        return
    }
    Invoke-StampStop -Clients $Clients -V $V -Readback $Readback -Current $Current -Account $Account -StateDir $StateDir -Asked
}

function Invoke-OperatorSignIn {
    # The sign-in and the guard after it (stamp signin).
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V)
    $Clients.bootstrap.SignIn((Get-RequiredValue -V $V -Key 'tenant_id'), (Get-RequiredValue -V $V -Key 'subscription_id'))
    Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null
}

function Invoke-StampConnect {
    # stamp connect [-Web]: the readiness rule first; a desktop that is off is started (Start-StampDesktop, lib/Power.ps1) and
    # the rule is asked again; then the desktop is opened on this machine. The log says which way.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir, [switch] $Web)
    $rules = Get-ConnectRules
    $card = Get-StatusCard -Clients $Clients -V $V -Current $Current
    Write-StatusCard -Card $card -Readback $Readback
    Assert-ConnectReady -Card $card
    $upn = if ($V.ContainsKey('desktop_user_upn')) { [string] $V['desktop_user_upn'] } else { '' }
    if ([string]::IsNullOrWhiteSpace($upn)) { throw (New-Refusal 'desktop-user-missing' 'refused: the values file has no desktop_user_upn; run stamp bootstrap again') }
    if (-not $card.ids.application_group) { throw (New-Refusal 'connect-desktop-id' 'refused: no application group with the stamp''s tag was found in the resource group') }
    if ($card.connect_ready.start) {
        $card = Start-StampDesktop -Clients $Clients -V $V -Readback $Readback -Current $Current -Account $Account -StateDir $StateDir
        Assert-ConnectReady -Card $card
    }
    $desktopId = [string] $Clients.arm.GetDesktopObjectId($card.ids.application_group)
    $way = if (-not $Web -and $Clients.launcher.HasHandler([string] $rules.launcher.ms_avd.scheme)) { 'ms_avd' } else { 'web' }
    $workspaceId = $null
    if ($way -eq 'web') {
        if (-not $card.ids.workspace) { throw (New-Refusal 'connect-workspace-id' 'refused: no workspace with the stamp''s tag was found in the resource group') }
        $workspaceId = [string] $Clients.arm.GetWorkspaceObjectId($card.ids.workspace)
    }
    $address = New-ConnectAddress -Way $way -DesktopObjectId $desktopId -WorkspaceObjectId $workspaceId -Upn $upn
    $Clients.launcher.Open($address)
    Write-StampLog ([string] $rules.launcher[$way].opened_line)
}
