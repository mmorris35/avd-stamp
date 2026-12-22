# stamp bootstrap, the state location and the groups (J10b; design v1m sections 3.2, 3.4, 5). Under the OPERATOR's delegated
# sign-in through the one bootstrap client (lib/identity/BootstrapClient.ps1): the STATE resource group (its own group, values
# state_resource_group_name, never the stamp's resource_group_name), the hardened state storage account in it, blob versioning,
# the two containers, the data-plane role for the stamp service principal and the operator; then the stamp-admin and device
# security groups, the operator a member of stamp-admin. Before those, the subscription's resource providers and the stamp's own
# (empty) resource group, which the identity's roles are scoped to. Every setting is data/bootstrap.json state and groups (each with its
# Learn page); the container names come from data/terraform.json and data/singletons.json (one owner each) and
# publicNetworkAccess from data/state-firewall.json. Nothing here is in Terraform state: undo never touches any of it and
# verify-clean names it as kept (lib/undo/Undo.ps1). Idempotent: what exists is read back and compared, what is missing is
# completed; an account that exists with a setting that differs from data REFUSES by name (never silently changed).
#
# What this file reads, and who can edit it (rule 7):
#   data/bootstrap.json, data/terraform.json, data/singletons.json, data/state-firewall.json, data/live-clients.json   reviewed pull request only
#   the operator's values file (subscription_id, state_resource_group_name, state_storage_account, location)   the operator
#   Graph /me, /groups; ARM resourceGroups, storageAccounts, blobServices, containers, roleAssignments   the tenant, under the operator's delegated token
Set-StrictMode -Version Latest

function Get-OperatorObjectId {
    # GET /me?$select=id under the operator's delegated token: the object id the role assignment and the group membership name.
    param([Parameter(Mandatory)] $Client)
    $me = $Client.Invoke('GET', "$script:BootstrapGraph/me?`$select=id", $null)
    $id = [string] (Get-LiveField $me 'id')
    if (-not (Test-Guid $id)) { throw (New-Refusal 'bootstrap-operator-unreadable' 'refused: GET /me returned no object id for the signed-in operator') }
    return $id
}

function Get-StateScopes {
    param([Parameter(Mandatory)][string] $SubscriptionId, [Parameter(Mandatory)][string] $StateResourceGroup)
    $sub = "/subscriptions/$($SubscriptionId.ToLowerInvariant())"
    return [ordered]@{ subscription = $sub; group = "$sub/resourcegroups/$($StateResourceGroup.ToLowerInvariant())" }
}

function Test-ScopeCovers {
    # Whether a role assignment at $AssignmentScope applies at $Target: the root, a management group (inherited by the
    # subscription), the subscription itself or the target scope.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $AssignmentScope, [Parameter(Mandatory)][string] $Target)
    $a = $AssignmentScope.TrimEnd('/').ToLowerInvariant()
    $t = $Target.TrimEnd('/').ToLowerInvariant()
    return ($a -eq '' -or $a.StartsWith('/providers/microsoft.management/', [System.StringComparison]::Ordinal) -or $t -eq $a -or $t.StartsWith("$a/", [System.StringComparison]::Ordinal))
}

function Assert-OperatorCanAssignRoles {
    # N1: before any write, the operator holds Owner or User Access Administrator (data/bootstrap.json state.operator_roles) on
    # the subscription, above it, or on the state resource group; the role assignments bootstrap makes need one of them.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $SubscriptionId, [Parameter(Mandatory)][string] $StateResourceGroup, [Parameter(Mandatory)][string] $OperatorId)
    $roles = $Rules.state.operator_roles
    $scopes = Get-StateScopes -SubscriptionId $SubscriptionId -StateResourceGroup $StateResourceGroup
    $rows = @($Client.List("$script:BootstrapArm$($scopes.subscription)/providers/Microsoft.Authorization/roleAssignments?api-version=$($Rules.state.data_role.api_version)&`$filter=assignedTo('$OperatorId')") | Where-Object { $null -ne $_ })
    $held = @(foreach ($a in $rows) {
            $def = ((Get-RoleAssignmentDefinitionId -Assignment $a) -split '/')[-1]
            if (-not $roles.role_definition_ids.ContainsKey($def)) { continue }
            $scope = [string] (Get-LiveField (Get-LiveField $a 'properties') 'scope')
            if ((Test-ScopeCovers -AssignmentScope $scope -Target $scopes.subscription) -or (Test-ScopeCovers -AssignmentScope $scope -Target $scopes.group)) { [string] $roles.role_definition_ids[$def] }
        }) | Sort-Object -Unique
    if (@($held).Count -eq 0) {
        $names = @($roles.role_definition_ids.Values) -join ' or '
        throw (New-Refusal 'bootstrap-operator-cannot-assign' "refused: the signed-in operator holds neither $names on subscription $SubscriptionId (or above it) nor on resource group '$StateResourceGroup' ($($rows.Count) role assignment(s) read); the role assignments bootstrap makes need one (data/bootstrap.json state.operator_roles). Nothing was created")
    }
    Write-StampLog "operator: holds $(@($held) -join ', ') (the role assignments can be made)"
    return @($held)
}

