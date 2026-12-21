# Fake Graph, Storage, Network and Terraform clients for the offline harness. State lives in one JSON file so a
# killed process leaves its marks for the next one (the leftover-rule twin). Selected only through STAMP_FAKE_CLIENTS.
Set-StrictMode -Version Latest

function Get-FakeStatePath {
    $dir = $env:STAMP_FAKE_STATE_DIR
    if (-not $dir) { throw 'STAMP_FAKE_STATE_DIR is not set' }
    return Join-Path $dir 'fake-state.json'
}

function Read-FakeState {
    $path = Get-FakeStatePath
    if (-not (Test-Path -LiteralPath $path)) { throw "fake state file missing: $path (call New-FakeState in the test)" }
    return Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable -Depth 16
}

function Save-FakeState {
    param([Parameter(Mandatory)] $State)
    [System.IO.File]::WriteAllText((Get-FakeStatePath), ($State | ConvertTo-Json -Depth 16))
}

function New-FakeState {
    # Writes a fresh fake world. Tests edit the file afterwards for their twins.
    param(
        [string] $Dir = $env:STAMP_FAKE_STATE_DIR,
        [string] $TenantId = '11111111-2222-3333-4444-555555555555',
        [string] $DefaultDomain = 'example.onmicrosoft.com',
        [string] $Account = 'ststampexample',
        [string] $Egress = '203.0.113.10'
    )
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
    $state = [ordered]@{
        organization        = [ordered]@{ tenant_id = $TenantId; default_domain = $DefaultDomain }
        # singletons: Graph objects keyed by their item URL, with the Graph field names. The Security Defaults policy
        # (GET/PATCH /policies/identitySecurityDefaultsEnforcementPolicy) carries isEnabled; a fresh tenant has it on.
        singletons          = [ordered]@{ '/policies/identitySecurityDefaultsEnforcementPolicy' = [ordered]@{ isEnabled = $true } }
        update_singleton_ignored = $false
        put_blob_throws     = $false
        egress              = $Egress
        egress_after_body   = $null
        apply_delay_seconds = 0
        add_ip_rule_throws  = $false
        stamp_objects       = @()
        # storage[<account>].blobs: '<container>/<name>' -> content; the prior records live here (data/singletons.json record).
        storage             = [ordered]@{ $Account = [ordered]@{ public_network_access = 'Disabled'; rules = @(); blobs = [ordered]@{} } }
        calls               = @()
        # Graph-shaped objects for J4. groups: /groups rows (id, displayName, mailNickname, securityEnabled) plus the ids
        # /groups/{id}/members returns. users: /users rows (id, displayName, mailNickname, userPrincipalName) plus the
        # @odata.type values /users/{id}/authentication/methods returns; the password a POST /users carried is NEVER
        # stored, only its length. ca_policies: /identity/conditionalAccess/policies rows (id, displayName, state,
        # conditions.users.excludeGroups). auth_strengths: /policies/authenticationStrengthPolicies rows (id, displayName,
        # allowedCombinations). operator_scopes: the scp claim of the operator's delegated token.
        groups              = @()
        users               = @()
        ca_policies         = @()
        auth_strengths      = @()
        # compliance_policies: /deviceManagement/deviceCompliancePolicies rows (id, displayName, the windows10CompliancePolicy
        # properties, assignments[].target{@odata.type, groupId}). configuration_policies: /deviceManagement/configurationPolicies
        # rows (id, name, settings[].settingInstance{settingDefinitionId, choiceSettingValue.value | simpleSettingValue.value}, assignments).
        compliance_policies = @()
        configuration_policies = @()
        operator_scopes     = @('Group.Read.All', 'User.Create', 'Group.ReadWrite.All', 'GroupMember.ReadWrite.All', 'UserAuthenticationMethod.Read.All', 'RoleManagement.ReadWrite.Directory', 'RoleAssignmentSchedule.Read.Directory', 'RoleEligibilitySchedule.Read.Directory')
        operator_object_id  = '77777777-7777-7777-7777-777777777777'
        # role_assignments: /roleManagement/directory/roleAssignmentScheduleInstances rows (principalId, roleDefinitionId,
        # directoryScopeId, assignmentType Assigned|Activated, endDateTime or null). The operator holds GA, permanent.
        # role_eligibility: /roleManagement/directory/roleEligibilitySchedules rows (principalId, roleDefinitionId).
        role_assignments    = @(@{ principalId = '77777777-7777-7777-7777-777777777777'; roleDefinitionId = '62e90394-69f5-4237-9190-012177145e10'; directoryScopeId = '/'; assignmentType = 'Assigned'; endDateTime = $null })
        role_eligibility    = @()
        assign_role_throws  = $false
    }
    $env:STAMP_FAKE_STATE_DIR = $Dir
    [System.IO.File]::WriteAllText((Join-Path $Dir 'fake-state.json'), ($state | ConvertTo-Json -Depth 16))
    return $state
}

