# The workstation: what makes the desktop a person can open one we can call secure (data/workstation.json).
#   stamp workstation   waits for the desktop's Entra device, puts it into the stamp's device group under the OPERATOR's
#                       sign-in, assigns the stamp's Intune policies to that group and reads both back. Safe to run again.
#                       stamp apply runs it as its last step, after the record says applied and after the state account is
#                       closed: the wait (up to the data cap) holds nothing open, and the step needs the state account for
#                       nothing. Its record (workstation_assigned) is in state_dir/current.json, on this machine only.
#   read-back           the host pool's redirections against data, property by property; encryption at host read from the
#                       live virtual machine (not read is not OK); the device in its group once the record says so.
#   stamp status        three rows: redirections, disk, policies.
# The Intune assignment itself is ONE function (Set-StampIntuneAssignments): stamp workstation and stamp enforce both call it.
#
# What this file reads, and who can edit it (rule 7):
#   data/workstation.json, data/avd.json, data/intune.json, data/connect.json, data/gates.json   reviewed pull request only
#   the values file (device_group_id, resource_group_name, profile, intune_compliance_values)     the operator
#   the stamp's current record (state_dir/current.json)                                           the operator
#   Graph: devices by displayName, the device group's members, the Intune policies (the stamp identity)
#   ARM: the host pool and the virtual machine, inside the stamp's resource group (the stamp identity)
# What it writes: one member reference into the device group (the operator's sign-in, the bootstrap client); the assignment
# of the stamp's own Intune policies to that group (the stamp identity, as enforce did before); the record key.
Set-StrictMode -Version Latest

function Get-WorkstationRules { return (Get-StampData 'workstation') }

function Test-WorkstationAssigned {
    # The record says the desktop's policies are on it. A record without the key means unassigned.
    param([AllowNull()] $Current)
    $key = [string] (Get-WorkstationRules).record_key
    return ($null -ne $Current -and $Current.Contains($key) -and $Current[$key] -eq $true)
}

function Copy-WorkstationRecord {
    # stamp apply writes a new record: what the last one said about the workstation is carried into it.
    param([AllowNull()] $From, [Parameter(Mandatory)] $To)
    if (Test-WorkstationAssigned -Current $From) { $To[[string] (Get-WorkstationRules).record_key] = $true }
}

# ---- Redirections (data/avd.json rdp_properties) ----------------------------------------------------------------------

function ConvertFrom-RdpPropertyString {
    # 'name:type:value;name:type:value;' -> ordered map name (lower case) -> 'type:value'. A piece that is no property is
    # kept under '?<piece>', so it is counted as not named in data.
    param([AllowNull()][AllowEmptyString()][string] $Text)
    $map = [ordered]@{}
    foreach ($piece in @(([string] $Text) -split ';')) {
        $p = $piece.Trim()
        if (-not $p) { continue }
        if ($p -match '^([^:]+):([A-Za-z]):(.*)$') { $map[$Matches[1].Trim().ToLowerInvariant()] = "$($Matches[2].ToLowerInvariant()):$($Matches[3])" }
        else { $map["?$p"] = '' }
    }
    return $map
}

function Get-RdpPropertyRules {
    # What data says the host pool's string holds: expected (name -> 'type:value', everything sent), what (name -> the plain
    # word for it), unsent (the device redirections Learn gives no value for) and ignored (not a redirection: never judged).
    $r = (Get-StampData 'avd').rdp_properties
    $expected = [ordered]@{}; $what = @{}
    foreach ($v in @($r.values)) {
        $parsed = ConvertFrom-RdpPropertyString -Text ([string] $v)
        foreach ($k in @($parsed.Keys)) { $expected[$k] = $parsed[$k]; $what[$k] = $k }
    }
    $unsent = @()
    foreach ($p in @($r.device_redirection)) {
        $n = ([string] $p.name).ToLowerInvariant()
        $what[$n] = [string] $p.what
        if ([bool] $p.send) { $expected[$n] = "$([string] $p.type):$([string] $p.value)" } else { $unsent += , $p }
    }
    $ignored = @($r.not_a_redirection.properties | ForEach-Object { ([string] $_.name).ToLowerInvariant() })
    return [ordered]@{ expected = $expected; what = $what; unsent = @($unsent); ignored = @($ignored) }
}