function Read-ResourceProviders {
    # The READ half: the data-listed resource providers not registered on the subscription (data/bootstrap.json
    # resource_providers), before any write. Callers wrap the result in @().
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $SubscriptionId)
    $rp = $Rules.resource_providers
    $missing = @(foreach ($ns in @($rp.namespaces.Keys)) {
            $read = $Client.Invoke('GET', "$script:BootstrapArm/subscriptions/$SubscriptionId/providers/$ns`?api-version=$($rp.api_version)", $null)
            if ([string] (Get-LiveField $read 'registrationState') -ne [string] $rp.registered_state) { [string] $ns }
        })
    Write-StampLog "resource providers: $($rp.namespaces.Count - $missing.Count) of $($rp.namespaces.Count) registered$(if ($missing.Count -gt 0) { "; to register: $($missing -join ', ')" })"
    return $missing
}

function Complete-ResourceProviders {
    # The WRITE half: registers what Read-ResourceProviders found missing and waits until each reads registered. Returns the writes.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Clock, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Missing, [Parameter(Mandatory)][string] $SubscriptionId)
    $rp = $Rules.resource_providers
    $base = "$script:BootstrapArm/subscriptions/$SubscriptionId/providers"
    foreach ($ns in $Missing) { $null = $Client.Invoke('POST', "$base/$ns/register?api-version=$($rp.api_version)", $null) }
    $waiting = @($Missing)
    for ($i = 1; $waiting.Count -gt 0; $i++) {
        $waiting = @($waiting | Where-Object { [string] (Get-LiveField ($Client.Invoke('GET', "$base/$_`?api-version=$($rp.api_version)", $null)) 'registrationState') -ne [string] $rp.registered_state })
        if ($waiting.Count -eq 0) { break }
        if ($i -ge [int] $rp.poll.attempts) { throw (New-Refusal 'bootstrap-provider-registration' "refused: $($waiting -join ', ') did not read $($rp.registered_state) after $i read(s); run bootstrap again, it goes on from here") }
        Write-StampLog "resource providers: waiting for $($waiting -join ', ') ($i of $($rp.poll.attempts))"
        $Clock.Sleep([int] $rp.poll.wait_seconds)
    }
    if ($Missing.Count -gt 0) { Write-StampLog "resource providers: $($Missing -join ', ') registered" }
    return $Missing.Count
}

function Get-StampGroupTagKey { return [string] (Get-StampData 'gates').verify_clean.tag_key }

function Complete-StampResourceGroup {
    # The stamp's resource group (data/bootstrap.json stamp_resource_group), created empty and tagged when Read-StateLocation did
    # not find it, BEFORE the identity plan assigns roles on it. Returns the writes.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)] $Snapshot, [Parameter(Mandatory)][string] $SubscriptionId, [Parameter(Mandatory)] $Readback)
    $name = [string] $Snapshot.stamp_group
    $writes = 0
    if (-not $Snapshot.stamp_group_exists) {
        $body = [ordered]@{ location = [string] $Snapshot.location; tags = [ordered]@{ (Get-StampGroupTagKey) = $name } }
        $null = $Client.Invoke('PUT', "$script:BootstrapArm/subscriptions/$SubscriptionId/resourcegroups/$name`?api-version=$($Rules.state.resource_group.api_version)", ($body | ConvertTo-Json -Compress))
        $writes = 1
        Write-StampLog "stamp: resource group '$name' created empty ($($Snapshot.location))"
    }
    $Readback.objects = @($Readback.objects) + @([ordered]@{ id = $name; type = 'stamp-resource-group'; state = $(if ($writes -gt 0) { 'created' } else { 'OK' }) })
    return $writes
}