function New-FakeClients {
    $graph = [pscustomobject]@{ kind = 'fake'; name = 'Graph' }
    $graph | Add-Member ScriptMethod GetOrganization { (Read-FakeState).organization }
    # GET <item url> for a tenant singleton (for example /policies/identitySecurityDefaultsEnforcementPolicy): the object.
    $graph | Add-Member ScriptMethod GetSingleton { param($url)
        $s = Read-FakeState
        if (-not $s.singletons.Contains($url)) { throw "fake: no singleton at $url" }
        $s.singletons[$url] }
    # PATCH <item url> with a body: 204, no content. update_singleton_ignored models a write that did not take (the restore read-back twin).
    $graph | Add-Member ScriptMethod UpdateSingleton { param($url, $body)
        $s = Read-FakeState
        if (-not $s.singletons.Contains($url)) { throw "fake: no singleton at $url" }
        $s.calls += @("PATCH $url $(@($body.Keys | ForEach-Object { "$_=$($body[$_])" }) -join ' ')")
        if (-not $s.update_singleton_ignored) { foreach ($k in @($body.Keys)) { $s.singletons[$url][$k] = $body[$k] } }
        Save-FakeState $s }
    # GET /deviceManagement/deviceCompliancePolicies?$expand=assignments : the value array.
    $graph | Add-Member ScriptMethod ListCompliancePolicies { @((Read-FakeState).compliance_policies) }
    # GET /deviceManagement/configurationPolicies?$expand=assignments,settings : the value array.
    $graph | Add-Member ScriptMethod ListConfigurationPolicies { @((Read-FakeState).configuration_policies) }
    $graph | Add-Member ScriptMethod ListStampObjects { @((Read-FakeState).stamp_objects) }
    # GET /groups?$filter=displayName eq '<name>' : the value array.
    $graph | Add-Member ScriptMethod FindGroupByDisplayName { param($name) @((Read-FakeState).groups | Where-Object { $_.displayName -eq $name }) }
    # GET /identity/conditionalAccess/policies : the value array (id, displayName, state, conditions.users.excludeGroups).
    $graph | Add-Member ScriptMethod ListConditionalAccessPolicies { @((Read-FakeState).ca_policies) }
    # GET /policies/authenticationStrengthPolicies : the value array (id, displayName, allowedCombinations).
    $graph | Add-Member ScriptMethod ListAuthenticationStrengthPolicies { @((Read-FakeState).auth_strengths) }

    # The operator's DELEGATED Graph client (break-glass). It has no delete method at all: the stamp never deletes these.
    $operator = [pscustomobject]@{ kind = 'fake'; name = 'OperatorGraph' }
    $operator | Add-Member ScriptMethod GetScopes { @((Read-FakeState).operator_scopes) }
    $operator | Add-Member ScriptMethod GetDefaultDomain { (Read-FakeState).organization.default_domain }
    $operator | Add-Member ScriptMethod FindGroupByDisplayName { param($name) @((Read-FakeState).groups | Where-Object { $_.displayName -eq $name }) }
    # GET /groups/{id}/members : directoryObject rows (id).
    $operator | Add-Member ScriptMethod ListGroupMembers { param($groupId)
        $s = Read-FakeState; $g = @($s.groups | Where-Object { $_.id -eq $groupId })
        if ($g.Count -ne 1) { throw "fake: group $groupId not found" }
        @(@($g[0].members) | ForEach-Object { @{ id = $_ } }) }
    # POST /groups : returns the created group (id, displayName, mailNickname, securityEnabled).
    $operator | Add-Member ScriptMethod CreateGroup { param($body)
        $s = Read-FakeState
        $g = [ordered]@{ id = [guid]::NewGuid().ToString(); displayName = $body.displayName; mailNickname = $body.mailNickname; securityEnabled = $body.securityEnabled; members = @() }
        $s.groups = @($s.groups) + @($g); $s.calls += @("POST groups $($g.id)"); Save-FakeState $s; $g }
    # POST /users : returns the created user. Graph never echoes passwordProfile.password; the fake stores only its length.
    $operator | Add-Member ScriptMethod CreateUser { param($body)
        $s = Read-FakeState
        $u = [ordered]@{ id = [guid]::NewGuid().ToString(); displayName = $body.displayName; mailNickname = $body.mailNickname; userPrincipalName = $body.userPrincipalName; methods = @('#microsoft.graph.passwordAuthenticationMethod'); password_length = ([string] $body.passwordProfile.password).Length }
        $s.users = @($s.users) + @($u); $s.calls += @("POST users $($u.id)"); Save-FakeState $s; $u }
    # POST /groups/{id}/members/$ref : 204, no body.
    $operator | Add-Member ScriptMethod AddGroupMember { param($groupId, $userId)
        $s = Read-FakeState
        foreach ($g in $s.groups) { if ($g.id -eq $groupId) { $g.members = @($g.members) + @($userId) } }
        $s.calls += @("POST groups/$groupId/members/`$ref $userId"); Save-FakeState $s }
    # GET /users/{id}/authentication/methods : rows with @odata.type.
    $operator | Add-Member ScriptMethod ListUserAuthenticationMethods { param($userId)
        $s = Read-FakeState; $u = @($s.users | Where-Object { $_.id -eq $userId })
        if ($u.Count -ne 1) { throw "fake: user $userId not found" }
        @(@($u[0].methods) | ForEach-Object { @{ '@odata.type' = $_ } }) }

    # POST /roleManagement/directory/roleAssignments : returns the unifiedRoleAssignment (id, principalId, roleDefinitionId, directoryScopeId).
    $operator | Add-Member ScriptMethod AssignDirectoryRole { param($principalId, $roleDefinitionId, $directoryScopeId)
        $s = Read-FakeState
        if ($s.assign_role_throws) { throw 'fake: role assignment refused' }
        $a = [ordered]@{ id = [guid]::NewGuid().ToString(); principalId = $principalId; roleDefinitionId = $roleDefinitionId; directoryScopeId = $directoryScopeId; assignmentType = 'Assigned'; endDateTime = $null }
        $s.role_assignments = @($s.role_assignments) + @($a); $s.calls += @("POST roleManagement/directory/roleAssignments $principalId"); Save-FakeState $s; $a }
    # GET /roleManagement/directory/roleAssignmentScheduleInstances?$filter=principalId eq '<id>' : the value array.
    $operator | Add-Member ScriptMethod ListRoleAssignmentScheduleInstances { param($principalId) @((Read-FakeState).role_assignments | Where-Object { $_.principalId -eq $principalId }) }
    # GET /me?$select=id : the operator's own object id.
    $operator | Add-Member ScriptMethod GetMyObjectId { (Read-FakeState).operator_object_id }
    # GET /roleManagement/directory/roleEligibilitySchedules?$filter=principalId eq '<id>' : the value array.
    $operator | Add-Member ScriptMethod ListRoleEligibility { param($principalId) @((Read-FakeState).role_eligibility | Where-Object { $_.principalId -eq $principalId }) }

    $storage = [pscustomobject]@{ kind = 'fake'; name = 'Storage' }
    $storage | Add-Member ScriptMethod ListIpRules { param($account) $s = Read-FakeState; @($s.storage[$account].rules) }
    # Azure ipRules are {value, action}: no name. The fake models exactly that.
    $storage | Add-Member ScriptMethod AddIpRule { param($account, $address)
        $s = Read-FakeState
        if ($s.add_ip_rule_throws) { throw 'fake: AddIpRule failed' }
        $s.storage[$account].rules = @($s.storage[$account].rules) + @(@{ value = $address; action = 'Allow' }); Save-FakeState $s }
    $storage | Add-Member ScriptMethod RemoveIpRule { param($account, $address)
        $s = Read-FakeState; $s.storage[$account].rules = @($s.storage[$account].rules | Where-Object { $_.value -ne $address }); Save-FakeState $s }
    $storage | Add-Member ScriptMethod SetPublicNetworkAccess { param($account, $value)
        $s = Read-FakeState; $s.storage[$account].public_network_access = $value; Save-FakeState $s }
    $storage | Add-Member ScriptMethod GetPublicNetworkAccess { param($account) (Read-FakeState).storage[$account].public_network_access }
    # PUT blob with If-None-Match: * (create only): 201, or 409 BlobAlreadyExists, modelled as a throw. put_blob_throws models a storage failure.
    $storage | Add-Member ScriptMethod PutBlobIfAbsent { param($account, $container, $name, $content)
        $s = Read-FakeState
        if ($s.put_blob_throws) { throw 'fake: PutBlob failed (403)' }
        $key = "$container/$name"
        if ($s.storage[$account].blobs.Contains($key)) { throw "fake: BlobAlreadyExists $key" }
        $s.storage[$account].blobs[$key] = [string] $content
        $s.calls += @("PUT blob $account/$key"); Save-FakeState $s }
    # GET blob: the content, or $null when it does not exist (404).
    $storage | Add-Member ScriptMethod GetBlob { param($account, $container, $name)
        $s = Read-FakeState; $key = "$container/$name"
        if ($s.storage[$account].blobs.Contains($key)) { [string] $s.storage[$account].blobs[$key] } else { $null } }
    $storage | Add-Member ScriptMethod ProbeBlob { param($account, $from)
        $s = Read-FakeState; $acct = $s.storage[$account]
        $allowed = $acct.public_network_access -eq 'Enabled' -and @($acct.rules | Where-Object { $_.value -eq $from }).Count -gt 0
        @{ status = $(if ($allowed) { 200 } else { 403 }) } }

    $network = [pscustomobject]@{ kind = 'fake'; name = 'Network' }
    $network | Add-Member ScriptMethod GetEgressAddress { (Read-FakeState).egress }

    $terraform = [pscustomobject]@{ kind = 'fake'; name = 'Terraform' }
    $terraform | Add-Member ScriptMethod Plan { param($values) $s = Read-FakeState; $s.calls += @("plan:$($values.mode)"); Save-FakeState $s; @{ resources_planned = 7 } }
    $terraform | Add-Member ScriptMethod Apply { param($planId, $stages, $variables)
        $s = Read-FakeState
        $delay = [int] $s.apply_delay_seconds
        if ($delay -gt 0) { Start-Sleep -Seconds $delay }
        $s = Read-FakeState; $s.calls += @("apply:$planId")
        # The staged argument lists the wrapper passed (J4 check 10), recorded as the real client would run them.
        foreach ($st in @($stages | Where-Object { $null -ne $_ })) { $s.calls += @("terraform $($st.name): $(@($st.arguments) -join ' ')") }
        # The TF_VAR_ values the wrapper passed (J6: the singleton's held and current values, equal by construction).
        if ($null -ne $variables) { foreach ($k in @($variables.Keys)) { $s.calls += @("tfvar $k=$($variables[$k])") } }
        if ($s.egress_after_body) { $s.egress = $s.egress_after_body }
        Save-FakeState $s; @{ resources_changed = 7 } }
    $terraform | Add-Member ScriptMethod Destroy { $s = Read-FakeState; $s.calls += @('destroy'); Save-FakeState $s; @{ resources_changed = 7 } }

    return @{ graph = $graph; operator = $operator; storage = $storage; network = $network; terraform = $terraform }
}