function Compare-RdpProperties {
    # The live host pool string against data, property by property, in any order. Returns @{ ok; missing; different;
    # unexpected }: names data sends that the live string lacks, names whose live value differs, and live names data does
    # not send (a redirection Learn gives no value for is not sent, so a live value for it is not data's either).
    param([AllowNull()][AllowEmptyString()][string] $Live)
    $rules = Get-RdpPropertyRules
    $have = ConvertFrom-RdpPropertyString -Text $Live
    $missing = @(); $different = @(); $unexpected = @()
    foreach ($k in @($rules.expected.Keys)) {
        if (-not $have.Contains($k)) { $missing += $k }
        elseif ([string] $have[$k] -cne [string] $rules.expected[$k]) { $different += $k }
    }
    foreach ($k in @($have.Keys)) { if (-not $rules.expected.Contains($k) -and @($rules.ignored) -cnotcontains $k) { $unexpected += $k } }
    return [ordered]@{ ok = (($missing.Count + $different.Count + $unexpected.Count) -eq 0); missing = @($missing); different = @($different); unexpected = @($unexpected) }
}

function Get-RdpPropertyWords {
    # The plain words for a list of property names ('clipboard', 'drives'), in order, each once.
    param([AllowEmptyCollection()][string[]] $Names)
    $what = (Get-RdpPropertyRules).what
    return @(@($Names) | ForEach-Object { if ($what.ContainsKey($_)) { [string] $what[$_] } else { ([string] $_).TrimStart('?') } } | Select-Object -Unique)
}

function Invoke-RedirectionsReadback {
    # Read-back: one object for the host pool's redirections. A host pool that is missing or was not read is MISSING too.
    param([Parameter(Mandatory)] $Arm, [AllowNull()][string] $HostPoolId, [Parameter(Mandatory)] $Readback)
    $state = 'MISSING'
    if (-not $HostPoolId) { Write-StampLog 'read-back redirections: no host pool with the stamp''s tag was found; NOT READ' }
    else {
        $live = $Arm.GetHostPoolRdpProperties($HostPoolId)
        if ($null -eq $live) { Write-StampLog 'read-back redirections: the host pool was not found; NOT READ' }
        else {
            $c = Compare-RdpProperties -Live ([string] $live)
            if ($c.ok) { $state = 'OK' }
            Write-StampLog "read-back redirections: $(@((Get-RdpPropertyRules).expected.Keys).Count) propert(ies) in data; missing $($c.missing.Count)$(if ($c.missing.Count) { " ($($c.missing -join ', '))" }); different $($c.different.Count)$(if ($c.different.Count) { " ($($c.different -join ', '))" }); not named in data $($c.unexpected.Count)$(if ($c.unexpected.Count) { " ($(@($c.unexpected | ForEach-Object { ([string] $_).TrimStart('?') }) -join ', '))" })"
        }
    }
    $Readback.objects += , ([ordered]@{ id = 'host-pool-rdp-properties'; type = 'redirections'; state = $state })
}

# ---- The disk (data/avd.json encryption_at_host) --------------------------------------------------------------------

function Invoke-DiskReadback {
    # Read-back: encryption at host, read from the LIVE virtual machine, never from the plan. Not read is not OK.
    param([Parameter(Mandatory)] $Arm, [AllowNull()][string] $VmId, [Parameter(Mandatory)] $Readback)
    $state = 'MISSING'
    if (-not $VmId) { Write-StampLog 'read-back disk: no virtual machine with the stamp''s tag was found; NOT READ' }
    else {
        $vm = $Arm.GetVirtualMachine($VmId)
        if ($null -eq $vm) { Write-StampLog 'read-back disk: the virtual machine was not found; NOT READ' }
        elseif ([bool] $vm.encryption_at_host) { $state = 'OK'; Write-StampLog 'read-back disk: encryption at host is on (read from the virtual machine)' }
        else { Write-StampLog 'read-back disk: encryption at host is OFF on the virtual machine' }
    }
    $Readback.objects += , ([ordered]@{ id = [string] (Get-StampData 'avd').session_host.vm_name; type = 'encryption-at-host'; state = $state })
}