function Get-StateContainerNames {
    # The two containers, each named by its owner: the Terraform state container (data/terraform.json backend) and the
    # prior-records container (data/singletons.json record).
    return [ordered]@{ state = [string] (Get-StampData 'terraform').backend.config_fixed.container_name; prior = [string] (Get-StampData 'singletons').record.container }
}

function Get-StateAccountExpected {
    # {property path -> value} the account must read back: data/bootstrap.json state.account.properties plus publicNetworkAccess
    # from data/state-firewall.json public_network_access_between_runs (the per-run firewall owns that value).
    param([Parameter(Mandatory)] $Rules)
    $want = [ordered]@{}
    foreach ($k in @($Rules.state.account.properties.Keys)) { $want[[string] $k] = $Rules.state.account.properties[$k].value }
    $want['publicNetworkAccess'] = [string] (Get-StampData 'state-firewall').public_network_access_between_runs
    return $want
}

function Get-FieldPath {
    param([AllowNull()] $Object, [Parameter(Mandatory)][string] $Path)
    foreach ($seg in ($Path -split '\.')) { if ($null -eq $Object) { return $null }; $Object = Get-LiveField $Object $seg }
    return $Object
}

function Compare-DataProperties {
    # The property paths whose read value differs from the data value, as "path is 'got' (data: 'want')". Empty when all match.
    param([AllowNull()] $Properties, [Parameter(Mandatory)] $Want)
    $diff = @()
    foreach ($k in @($Want.Keys)) {
        $got = Get-FieldPath -Object $Properties -Path ([string] $k)
        if ([string] $got -ne [string] $Want[$k]) { $diff += "$k is '$got' (data: '$($Want[$k])')" }
    }
    return @($diff)
}

function New-StateAccountBody {
    # The create body: the data settings as nested properties, ipRules empty (the per-run firewall adds and removes rules).
    param([Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $Location, [Parameter(Mandatory)] $Want)
    $props = [ordered]@{}
    foreach ($k in @($Want.Keys)) {
        $segs = @(([string] $k) -split '\.')
        if ($segs.Count -eq 1) { $props[$segs[0]] = $Want[$k]; continue }
        if (-not $props.Contains($segs[0])) { $props[$segs[0]] = [ordered]@{} }
        $props[$segs[0]][$segs[1]] = $Want[$k]
    }
    if (-not $props.Contains('networkAcls')) { $props['networkAcls'] = [ordered]@{} }
    $props['networkAcls']['ipRules'] = @()
    return [ordered]@{ location = $Location; sku = [ordered]@{ name = [string] $Rules.state.account.sku.name }; kind = [string] $Rules.state.account.kind; properties = $props }
}

function Get-RoleAssignmentsHeld {
    # Whether $Held carries $RoleId for $PrincipalId at a scope covering $Scope.
    param([Parameter(Mandatory)] $Held, [Parameter(Mandatory)][string] $RoleId, [Parameter(Mandatory)][string] $PrincipalId, [Parameter(Mandatory)][string] $Scope)
    return @($Held | Where-Object {
            $p = Get-LiveField $_ 'properties'
            ((Get-RoleAssignmentDefinitionId -Assignment $_) -split '/')[-1] -eq $RoleId.ToLowerInvariant() -and [string] (Get-LiveField $p 'principalId') -ieq $PrincipalId -and (Test-ScopeCovers -AssignmentScope ([string] (Get-LiveField $p 'scope')) -Target $Scope)
        }).Count -gt 0
}

function Read-StateLocation {
    <#
      .SYNOPSIS
      Check 1, the READ half, before any write: the stamp group (exists or not; one without the stamp's tag refuses), the state group (exists or not), the state account (absent, or present with
      every data setting; a difference or an account outside the state group refuses by name here, with nothing written), the
      blob service, the containers held and the role assignments held. Returns the snapshot Complete-StateLocation completes.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][string] $SubscriptionId)
    $st = $Rules.state
    $rg = Get-BootstrapRequiredValue -V $V -Key ([string] $st.values_keys.resource_group)
    $account = Test-StorageAccountName (Get-BootstrapRequiredValue -V $V -Key ([string] $st.values_keys.account))
    $location = Get-BootstrapRequiredValue -V $V -Key ([string] $st.values_keys.location)
    $stampGroup = Get-BootstrapRequiredValue -V $V -Key 'resource_group_name'
    foreach ($n in $rg, $stampGroup) { if ($n -notmatch '^[-\w\.\(\)]{1,90}$') { throw (New-Refusal 'resource-group-shape' "refused: '$n' is not a resource group name") } }
    $subUrl = "$script:BootstrapArm/subscriptions/$SubscriptionId"
    $rgUrl = "$subUrl/resourcegroups/$rg"
    $accountUrl = "$rgUrl/providers/Microsoft.Storage/storageAccounts/$account"
    $snap = [ordered]@{
        resource_group = $rg; account = $account; location = $location
        rg_url = $rgUrl; rg_api = "api-version=$($st.resource_group.api_version)"
        account_url = $accountUrl; account_api = "api-version=$($st.account.api_version)"
        account_scope = $accountUrl.Replace($script:BootstrapArm, '')
        service_url = "$accountUrl/blobServices/default?api-version=$($st.blob_service.api_version)"
        containers_url = "$accountUrl/blobServices/default/containers"; containers_api = "api-version=$($st.containers.api_version)"
        roles_url = "$accountUrl/providers/Microsoft.Authorization/roleAssignments"; roles_api = "api-version=$($st.data_role.api_version)"
        want = (Get-StateAccountExpected -Rules $Rules)
        service_want = [ordered]@{}
        container_names = (Get-StateContainerNames)
        stamp_group = $stampGroup; stamp_group_exists = $false
        group_exists = $false; account_existed = $false; service_differs = $false
        containers_held = @(); roles_held = @()
    }
    foreach ($k in @($st.blob_service.properties.Keys)) { $snap.service_want[[string] $k] = $st.blob_service.properties[$k].value }

    # The stamp group: created here when missing, adopted only when it carries the stamp's tag.
    $groups = @($Client.List("$subUrl/resourcegroups?$($snap.rg_api)") | Where-Object { $null -ne $_ })
    $held = @($groups | Where-Object { [string] (Get-LiveField $_ 'name') -ieq $stampGroup })
    if ($held.Count -gt 0) {
        $tagKey = Get-StampGroupTagKey
        if ($null -eq (Get-LiveField (Get-LiveField $held[0] 'tags') $tagKey)) { throw (New-Refusal 'bootstrap-stamp-group-not-ours' "refused: resource group '$stampGroup' already exists without the '$tagKey' tag; the stamp identity gets Contributor on this group, so bootstrap never adopts one it did not make. Name another resource_group_name, or add the tag if the group is meant for the stamp. Nothing was written") }
        $snap.stamp_group_exists = $true
    }
    Write-StampLog "stamp: resource group '$stampGroup' $(if ($snap.stamp_group_exists) { 'found' } else { 'missing (created after the reads)' })"

    # The state group: its own group, owned by bootstrap only.
    $snap.group_exists = @($groups | Where-Object { [string] (Get-LiveField $_ 'name') -ieq $rg }).Count -gt 0
    Write-StampLog "state: resource group '$rg' $(if ($snap.group_exists) { 'found' } else { 'missing (created after the reads)' })"

    # The account: a globally unique name, so the subscription listing finds it wherever it is (data/live-clients.json
    # arm.storage_accounts.list, the same read the Storage client makes). One in another group is never adopted.
    $sa = (Get-LiveClientRules).arm.storage_accounts
    $accounts = @($Client.List("$script:BootstrapArm$(([string] $sa.list.path).Replace('{subscription_id}', $SubscriptionId))?api-version=$($sa.list.api_version)") | Where-Object { $null -ne $_ })
    $found = @($accounts | Where-Object { [string] (Get-LiveField $_ 'name') -ceq $account })
    if ($found.Count -gt 1) { throw (New-Refusal 'bootstrap-state-account-ambiguous' "refused: $($found.Count) storage accounts named '$account' listed in subscription $SubscriptionId") }
    if ($found.Count -eq 0) { Write-StampLog "state: storage account '$account' missing (created after the reads)"; return $snap }
    $heldId = ([string] (Get-LiveField $found[0] 'id')).TrimEnd('/')
    if ($heldId -ine $snap.account_scope) { throw (New-Refusal 'bootstrap-state-account-elsewhere' "refused: storage account '$account' exists outside resource group '$rg'; the state account lives in the state group only, and bootstrap never adopts or moves one") }
    $snap.account_existed = $true
    $read = $Client.Invoke('GET', "$accountUrl`?$($snap.account_api)", $null)
    $diff = @(Compare-DataProperties -Properties (Get-LiveField $read 'properties') -Want $snap.want)
    $diff += @(Compare-DataProperties -Properties (Get-LiveField ($Client.Invoke('GET', $snap.service_url, $null)) 'properties') -Want $snap.service_want)
    if ($diff.Count -gt 0) { throw (New-Refusal 'bootstrap-state-account-differs' "refused: storage account '$account' already exists and $($diff.Count) setting(s) differ from data/bootstrap.json state: $($diff -join '; '). Bootstrap never changes an account someone else configured; nothing was written") }
    $snap.containers_held = @($Client.List("$($snap.containers_url)?$($snap.containers_api)") | Where-Object { $null -ne $_ } | ForEach-Object { [string] (Get-LiveField $_ 'name') })
    $snap.roles_held = @($Client.List("$($snap.roles_url)?$($snap.roles_api)&`$filter=atScope()") | Where-Object { $null -ne $_ })
    Write-StampLog "state: storage account '$account' found in '$rg' with every data setting in place ($($snap.want.Count + $snap.service_want.Count) compared); $($snap.containers_held.Count) container(s), $($snap.roles_held.Count) role assignment(s) at its scope"
    return $snap
}