# ---- The device, its group and the policies ---------------------------------------------------------------------------

function Find-WorkstationDevices {
    # The Entra devices carrying the desktop's name, exactly (the stamp identity). Callers wrap the result in @().
    param([Parameter(Mandatory)] $Graph)
    $name = [string] (Get-StampData 'avd').session_host.vm_name
    return @($Graph.FindDevicesByDisplayName($name) | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'displayName') -ieq $name })
}

function Wait-WorkstationDevice {
    # Waits for the desktop's Entra device to the data cap. None: workstation-device-missing. More than one at any read:
    # workstation-device-ambiguous, with the number. Returns the device row; its id is the directory object id.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Clock)
    $rules = Get-WorkstationRules
    $name = [string] (Get-StampData 'avd').session_host.vm_name
    $poll = [int] $rules.device_wait.poll_seconds
    $cap = [int] $rules.device_wait.cap_minutes * 60
    $waited = 0; $reads = 0
    while ($true) {
        $rows = @(Find-WorkstationDevices -Graph $Graph)
        $reads++
        if ($rows.Count -gt 1) { throw (New-Refusal 'workstation-device-ambiguous' ([string] $rules.refusals.device_ambiguous).Replace('{count}', [string] $rows.Count).Replace('{name}', $name)) }
        if ($rows.Count -eq 1) {
            $id = [string] (Get-ReadbackField -Object $rows[0] -Name 'id')
            if (-not (Test-Guid $id)) { throw (New-Refusal 'response-shape' "refused: the device named $name was answered without a directory object id") }
            Write-StampLog ([string] $rules.lines.device_found).Replace('{reads}', [string] $reads)
            return $rows[0]
        }
        if ($waited -ge $cap) { throw (New-Refusal 'workstation-device-missing' ([string] $rules.refusals.device_missing).Replace('{name}', $name).Replace('{minutes}', [string] $rules.device_wait.cap_minutes)) }
        Write-StampLog ([string] $rules.lines.device_waiting).Replace('{waited}', ([math]::Floor($waited / 60)).ToString()).Replace('{cap}', [string] $rules.device_wait.cap_minutes)
        $Clock.Sleep($poll)
        $waited += $poll
    }
}

function Assert-DeviceGroupIsTheDesktops {
    # The device group is for the stamped desktop alone: everything in it gets the stamp's policies and programs. A member that
    # is not a device with the desktop's name (another device, a person, a group) refuses with the number; nothing is removed and
    # no name is written to the log. An earlier desktop's device has the same name and is no stranger: the check of the leftover
    # device decides about it. A group that can't be read refuses too: not knowing who is in it is not "nobody".
    # -Devices: the desktop's device when the caller has read it already.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)][hashtable] $V, [object[]] $Devices)
    $groupId = Get-RequiredValue -V $V -Key 'device_group_id'
    try {
        $members = @($Graph.ListGroupMembers($groupId) | Where-Object { $null -ne $_ } | ForEach-Object { [string] (Get-ReadbackField -Object $_ -Name 'id') })
        if ($members.Count -eq 0) { return }   # before the first build
        $own = @($(if ($Devices) { $Devices } else { Find-WorkstationDevices -Graph $Graph }) | ForEach-Object { [string] (Get-ReadbackField -Object $_ -Name 'id') })
        $others = @($members | Where-Object { $_ -notin $own }).Count
    } catch { throw (New-Refusal 'workstation-group-unread' ([string] (Get-WorkstationRules).refusals.group_unread).Replace('{cause}', $_.Exception.Message)) }
    if ($others -gt 0) { throw (New-Refusal 'workstation-group-others' ([string] (Get-WorkstationRules).refusals.group_others).Replace('{count}', [string] $others)) }
}