function Complete-StateLocation {
    <#
      .SYNOPSIS
      Check 1, the WRITE half: creates what Read-StateLocation found missing (the group, the account and its blob versioning,
      the containers, the data-plane role for the stamp service principal and the operator), then reads everything back.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Clock, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)] $Snapshot, [Parameter(Mandatory)][string] $SubscriptionId, [Parameter(Mandatory)][string] $StampPrincipalId, [Parameter(Mandatory)][string] $OperatorId, [Parameter(Mandatory)] $Readback)
    $st = $Rules.state
    $snap = $Snapshot
    $rg = [string] $snap.resource_group; $account = [string] $snap.account
    $writes = 0
    $rgState = 'OK'; $accountState = 'OK'
    if (-not $snap.group_exists) {
        $null = $Client.Invoke('PUT', "$($snap.rg_url)?$($snap.rg_api)", ([ordered]@{ location = [string] $snap.location } | ConvertTo-Json -Compress))
        $writes++; $rgState = 'created'
        Write-StampLog "state: resource group '$rg' created ($($snap.location))"
    }
    if (-not $snap.account_existed) {
        $null = $Client.Invoke('PUT', "$($snap.account_url)?$($snap.account_api)", ((New-StateAccountBody -Rules $Rules -Location ([string] $snap.location) -Want $snap.want) | ConvertTo-Json -Depth 8 -Compress))
        $writes++; $accountState = 'created'
        $poll = $st.account.provisioning_poll
        $ready = $false
        for ($i = 1; $i -le [int] $poll.attempts; $i++) {
            $read = $Client.Invoke('GET', "$($snap.account_url)?$($snap.account_api)", $null)
            if ([string] (Get-FieldPath -Object (Get-LiveField $read 'properties') -Path 'provisioningState') -eq [string] $poll.succeeded) { $ready = $true; break }
            $Clock.Sleep([int] $poll.wait_seconds)
        }
        if (-not $ready) { throw (New-Refusal 'bootstrap-state-account-provisioning' "refused: storage account '$account' did not reach $($poll.succeeded) in $($poll.attempts) read(s)") }
        Write-StampLog "state: storage account '$account' created in '$rg' ($($snap.want.Count) setting(s) from data)"
        # Blob versioning is off on a new account: set once here. (On an existing account a difference refused in the read.)
        if (@(Compare-DataProperties -Properties (Get-LiveField ($Client.Invoke('GET', $snap.service_url, $null)) 'properties') -Want $snap.service_want).Count -gt 0) {
            $null = $Client.Invoke('PUT', $snap.service_url, ([ordered]@{ properties = $snap.service_want } | ConvertTo-Json -Compress))
            $writes++
            Write-StampLog "state: blob service set ($(@($snap.service_want.Keys) -join ', '))"
        }
    }

    # The containers (completed on any run).
    foreach ($k in @($snap.container_names.Keys)) {
        $n = Test-BlobSegment ([string] $snap.container_names[$k]) "container ($k)"
        if (@($snap.containers_held) -ccontains $n) { continue }
        $null = $Client.Invoke('PUT', "$($snap.containers_url)/$n`?$($snap.containers_api)", ([ordered]@{ properties = [ordered]@{ publicAccess = [string] $st.containers.public_access } } | ConvertTo-Json -Compress))
        $writes++
        Write-StampLog "state: container '$n' created ($k)"
    }

    # The data-plane role on the account for the stamp service principal and the operator (completed on any run).
    $dr = $st.data_role
    $principals = [ordered]@{ stamp = $StampPrincipalId; operator = $OperatorId }
    foreach ($who in @($principals.Keys)) {
        if (Get-RoleAssignmentsHeld -Held @($snap.roles_held) -RoleId ([string] $dr.id) -PrincipalId $principals[$who] -Scope $snap.account_scope) { continue }
        $body = [ordered]@{ properties = [ordered]@{ roleDefinitionId = "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleDefinitions/$($dr.id)"; principalId = [string] $principals[$who]; principalType = [string] $dr.principals[$who] } }
        $null = $Client.Invoke('PUT', "$($snap.roles_url)/$([guid]::NewGuid().ToString())?$($snap.roles_api)", ($body | ConvertTo-Json -Compress))
        $writes++
        Write-StampLog "state: $($dr.name) assigned to the $who on '$account'"
    }

    # Read back everything: the account settings, the blob service, the containers, both role assignments.
    $final = $Client.Invoke('GET', "$($snap.account_url)?$($snap.account_api)", $null)
    $diff = @(Compare-DataProperties -Properties (Get-LiveField $final 'properties') -Want $snap.want)
    $diff += @(Compare-DataProperties -Properties (Get-LiveField ($Client.Invoke('GET', $snap.service_url, $null)) 'properties') -Want $snap.service_want)
    if ($diff.Count -gt 0) { throw (New-Refusal 'bootstrap-state-readback' "refused: storage account '$account' read back $($diff.Count) setting(s) that differ from data: $($diff -join '; ')") }
    $have = @($Client.List("$($snap.containers_url)?$($snap.containers_api)") | Where-Object { $null -ne $_ } | ForEach-Object { [string] (Get-LiveField $_ 'name') })
    $missing = @(@($snap.container_names.Values) | Where-Object { $have -cnotcontains [string] $_ })
    if ($missing.Count -gt 0) { throw (New-Refusal 'bootstrap-state-readback' "refused: $($missing.Count) container(s) did not read back on '$account'") }
    $held = @($Client.List("$($snap.roles_url)?$($snap.roles_api)&`$filter=atScope()") | Where-Object { $null -ne $_ })
    foreach ($who in @($principals.Keys)) {
        if (-not (Get-RoleAssignmentsHeld -Held $held -RoleId ([string] $dr.id) -PrincipalId $principals[$who] -Scope $snap.account_scope)) { throw (New-Refusal 'bootstrap-state-readback' "refused: $($dr.name) for the $who did not read back on '$account'") }
    }
    $Readback.counts.state_writes_sent = $writes
    $Readback.objects = @($Readback.objects) + @(
        [ordered]@{ id = $rg; type = 'state-resource-group'; state = $rgState },
        [ordered]@{ id = $account; type = 'state-storage-account'; state = $accountState }
    )
    Write-StampLog "state: read-back: $($snap.want.Count + $snap.service_want.Count) setting(s) as data, $($snap.container_names.Count) container(s), $($principals.Count) $($dr.name) assignment(s); $writes write(s)"
    return [ordered]@{ writes = $writes; resource_group = $rg; account = $account }
}

function Find-StampGroups {
    <#
      .SYNOPSIS
      Check 2, the READ half, before any write: each group by its data display name (0 or 1; two or more refuse by name) and,
      for stamp-admin, whether the operator is already a member. Returns the snapshot Complete-StampGroups completes.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $OperatorId)
    $snap = [ordered]@{}
    foreach ($key in 'stamp_admin', 'device') {
        $def = $Rules.groups[$key]
        $name = [string] $def.display_name
        $label = $key.Replace('_', '-')
        $hits = @($Client.List("$script:BootstrapGraph/groups?`$filter=displayName eq '$(ConvertTo-ODataLiteral $name)'&`$select=id,displayName,securityEnabled,mailEnabled") | Where-Object { $null -ne $_ })
        if ($hits.Count -gt 1) { throw (New-Refusal 'bootstrap-group-ambiguous' "refused: $($hits.Count) groups carry the $label group's display name (data/bootstrap.json groups); display names are not unique in Entra, and bootstrap never picks among several. Nothing was written") }
        $row = [ordered]@{ label = $label; def = $def; group = $(if ($hits.Count -eq 1) { $hits[0] } else { $null }); operator_member = $false }
        if ($null -ne $row.group -and $def.operator_is_member) {
            $gid = [string] (Get-LiveField $row.group 'id')
            $members = @($Client.List("$script:BootstrapGraph/groups/$gid/members?`$select=id") | Where-Object { $null -ne $_ })
            $row.operator_member = @($members | Where-Object { [string] (Get-LiveField $_ 'id') -ieq $OperatorId }).Count -gt 0
        }
        Write-StampLog "groups: $label group $(if ($row.group) { 'found' } else { 'missing (created after the reads)' })"
        $snap[$key] = $row
    }
    return $snap
}