function Add-WorkstationDeviceToGroup {
    # The device into the device group, if it is not there: POST /groups/{id}/members/$ref with the device's DIRECTORY
    # object id, under the operator's sign-in (the bootstrap client). Read back through the stamp identity. Returns @{ written }.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][string] $GroupId, [Parameter(Mandatory)][string] $DeviceObjectId)
    $rules = Get-WorkstationRules
    if (-not (Test-Guid $GroupId)) { throw (New-Refusal 'values-invalid' 'refused: the values file''s device_group_id is not a GUID') }
    if (-not (Test-Guid $DeviceObjectId)) { throw (New-Refusal 'response-shape' 'refused: the device''s directory object id is not a GUID') }
    $read = { @($Clients.graph.ListGroupMembers($GroupId) | Where-Object { $null -ne $_ } | ForEach-Object { [string] (Get-ReadbackField -Object $_ -Name 'id') }) }
    $members = @(& $read)
    $written = 0
    if (@($members | Where-Object { $_ -ieq $DeviceObjectId }).Count -gt 0) { Write-StampLog ([string] $rules.lines.group_already) }
    else {
        $url = ([string] $rules.group_member.add_url).Replace('{group_id}', $GroupId.ToLowerInvariant())
        $body = [ordered]@{ '@odata.id' = ([string] $rules.group_member.directory_object_url).Replace('{id}', $DeviceObjectId.ToLowerInvariant()) } | ConvertTo-Json -Compress
        try { $null = $Clients.bootstrap.Invoke('POST', $url, $body); $written = 1 }
        catch {
            # The listing can lag behind a member that is already there: Graph then answers 400 with the data text. That ONE answer
            # is "already a member": the read-back below decides. Anything else is the refusal it was.
            $ex = $_.Exception
            while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if (-not ($ex -is [StampRefusal]) -or [string] $ex.Reason -cne 'http-400' -or -not $ex.Message.Contains([string] $rules.group_member.already_member_text)) { throw }
        }
        $attempts = [int] $rules.group_member.readback.attempts
        for ($i = 1; $i -le $attempts; $i++) {
            $members = @(& $read)
            if (@($members | Where-Object { $_ -ieq $DeviceObjectId }).Count -gt 0) { break }
            if ($i -lt $attempts) { $Clients.clock.Sleep([int] $rules.group_member.readback.wait_seconds) }
        }
        if (@($members | Where-Object { $_ -ieq $DeviceObjectId }).Count -eq 0) { throw (New-Refusal 'workstation-group-readback' ([string] $rules.refusals.group_readback).Replace('{attempts}', [string] $attempts)) }
        Write-StampLog $(if ($written -eq 1) { [string] $rules.lines.group_added } else { [string] $rules.lines.group_already })
    }
    return [ordered]@{ written = $written }
}

function Get-StampIntunePolicies {
    # The stamp's own Intune policies, by their exact names: @{ compliance; catalog }, each a list of live rows.
    param([Parameter(Mandatory)] $Graph)
    return [ordered]@{
        compliance = @($Graph.ListCompliancePolicies() | Where-Object { $null -ne $_ -and (Test-StampPolicyName -Kind 'intune-compliance' -Name (Get-ReadbackField -Object $_ -Name 'displayName')) })
        catalog    = @($Graph.ListConfigurationPolicies() | Where-Object { $null -ne $_ -and (Test-StampPolicyName -Kind 'intune-catalog' -Name (Get-ReadbackField -Object $_ -Name 'name')) })
    }
}

function New-DeviceGroupTarget {
    # The one form of an Intune assignment's target the stamp ever writes: a group, with its type from data (stamp app uses it too).
    param([Parameter(Mandatory)][string] $GroupId)
    return @{ '@odata.type' = [string] (Get-StampData 'intune').assignment.target_type; groupId = $GroupId }
}

function Assert-StampIntunePoliciesThere {
    # Every Intune policy that data names is in Intune's lists, before anything is assigned or recorded. A new policy can be
    # missing from the list for a moment after it was made, so the lists are read again (data policies_wait). Still missing:
    # refused by name. What was found is never taken for all there is.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Clock)
    $rules = Get-WorkstationRules
    $want = @(Get-StampDisplayNames | Where-Object { $_.kind -cin 'intune-compliance', 'intune-catalog' })
    for ($read = 1; ; $read++) {
        $have = Get-StampIntunePolicies -Graph $Graph
        $names = @{ 'intune-compliance' = @($have.compliance | ForEach-Object { [string] (Get-ReadbackField -Object $_ -Name 'displayName') }); 'intune-catalog' = @($have.catalog | ForEach-Object { [string] (Get-ReadbackField -Object $_ -Name 'name') }) }
        $missing = @($want | Where-Object { $names[[string] $_.kind] -cnotcontains [string] $_.name } | ForEach-Object { [string] $_.name })
        if ($missing.Count -eq 0) { return }
        if ($read -ge [int] $rules.policies_wait.attempts) { throw (New-Refusal 'workstation-policies-missing' ([string] $rules.refusals.policies_missing).Replace('{names}', ($missing -join ', '))) }
        $Clock.Sleep([int] $rules.policies_wait.wait_seconds)
    }
}

function Set-StampIntuneAssignments {
    # The ONE place the stamp's Intune policies are assigned to the device group (the one body, target type from data):
    # stamp workstation and stamp enforce both call it. -SkipAssigned leaves a policy that already reads assigned to exactly
    # this group alone, so a second run writes nothing. Returns @{ total; written }. The caller reads the assignments back.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)][string] $GroupId, [switch] $SkipAssigned)
    $targetType = [string] (Get-StampData 'intune').assignment.target_type
    $body = @{ assignments = @(@{ target = (New-DeviceGroupTarget -GroupId $GroupId) }) }
    $policies = Get-StampIntunePolicies -Graph $Graph
    $written = 0
    foreach ($p in @($policies.compliance)) {
        if ($SkipAssigned -and (Test-IntuneAssignments -Assignments (Get-ReadbackField -Object $p -Name 'assignments') -AssignedGroupId $GroupId -TargetType $targetType)) { continue }
        $null = $Graph.AssignCompliancePolicy([string] (Get-ReadbackField -Object $p -Name 'id'), $body); $written++
    }
    foreach ($p in @($policies.catalog)) {
        if ($SkipAssigned -and (Test-IntuneAssignments -Assignments (Get-ReadbackField -Object $p -Name 'assignments') -AssignedGroupId $GroupId -TargetType $targetType)) { continue }
        $null = $Graph.AssignConfigurationPolicy([string] (Get-ReadbackField -Object $p -Name 'id'), $body); $written++
    }
    return [ordered]@{ total = (@($policies.compliance).Count + @($policies.catalog).Count); written = $written }
}

function Get-ComplianceOverrides {
    param([Parameter(Mandatory)][hashtable] $V)
    if ($V.ContainsKey('intune_compliance_values') -and $null -ne $V['intune_compliance_values']) { return [hashtable] $V['intune_compliance_values'] }
    return @{}
}

function Assert-IntuneReadback {
    # After Invoke-IntuneReadback, for stamp workstation and stamp enforce. Two different faults, two refusals: a SETTING that is
    # not as data says (assigning again never helps, so it says what does, and names the settings), or a policy that does not
    # read back assigned. A wrong setting is said first. -Tail: what the caller adds (enforce: Security Defaults stays as it is).
    param([Parameter(Mandatory)] $Readback, [Parameter(Mandatory)][AllowEmptyCollection()] $WrongSettings, [string] $Tail = '')
    if ([int] $Readback.counts.intune_policies_not_ok -eq 0) { return }
    $text = (Get-WorkstationRules).refusals
    if (@($WrongSettings).Count -gt 0) { throw (New-Refusal 'intune-settings-readback' ((([string] $text.settings_readback).Replace('{count}', [string] @($WrongSettings).Count).Replace('{settings}', (@($WrongSettings) -join ', '))) + $Tail)) }
    throw (New-Refusal 'intune-assign-readback' (([string] $text.assign_readback).Replace('{count}', [string] $Readback.counts.intune_policies_not_ok) + $Tail))
}