function Complete-StampGroups {
    <#
      .SYNOPSIS
      Check 2, the WRITE half: creates each group Find-StampGroups found missing and adds the operator to stamp-admin when
      absent. Returns the writes and the ids keyed by their values-file key.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Snapshot, [Parameter(Mandatory)][string] $OperatorId, [Parameter(Mandatory)] $Readback)
    $writes = 0
    $ids = [ordered]@{}
    foreach ($key in @($Snapshot.Keys)) {
        $row = $Snapshot[$key]
        $def = $row.def
        $state = 'OK'
        $group = $row.group
        if ($null -eq $group) {
            $body = [ordered]@{ displayName = [string] $def.display_name; mailEnabled = $false; mailNickname = [string] $def.mail_nickname; securityEnabled = $true; description = [string] $def.description }
            $group = $Client.Invoke('POST', "$script:BootstrapGraph/groups", ($body | ConvertTo-Json -Compress))
            $writes++; $state = 'created'
            Write-StampLog "groups: $($row.label) group created"
        }
        $gid = [string] (Get-LiveField $group 'id')
        if (-not (Test-Guid $gid)) { throw (New-Refusal 'bootstrap-group-shape' "refused: the $($row.label) group has no id") }
        if ($def.operator_is_member -and -not $row.operator_member) {
            $null = $Client.Invoke('POST', "$script:BootstrapGraph/groups/$gid/members/`$ref", ([ordered]@{ '@odata.id' = "$script:BootstrapGraph/directoryObjects/$OperatorId" } | ConvertTo-Json -Compress))
            $writes++
            Write-StampLog "groups: operator added to the $($row.label) group"
        }
        $ids[[string] $def.values_key] = $gid
        $Readback.objects = @($Readback.objects) + @([ordered]@{ id = $gid; type = "$($row.label)-group"; state = $state })
    }
    $Readback.counts.group_writes_sent = $writes
    return [ordered]@{ writes = $writes; ids = $ids }
}