function Invoke-StampWorkstation {
    <#
      .SYNOPSIS
      stamp workstation, and the last step of stamp apply. The device first (waited for, never guessed), then the group
      (the operator's sign-in), THEN the assignment (the stamp identity) and its read-back, then the record. Refuses by name.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current, [Parameter(Mandatory)][string] $StateDir)
    $rules = Get-WorkstationRules
    if ($null -eq $Current) { throw (New-Refusal 'nothing-stamped' ([string] $rules.refusals.nothing_stamped)) }
    if ($Current.Contains('state') -and [string] $Current.state -ne 'applied') { throw (New-Refusal 'apply-incomplete' ([string] $rules.refusals.not_applied).Replace('{state}', [string] $Current.state)) }
    $groupId = Get-RequiredValue -V $V -Key 'device_group_id'
    Assert-StampIntunePoliciesThere -Graph $Clients.graph -Clock $Clients.clock
    $device = Wait-WorkstationDevice -Graph $Clients.graph -Clock $Clients.clock
    Assert-DeviceGroupIsTheDesktops -Graph $Clients.graph -V $V -Devices $device
    $null = Add-WorkstationDeviceToGroup -Clients $Clients -GroupId $groupId -DeviceObjectId ([string] (Get-ReadbackField -Object $device -Name 'id'))
    $set = Set-StampIntuneAssignments -Graph $Clients.graph -GroupId $groupId -SkipAssigned
    $wrong = [System.Collections.Generic.List[string]]::new()
    Invoke-IntuneReadback -Graph $Clients.graph -Readback $Readback -ComplianceOverrides (Get-ComplianceOverrides -V $V) -AssignedGroupId $groupId -ProfileName ([string] $V.profile) -WrongSettings $wrong
    Assert-IntuneReadback -Readback $Readback -WrongSettings $wrong
    $Readback.counts.intune_policies_assigned = [int] $set.total
    $line = if ([int] $set.written -eq 0) { [string] $rules.lines.policies_already } else { [string] $rules.lines.policies_assigned }
    Write-StampLog $line.Replace('{count}', [string] $set.total)
    $Current[[string] $rules.record_key] = $true
    Write-JsonFile -Path (Join-Path $StateDir 'current.json') -Value $Current
    Write-StampLog ([string] $rules.lines.done)
}

function Invoke-WorkstationAfterApply {
    # The last step of stamp apply: after the record says applied, with the state account closed. If it stops, the desktop
    # still works: the data line says so and what to run, and the run ends as a named refusal (exit code 2).
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir)
    $current = Read-JsonFile (Join-Path $StateDir 'current.json')
    # stamp.ps1 -Progress: every resource is done by now and this step can wait for minutes, so it says that it has started.
    $progress = (Get-StampData 'terraform').progress
    Write-StampProgress -Kind ([string] $progress.stage_kind) -Id ([string] $progress.workstation_stage) -State started
    $lock = $null
    try {
        $lock = Lock-StateAccount -Account $Account -StateDir $StateDir   # a stop or another run must not start under it
        Invoke-StampWorkstation -Clients $Clients -V $V -Readback $Readback -Current $current -StateDir $StateDir
    } catch {
        Write-StampLog ([string] (Get-WorkstationRules).lines.after_apply_stopped)
        $ex = $_.Exception
        while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
        # Another run took the lock between the build and this step: the build is done, so the name says that, not "wait".
        if ($ex -is [StampRefusal] -and [string] $ex.Reason -cne 'state-run-in-progress') { throw $ex }
        throw (New-Refusal 'workstation-stopped' "refused: the workstation step stopped: $($ex.Message)")
    } finally { if ($null -ne $lock) { $lock.Dispose() } }
}

function Invoke-WorkstationReadback {
    # stamp readback, once something is stamped: the redirections, the disk, and (when the record says the policies are on
    # the desktop) the device in its group. Each read is the live object; a read that finds nothing is MISSING.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current)
    if ($null -eq $Current -or -not $V.ContainsKey('resource_group_name')) { return }
    $ids = Find-StampAvdResources -Arm $Clients.arm -V $V
    Invoke-RedirectionsReadback -Arm $Clients.arm -HostPoolId $ids.host_pool -Readback $Readback
    Invoke-DiskReadback -Arm $Clients.arm -VmId $ids.virtual_machine -Readback $Readback
    if (Test-WorkstationAssigned -Current $Current) {
        $groupId = Get-RequiredValue -V $V -Key 'device_group_id'
        $devices = @(Find-WorkstationDevices -Graph $Clients.graph)
        $in = $false
        if ($devices.Count -eq 1) {
            $id = [string] (Get-ReadbackField -Object $devices[0] -Name 'id')
            $in = @($Clients.graph.ListGroupMembers($groupId) | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'id') -ieq $id }).Count -gt 0
        }
        $Readback.objects += , ([ordered]@{ id = $groupId; type = 'device-group-member'; state = $(if ($in) { 'OK' } else { 'MISSING' }) })
        Write-StampLog "read-back device group: $($devices.Count) device(s) carry the desktop's name; the desktop's device is $(if ($in) { 'a member' } else { 'NOT a member' })"
    }
}

# ---- stamp status: three rows ---------------------------------------------------------------------------------------

function Get-RedirectionsRow {
    param([Parameter(Mandatory)] $Arm, [AllowNull()][string] $HostPoolId, [AllowNull()][string] $ListFailure, [Parameter(Mandatory)][datetime] $ReadUtc)
    $rules = Get-ConnectRules
    $words = $rules.card.redirections
    if ($ListFailure) { return (New-CardRow -Id 'redirections' -Value $null -Text $null -Reason $ListFailure -ReadUtc $ReadUtc) }
    if (-not $HostPoolId) { return (New-CardRow -Id 'redirections' -Value $null -Text $null -Reason ([string] $rules.card.reasons.host_pool_missing) -ReadUtc $ReadUtc) }
    try { $live = $Arm.GetHostPoolRdpProperties($HostPoolId) } catch { return (New-CardRow -Id 'redirections' -Value $null -Text $null -Reason (Get-ReadFailure -ErrorRecord $_) -ReadUtc $ReadUtc) }
    if ($null -eq $live) { return (New-CardRow -Id 'redirections' -Value $null -Text $null -Reason ([string] $rules.card.reasons.host_pool_missing) -ReadUtc $ReadUtc) }
    $c = Compare-RdpProperties -Live ([string] $live)
    $max = [int] $words.text_max
    if (-not $c.ok) {
        $names = @(Get-RdpPropertyWords -Names (@($c.missing) + @($c.different) + @($c.unexpected)))
        $text = ([string] $words.changed.text).Replace('{names}', ($names -join ', '))
        if ($text.Length -gt $max) { $text = ([string] $words.changed.text).Replace('{names}', ([string] $words.changed.many).Replace('{count}', [string] $names.Count)) }
        return (New-CardRow -Id 'redirections' -Value ([string] $words.changed.value) -Text $text -Reason $null -ReadUtc $ReadUtc)
    }
    $unsent = @((Get-RdpPropertyRules).unsent)
    if ($unsent.Count -gt 0) {
        $open = @($unsent | Where-Object { [string] $_.unsent_effect -eq 'open' } | ForEach-Object { [string] $_.what })
        $unknown = @($unsent | Where-Object { [string] $_.unsent_effect -ne 'open' } | ForEach-Object { [string] $_.what })
        $parts = @()
        if ($open.Count -gt 0) { $parts += ([string] $words.open.open_part).Replace('{names}', ($open -join ', ')) }
        if ($unknown.Count -gt 0) { $parts += ([string] $words.open.unknown_part).Replace('{names}', ($unknown -join ', ')) }
        return (New-CardRow -Id 'redirections' -Value ([string] $words.open.value) -Text (([string] $words.open.text).Replace('{parts}', ($parts -join ' '))) -Reason $null -ReadUtc $ReadUtc)
    }
    return (New-CardRow -Id 'redirections' -Value ([string] $words.closed.value) -Text ([string] $words.closed.text) -Reason $null -ReadUtc $ReadUtc)
}

function Get-DiskRow {
    param([Parameter(Mandatory)] $Arm, [AllowNull()][string] $VmId, [AllowNull()][string] $ListFailure, [Parameter(Mandatory)][datetime] $ReadUtc)
    $rules = Get-ConnectRules
    if ($ListFailure) { return (New-CardRow -Id 'disk' -Value $null -Text $null -Reason $ListFailure -ReadUtc $ReadUtc) }
    if (-not $VmId) { return (New-CardRow -Id 'disk' -Value $null -Text $null -Reason ([string] $rules.card.reasons.vm_missing) -ReadUtc $ReadUtc) }
    try { $vm = $Arm.GetVirtualMachine($VmId) } catch { return (New-CardRow -Id 'disk' -Value $null -Text $null -Reason (Get-ReadFailure -ErrorRecord $_) -ReadUtc $ReadUtc) }
    if ($null -eq $vm) { return (New-CardRow -Id 'disk' -Value $null -Text $null -Reason ([string] $rules.card.reasons.vm_missing) -ReadUtc $ReadUtc) }
    $w = if ([bool] $vm.encryption_at_host) { $rules.card.disk.on } else { $rules.card.disk.off }
    return (New-CardRow -Id 'disk' -Value ([string] $w.value) -Text ([string] $w.text) -Reason $null -ReadUtc $ReadUtc)
}

function Get-PoliciesRow {
    # On: the desktop's one device is in the device group AND every stamped Intune policy reads assigned to that group.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][datetime] $ReadUtc)
    $rules = Get-ConnectRules
    $words = $rules.card.policies
    try {
        $groupId = [string] $(if ($V.ContainsKey('device_group_id')) { $V['device_group_id'] } else { '' })
        if (-not (Test-Guid $groupId)) { return (New-CardRow -Id 'policies' -Value $null -Text $null -Reason ([string] $rules.card.reasons.device_group_missing) -ReadUtc $ReadUtc) }
        $policies = Get-StampIntunePolicies -Graph $Graph
        $all = @($policies.compliance) + @($policies.catalog)
        if ($all.Count -eq 0) { return (New-CardRow -Id 'policies' -Value $null -Text $null -Reason ([string] $rules.card.reasons.compliance_policy_missing) -ReadUtc $ReadUtc) }
        $targetType = [string] (Get-StampData 'intune').assignment.target_type
        $assigned = @($all | Where-Object { Test-IntuneAssignments -Assignments (Get-ReadbackField -Object $_ -Name 'assignments') -AssignedGroupId $groupId -TargetType $targetType }).Count
        $devices = @(Find-WorkstationDevices -Graph $Graph)
        if ($devices.Count -gt 1) { return (New-CardRow -Id 'policies' -Value $null -Text $null -Reason ([string] $rules.card.reasons.device_ambiguous) -ReadUtc $ReadUtc) }
        $in = $false
        if ($devices.Count -eq 1) {
            $id = [string] (Get-ReadbackField -Object $devices[0] -Name 'id')
            $in = @($Graph.ListGroupMembers($groupId) | Where-Object { $null -ne $_ -and [string] (Get-ReadbackField -Object $_ -Name 'id') -ieq $id }).Count -gt 0
        }
        $w = if ($in -and $assigned -eq $all.Count) { $words.on } else { $words.not_on }
        return (New-CardRow -Id 'policies' -Value ([string] $w.value) -Text (([string] $w.text).Replace('{assigned}', [string] $assigned).Replace('{total}', [string] $all.Count)) -Reason $null -ReadUtc $ReadUtc)
    } catch { return (New-CardRow -Id 'policies' -Value $null -Text $null -Reason (Get-ReadFailure -ErrorRecord $_) -ReadUtc $ReadUtc) }
}

function Get-WorkstationRows {
    # The three rows stamp status adds after its own: redirections, disk, policies. Each read is caught on its own.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [AllowNull()] $Ids, [AllowNull()][string] $ListFailure)
    $hostPool = if ($null -ne $Ids) { [string] $Ids.host_pool } else { '' }
    $vm = if ($null -ne $Ids) { [string] $Ids.virtual_machine } else { '' }
    $rows = @()
    $rows += , (Get-RedirectionsRow -Arm $Clients.arm -HostPoolId $hostPool -ListFailure $ListFailure -ReadUtc ($Clients.clock.Now()))
    $rows += , (Get-DiskRow -Arm $Clients.arm -VmId $vm -ListFailure $ListFailure -ReadUtc ($Clients.clock.Now()))
    $rows += , (Get-PoliciesRow -Graph $Clients.graph -V $V -ReadUtc ($Clients.clock.Now()))
    return @($rows)
}
