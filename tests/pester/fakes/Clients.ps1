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
        # devices: /devices rows (id, deviceId, displayName, trustType, operatingSystem); the fake apply registers the stamp VM's device (J9).
        devices             = @()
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
        # J7. account: what `az account show` returns (tenantId, id) for the signed-in operator (design 18.1 D1 guard).
        account             = [ordered]@{ tenantId = $TenantId; id = '44444444-4444-4444-4444-444444444444' }
        # subscribed_skus: GET /subscribedSkus rows (skuPartNumber, capabilityStatus, prepaidUnits.enabled, servicePlans[].servicePlanName/provisioningStatus).
        subscribed_skus     = @()
        # sign_ins: GET /auditLogs/signIns rows (id, createdDateTime, userId, status.errorCode, appliedConditionalAccessPolicies[].id/displayName/result).
        # The fake applies the Prefer header the way Graph does: without include-unknown-enum-members every reportOnly* result
        # is returned as unknownFutureValue. signin_result_default is the result the fake apply seeds per stamped policy.
        sign_ins            = @()
        sign_ins_throw      = $false
        signin_result_default = 'reportOnlySuccess'
        signin_rows_per_policy = 2
        # azure_resources: GET /subscriptions/{id}/resourceGroups/{rg}/resources rows (id, type, tags) the fake apply creates.
        azure_resources     = @()
        list_resources_throws = $false
        list_stamp_objects_throws = $false
        # listing_lag_polls: after destroy, ListStampObjects keeps returning the destroyed list for this many calls (eventual consistency, the L0 lesson).
        listing_lag_polls   = 0
        stale_objects       = @()
        stale_polls_left    = 0
        # the fake clock (verify-clean polling and the sign-in window): a fixed base plus these seconds.
        clock_seconds       = 0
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
    # The stamp's Graph objects (by name prefix), as a listing that is eventually consistent after destroy (listing_lag_polls).
    $graph | Add-Member ScriptMethod ListStampObjects {
        $s = Read-FakeState
        if ($s.list_stamp_objects_throws) { throw 'fake: listing failed (503 ServiceUnavailable)' }
        if ([int] $s.stale_polls_left -gt 0) { $s.stale_polls_left = [int] $s.stale_polls_left - 1; Save-FakeState $s; return @($s.stale_objects) }
        @($s.stamp_objects) }
    # GET /groups?$filter=displayName eq '<name>' : the value array.
    $graph | Add-Member ScriptMethod FindGroupByDisplayName { param($name) @((Read-FakeState).groups | Where-Object { $_.displayName -eq $name }) }
    # GET /identity/conditionalAccess/policies : the value array (id, displayName, state, conditions.users.excludeGroups).
    $graph | Add-Member ScriptMethod ListConditionalAccessPolicies { @((Read-FakeState).ca_policies) }
    # GET /policies/authenticationStrengthPolicies : the value array (id, displayName, allowedCombinations).
    $graph | Add-Member ScriptMethod ListAuthenticationStrengthPolicies { @((Read-FakeState).auth_strengths) }
    # GET /groups/{id} : the group, or $null (404).
    $graph | Add-Member ScriptMethod GetGroup { param($id) $g = @((Read-FakeState).groups | Where-Object { $_.id -eq $id }); if ($g.Count -eq 1) { $g[0] } else { $null } }
    # GET /devices?$filter=displayName eq '<name>' : the rows (id, deviceId, displayName).
    $graph | Add-Member ScriptMethod FindDevicesByDisplayName { param($name) $s = Read-FakeState; @($(if ($s.Contains('devices')) { $s.devices } else { @() }) | Where-Object { $_.displayName -eq $name }) }
    # GET /groups/{id}/members : directoryObject rows (id); a missing group is an error (404), never an empty list.
    $graph | Add-Member ScriptMethod ListGroupMembers { param($groupId)
        $s = Read-FakeState; $g = @($s.groups | Where-Object { $_.id -eq $groupId })
        if ($g.Count -ne 1) { throw "fake: group $groupId not found" }
        @(@($g[0].members) | ForEach-Object { @{ id = $_ } }) }
    # GET /subscribedSkus : the value array.
    $graph | Add-Member ScriptMethod ListSubscribedSkus { @((Read-FakeState).subscribed_skus) }
    # GET /auditLogs/signIns?$filter=userId eq '<id>' and createdDateTime ge <from> and createdDateTime le <to>, with request headers.
    # Models Graph's evolvable enum: without Prefer: include-unknown-enum-members the reportOnly* results read unknownFutureValue.
    $graph | Add-Member ScriptMethod ListSignIns { param($userId, $fromUtc, $toUtc, $headers)
        $s = Read-FakeState
        if ($s.sign_ins_throw) { throw 'fake: GET auditLogs/signIns failed (403 Authorization_RequestDenied)' }
        $prefer = if ($null -ne $headers -and $headers.Contains('Prefer')) { [string] $headers['Prefer'] } else { '' }
        $s.calls += @("GET auditLogs/signIns user=$userId from=$(([datetime] $fromUtc).ToUniversalTime().ToString('o')) to=$(([datetime] $toUtc).ToUniversalTime().ToString('o')) Prefer=$prefer")
        Save-FakeState $s
        $rows = @($s.sign_ins | Where-Object { [string] $_.userId -eq [string] $userId -and ([datetime] $_.createdDateTime).ToUniversalTime() -ge ([datetime] $fromUtc).ToUniversalTime() -and ([datetime] $_.createdDateTime).ToUniversalTime() -le ([datetime] $toUtc).ToUniversalTime() })
        if ($prefer -ne 'include-unknown-enum-members') {
            $rows = @(foreach ($r in $rows) {
                    $copy = [ordered]@{}; foreach ($k in $r.Keys) { $copy[$k] = $r[$k] }
                    $copy.appliedConditionalAccessPolicies = @(foreach ($p in @($r.appliedConditionalAccessPolicies)) { $q = [ordered]@{}; foreach ($k in $p.Keys) { $q[$k] = $p[$k] }; if (([string] $q.result).StartsWith('reportOnly')) { $q.result = 'unknownFutureValue' }; $q })
                    $copy })
        }
        @($rows) }
    # No PATCH of a Conditional Access policy exists here or live (review B1): Terraform is the only writer of CA state.
    # POST /deviceManagement/deviceCompliancePolicies/{id}/assign {assignments:[...]} : 200, the assignment collection.
    $graph | Add-Member ScriptMethod AssignCompliancePolicy { param($id, $body)
        $s = Read-FakeState
        $hit = @($s.compliance_policies | Where-Object { $_.id -eq $id })
        if ($hit.Count -ne 1) { throw "fake: compliance policy $id not found" }
        $hit[0].assignments = @($body.assignments)
        $s.calls += @("POST deviceManagement/deviceCompliancePolicies/$id/assign $(@($body.assignments).Count)")
        Save-FakeState $s; @{ value = @($body.assignments) } }
    # POST /deviceManagement/configurationPolicies/{id}/assign {assignments:[...]} : 200.
    $graph | Add-Member ScriptMethod AssignConfigurationPolicy { param($id, $body)
        $s = Read-FakeState
        $hit = @($s.configuration_policies | Where-Object { $_.id -eq $id })
        if ($hit.Count -ne 1) { throw "fake: configuration policy $id not found" }
        $hit[0].assignments = @($body.assignments)
        $s.calls += @("POST deviceManagement/configurationPolicies/$id/assign $(@($body.assignments).Count)")
        Save-FakeState $s; @{ value = @($body.assignments) } }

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
    # Plan returns what `terraform show -json` gives the live client (lib/clients/Terraform.ps1 Get-TerraformPlanSummary): the
    # resource count and ca_state_changes, one row {id, display_name, from, to} per stamped Conditional Access policy whose
    # state differs from the state TF_VAR_ca_enforced asks for (J7 owner N1: named before the typed apply confirmation).
    $terraform | Add-Member ScriptMethod Plan { param($values, $variables)
        $s = Read-FakeState; $s.calls += @("plan:$($values.mode)")
        if ($null -ne $variables) { foreach ($k in @($variables.Keys)) { $s.calls += @("plan tfvar $k=$($variables[$k])") } }
        $gates = Get-StampData 'gates'
        $enforcedVar = "TF_VAR_$($gates.enforce.ca_enforced_variable)"
        $desired = if ($null -ne $variables -and $variables.Contains($enforcedVar) -and [string] $variables[$enforcedVar] -eq 'true') { [string] $gates.enforce.ca_enabled_state } else { [string] (Get-StampData 'ca-templates').state.report_only }
        $prefix = "$($gates.name_conflicts.policy_prefix): "
        $changes = @(foreach ($p in @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith($prefix, [System.StringComparison]::Ordinal) -and [string] $_.state -ne $desired })) {
            [ordered]@{ id = [string] $p.id; display_name = [string] $p.displayName; from = [string] $p.state; to = $desired } })
        Save-FakeState $s; @{ resources_planned = 7; ca_state_changes = @($changes) } }
    # Apply models what the providers would do to the tenant: the stamped Conditional Access policies (report-only, emergency
    # group excluded), the strength, the Intune objects (unassigned) and the tagged Azure resources appear in the fake Graph and
    # ARM listings (idempotent by name), and operator sign-ins land for each policy. The TF_VAR_ singleton values are applied as
    # modules/tenant-singletons would: equal values hold; a change needs allow_change AND (N1) the CA MFA policy enabled; (C1)
    # holding Security Defaults off while TF_VAR_ca_enforced is true needs the CA MFA policy enabled too, on every run.
    # Review B1: every stamped policy's state follows TF_VAR_ca_enforced as modules/ca would (enabled when true, else
    # report-only), on any stage that plans module.ca: the ca and all stages, AND the singletons stage, whose -target pulls
    # module.ca in as a dependency. The N1 data read happens at plan time, so it sees the live state BEFORE this run's writes.
    $terraform | Add-Member ScriptMethod Apply { param($planId, $stages, $variables)
        $s = Read-FakeState
        $delay = [int] $s.apply_delay_seconds
        if ($delay -gt 0) { Start-Sleep -Seconds $delay }
        $s = Read-FakeState; $s.calls += @("apply:$planId")
        # The staged argument lists the wrapper passed (J4 check 10), recorded as the real client would run them.
        $stageNames = @()
        foreach ($st in @($stages | Where-Object { $null -ne $_ })) { $s.calls += @("terraform $($st.name): $(@($st.arguments) -join ' ')"); $stageNames += [string] $st.name }
        # The TF_VAR_ values the wrapper passed (J6: the singleton's held and current values, equal by construction at apply).
        $vars = @{}
        if ($null -ne $variables) { foreach ($k in @($variables.Keys)) { $s.calls += @("tfvar $k=$($variables[$k])"); $vars[[string] $k] = [string] $variables[$k] } }
        $touchesIdentity = ($stageNames -contains 'ca') -or ($stageNames -contains 'all')
        $touchesAll = $stageNames -contains 'all'
        $touchesSingletons = ($stageNames -contains 'singletons') -or ($stageNames -contains 'all')
        if ($touchesIdentity) { Add-FakeStampIdentityObjects -State $s }
        if ($touchesAll) { Add-FakeStampDeviceObjects -State $s }
        $sdChange = $null
        if ($touchesSingletons -and $vars.ContainsKey('TF_VAR_security_defaults_is_enabled') -and $vars.ContainsKey('TF_VAR_security_defaults_current')) {
            $want = [string] $vars['TF_VAR_security_defaults_is_enabled']; $cur = [string] $vars['TF_VAR_security_defaults_current']
            $allow = $vars.ContainsKey('TF_VAR_allow_change') -and ([string] $vars['TF_VAR_allow_change']) -eq 'true'
            if ($want -ne $cur) {
                if (-not $allow) { throw "fake terraform: precondition failed: singleton securityDefaults: a stamp plan never changes isEnabled (current $cur, requested $want)" }
                $mfaName = "stamp: $((Get-StampData 'ca-templates').templates[(Get-StampData 'gates').enforce.ca_mfa_template].display_name)"
                $mfa = @($s.ca_policies | Where-Object { $_.displayName -eq $mfaName })
                $mfaState = if ($mfa.Count -eq 1) { [string] $mfa[0].state } else { 'absent' }
                if ($want -eq 'false' -and $mfaState -ne 'enabled') { throw "fake terraform: precondition failed: singleton securityDefaults: allow_change would turn isEnabled off but the Conditional Access MFA policy reads state '$mfaState', not 'enabled' (N1)" }
                $sdChange = ($want -eq 'true')
            }
        }
        if ($touchesSingletons -and $vars.ContainsKey('TF_VAR_security_defaults_is_enabled') -and [string] $vars['TF_VAR_security_defaults_is_enabled'] -eq 'false') {
            # Review C1 (modules/tenant-singletons precondition): ca_enforced AND Security Defaults held off needs the MFA policy
            # enabled, read at plan time (before this run's writes). Not keyed on Security Defaults off alone.
            $c1Gates = Get-StampData 'gates'
            $c1Var = "TF_VAR_$($c1Gates.enforce.ca_enforced_variable)"
            if ($vars.ContainsKey($c1Var) -and [string] $vars[$c1Var] -eq 'true') {
                $mfaName = "stamp: $((Get-StampData 'ca-templates').templates[$c1Gates.enforce.ca_mfa_template].display_name)"
                $mfa = @($s.ca_policies | Where-Object { $_.displayName -eq $mfaName })
                $mfaState = if ($mfa.Count -eq 1) { [string] $mfa[0].state } else { 'absent' }
                if ($mfaState -ne 'enabled') { throw "fake terraform: precondition failed: singleton securityDefaults: the stamp says enforced (ca_enforced) and holds isEnabled off but the Conditional Access MFA policy reads state '$mfaState', not 'enabled' (C1)" }
            }
        }
        if ($touchesIdentity -or $touchesSingletons) {
            $gates = Get-StampData 'gates'
            $enforcedVar = "TF_VAR_$($gates.enforce.ca_enforced_variable)"
            $caState = if ($vars.ContainsKey($enforcedVar) -and $vars[$enforcedVar] -eq 'true') { [string] $gates.enforce.ca_enabled_state } else { [string] (Get-StampData 'ca-templates').state.report_only }
            $prefix = "$($gates.name_conflicts.policy_prefix): "
            foreach ($p in @($s.ca_policies | Where-Object { ([string] $_.displayName).StartsWith($prefix, [System.StringComparison]::Ordinal) })) {
                if ([string] $p.state -ne $caState) { $p.state = $caState; $s.calls += @("terraform ca-policy $($p.id) state=$caState") }
            }
        }
        if ($null -ne $sdChange) {
            $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $sdChange
            $s.calls += @("PATCH /policies/identitySecurityDefaultsEnforcementPolicy isEnabled=$sdChange (terraform)")
        }
        if ($s.egress_after_body) { $s.egress = $s.egress_after_body }
        Save-FakeState $s; @{ resources_changed = 7 } }
    # Destroy in stages (identity objects first, Azure resources last). The destroyed Graph listing stays stale for listing_lag_polls calls.
    $terraform | Add-Member ScriptMethod Destroy { param($stages)
        $s = Read-FakeState
        $names = @()
        foreach ($st in @($stages | Where-Object { $null -ne $_ })) { $s.calls += @("terraform destroy $($st.name): $(@($st.arguments) -join ' ')"); $names += [string] $st.name }
        if ($names.Count -eq 0) { $names = @('all') }
        $before = @($s.stamp_objects)
        if ($names -contains 'identity' -or $names -contains 'all') { Remove-FakeStampIdentityObjects -State $s }
        if ($names -contains 'all') { Remove-FakeStampDeviceObjects -State $s; $s.azure_resources = @() }
        if ([int] $s.listing_lag_polls -gt 0 -and $before.Count -gt 0) { $s.stale_objects = $before; $s.stale_polls_left = [int] $s.listing_lag_polls }
        $s.calls += @('destroy'); Save-FakeState $s; @{ resources_changed = 7 } }

    # ARM (az) side: the signed-in account and the resource-group listing.
    $arm = [pscustomobject]@{ kind = 'fake'; name = 'Arm' }
    # az account show : { tenantId, id }.
    $arm | Add-Member ScriptMethod GetAccount { (Read-FakeState).account }
    # GET /subscriptions/{id}/resourceGroups/{rg}/resources?$filter=tagName eq '<tag>' : the value array (id, type, tags).
    $arm | Add-Member ScriptMethod ListStampResources { param($resourceGroup, $tagKey)
        $s = Read-FakeState
        if ($s.list_resources_throws) { throw 'fake: GET resources failed (429 TooManyRequests)' }
        @($s.azure_resources | Where-Object { $_.resourceGroup -eq $resourceGroup -and $null -ne $_.tags -and $_.tags.Contains($tagKey) }) }

    # The clock: a fixed base plus clock_seconds, so polls and windows are deterministic. Sleep advances it and records the call.
    $clock = [pscustomobject]@{ kind = 'fake'; name = 'Clock' }
    $clock | Add-Member ScriptMethod Now { return (Get-FakeClockBase).AddSeconds([int] (Read-FakeState).clock_seconds) }
    $clock | Add-Member ScriptMethod Sleep { param([int] $Seconds) $s = Read-FakeState; $s.calls += @("sleep $Seconds"); $s.clock_seconds = [int] $s.clock_seconds + $Seconds; Save-FakeState $s }

    return @{ graph = $graph; operator = $operator; storage = $storage; network = $network; terraform = $terraform; arm = $arm; clock = $clock }
}

function Get-FakeClockBase { return [datetime]::new(2026, 12, 21, 12, 0, 0, [System.DateTimeKind]::Utc) }

function Get-FakeStampNames {
    # The display names the stamp creates, from data (the same names modules/ca, modules/authstrength and modules/intune render).
    $ca = Get-StampData 'ca-templates'; $strength = Get-StampData 'auth-strength'; $intune = Get-StampData 'intune'
    $prefix = "$((Get-StampData 'gates').name_conflicts.policy_prefix): "
    $policies = [ordered]@{}
    $n = 0
    foreach ($k in ($ca.templates.Keys | Sort-Object)) {
        $t = $ca.templates[$k]; $n++
        if ($t.ContainsKey('requires_terms_of_use_id') -and $t.requires_terms_of_use_id) { continue }   # skipped without an agreement id, as the module does
        $policies[$k] = [ordered]@{ id = ('cccccccc-0000-0000-0000-{0:d12}' -f $n); displayName = "$prefix$($t.display_name)" }
    }
    $catalog = [ordered]@{}
    $m = 0
    foreach ($k in ($intune.settings_catalog.policies.Keys | Sort-Object)) { $m++; $catalog[$k] = [ordered]@{ id = ('bbbbbbbb-2222-2222-2222-{0:d12}' -f $m); name = "$prefix$($intune.settings_catalog.policies[$k].name)" } }
    return [ordered]@{
        prefix     = $prefix
        policies   = $policies
        strength   = [ordered]@{ id = 'dddddddd-0000-0000-0000-000000000001'; displayName = [string] $strength.display_name }
        compliance = [ordered]@{ id = 'aaaaaaaa-1111-1111-1111-111111111111'; displayName = "$prefix$($intune.compliance.display_name)" }
        catalog    = $catalog
    }
}

function Add-FakeStampIdentityObjects {
    # What modules/ca and modules/authstrength create: every policy report-only with the emergency group excluded; the strength from data.
    param([Parameter(Mandatory)] $State)
    $names = Get-FakeStampNames
    $ca = Get-StampData 'ca-templates'; $bg = Get-StampData 'breakglass'; $strength = Get-StampData 'auth-strength'
    $emergency = @($State.groups | Where-Object { $_.displayName -eq $bg.group_display_name })
    $excludes = @(if ($emergency.Count -eq 1) { [string] $emergency[0].id })
    $created = @()
    foreach ($k in $names.policies.Keys) {
        $p = $names.policies[$k]
        if (@($State.ca_policies | Where-Object { $_.displayName -eq $p.displayName }).Count -gt 0) { continue }
        $State.ca_policies = @($State.ca_policies) + @([ordered]@{ id = $p.id; displayName = $p.displayName; state = [string] $ca.state.report_only; conditions = @{ users = @{ excludeGroups = $excludes } }; grantControls = @{ builtInControls = @(); authenticationStrength = $(if ($k -eq (Get-StampData 'gates').enforce.ca_mfa_template) { @{ id = $names.strength.id } } else { $null }) } })
        $State.stamp_objects = @($State.stamp_objects) + @(@{ id = $p.id; type = 'conditionalAccessPolicy' })
        $created += $p
    }
    if (@($State.auth_strengths | Where-Object { $_.displayName -eq $names.strength.displayName }).Count -eq 0) {
        $State.auth_strengths = @($State.auth_strengths) + @([ordered]@{ id = $names.strength.id; displayName = $names.strength.displayName; allowedCombinations = @($strength.combinations) })
        $State.stamp_objects = @($State.stamp_objects) + @(@{ id = $names.strength.id; type = 'authenticationStrengthPolicy' })
    }
    # The operator's sign-ins after a report-only apply: signin_rows_per_policy rows per new policy, inside the window, with the default result.
    $now = (Get-FakeClockBase).AddSeconds([int] $State.clock_seconds)
    $perPolicy = [int] $State.signin_rows_per_policy
    foreach ($p in $created) {
        for ($i = 1; $i -le $perPolicy; $i++) {
            $State.sign_ins = @($State.sign_ins) + @([ordered]@{ id = [guid]::NewGuid().ToString(); createdDateTime = $now.AddMinutes(-10 * $i).ToString('o'); userId = [string] $State.operator_object_id; status = @{ errorCode = 0 }; appliedConditionalAccessPolicies = @(@{ id = $p.id; displayName = $p.displayName; result = [string] $State.signin_result_default }) })
        }
    }
}

function Remove-FakeStampIdentityObjects {
    param([Parameter(Mandatory)] $State)
    $names = Get-FakeStampNames
    $State.ca_policies = @($State.ca_policies | Where-Object { -not ([string] $_.displayName).StartsWith($names.prefix, [System.StringComparison]::Ordinal) })
    $State.auth_strengths = @($State.auth_strengths | Where-Object { $_.displayName -ne $names.strength.displayName })
    $State.compliance_policies = @($State.compliance_policies | Where-Object { -not ([string] $_.displayName).StartsWith($names.prefix, [System.StringComparison]::Ordinal) })
    $State.configuration_policies = @($State.configuration_policies | Where-Object { -not ([string] $_.name).StartsWith($names.prefix, [System.StringComparison]::Ordinal) })
    $State.stamp_objects = @($State.stamp_objects | Where-Object { $_.type -notin @('conditionalAccessPolicy', 'authenticationStrengthPolicy', 'deviceCompliancePolicy', 'configurationPolicy') })
}

function Add-FakeStampDeviceObjects {
    # What modules/intune and modules/avd create: the compliance policy and the catalog policies equal to data, UNASSIGNED; tagged Azure resources.
    param([Parameter(Mandatory)] $State)
    $names = Get-FakeStampNames
    $d = Get-StampData 'intune'
    if (@($State.compliance_policies | Where-Object { $_.displayName -eq $names.compliance.displayName }).Count -eq 0) {
        $row = [ordered]@{ id = $names.compliance.id; '@odata.type' = $d.graph.compliance.odata_type; displayName = $names.compliance.displayName; assignments = @() }
        foreach ($k in $d.compliance.settings.Keys) { $row[$k] = $d.compliance.settings[$k].default }
        $State.compliance_policies = @($State.compliance_policies) + @($row)
        $State.stamp_objects = @($State.stamp_objects) + @(@{ id = $names.compliance.id; type = 'deviceCompliancePolicy' })
    }
    foreach ($k in $names.catalog.Keys) {
        $c = $names.catalog[$k]
        if (@($State.configuration_policies | Where-Object { $_.name -eq $c.name }).Count -gt 0) { continue }
        $p = $d.settings_catalog.policies[$k]
        $settings = @(foreach ($st in $p.settings) {
                $inst = [ordered]@{ settingDefinitionId = $st.setting_definition_id }
                if ($st.kind -eq 'choice') { $inst.choiceSettingValue = @{ value = $st.value } } else { $inst.simpleSettingValue = @{ value = $st.value } }
                [ordered]@{ settingInstance = $inst }
            })
        $State.configuration_policies = @($State.configuration_policies) + @([ordered]@{ id = $c.id; name = $c.name; settings = $settings; assignments = @() })
        $State.stamp_objects = @($State.stamp_objects) + @(@{ id = $c.id; type = 'configurationPolicy' })
    }
    $tag = [string] (Get-StampData 'gates').verify_clean.tag_key
    if (@($State.azure_resources).Count -eq 0) {
        $rg = 'rg-stamp-example'
        $State.azure_resources = @(
            [ordered]@{ id = "/subscriptions/$($State.account.id)/resourceGroups/$rg/providers/Microsoft.DesktopVirtualization/hostPools/hp-stamp"; type = 'Microsoft.DesktopVirtualization/hostPools'; resourceGroup = $rg; tags = @{ $tag = 'true' } },
            [ordered]@{ id = "/subscriptions/$($State.account.id)/resourceGroups/$rg/providers/Microsoft.Compute/virtualMachines/vm-stamp-01"; type = 'Microsoft.Compute/virtualMachines'; resourceGroup = $rg; tags = @{ $tag = 'true' } }
        )
    }
    # The VM joins Entra and registers a device named after it (J9): deviceId is the value the device filter compares.
    if (-not $State.Contains('devices')) { $State['devices'] = @() }
    if (@($State.devices | Where-Object { $_.displayName -eq 'vm-stamp-01' }).Count -eq 0) {
        $State.devices = @($State.devices) + @([ordered]@{ id = 'de01de01-0000-4000-8000-000000000001'; deviceId = '55555555-5555-5555-5555-555555555555'; displayName = 'vm-stamp-01'; trustType = 'AzureAd'; operatingSystem = 'Windows' })
    }
}

function Remove-FakeStampDeviceObjects {
    param([Parameter(Mandatory)] $State)
    $names = Get-FakeStampNames
    $State.compliance_policies = @($State.compliance_policies | Where-Object { -not ([string] $_.displayName).StartsWith($names.prefix, [System.StringComparison]::Ordinal) })
    $State.configuration_policies = @($State.configuration_policies | Where-Object { -not ([string] $_.name).StartsWith($names.prefix, [System.StringComparison]::Ordinal) })
    $State.stamp_objects = @($State.stamp_objects | Where-Object { $_.type -notin @('deviceCompliancePolicy', 'configurationPolicy') })
}

function Add-FakeStampTenant {
    # A tenant that passes every plan-time gate (J7 check 1): the emergency group with two members holding permanent Global
    # Administrator and a sign-in test inside the cadence, the stamp-admin group with the operator in it, the device group, the
    # licences from data/gates.json as service plans of one enabled SKU, and the signed-in account equal to the values file.
    param(
        [string] $EmergencyGroupId = '12121212-1212-1212-1212-121212121212',
        [string] $StampAdminGroupId = '22222222-2222-2222-2222-222222222222',
        [string] $DeviceGroupId = '33333333-3333-3333-3333-333333333333',
        [string[]] $EmergencyMembers = @('66666666-6666-6666-6666-666666666661', '66666666-6666-6666-6666-666666666662')
    )
    $bg = Get-StampData 'breakglass'; $gates = Get-StampData 'gates'
    $s = Read-FakeState
    $gaId = [string] $bg.global_administrator.role_definition_id
    $members = @($EmergencyMembers)
    $s.groups = @(
        [ordered]@{ id = $EmergencyGroupId; displayName = [string] $bg.group_display_name; mailNickname = [string] $bg.group_mail_nickname; securityEnabled = $true; members = $members },
        [ordered]@{ id = $StampAdminGroupId; displayName = 'Stamp admins'; mailNickname = 'stampadmins'; securityEnabled = $true; members = @([string] $s.operator_object_id) },
        [ordered]@{ id = $DeviceGroupId; displayName = 'Stamp devices'; mailNickname = 'stampdevices'; securityEnabled = $true; members = @() }
    )
    $s.users = @($members | ForEach-Object { [ordered]@{ id = $_; displayName = 'Emergency Access x'; mailNickname = "ea-$_"; userPrincipalName = "ea-$_@example.onmicrosoft.com"; methods = @('#microsoft.graph.passwordAuthenticationMethod', '#microsoft.graph.hardwareOathAuthenticationMethod') } })
    $s.role_assignments = @($s.role_assignments) + @($members | ForEach-Object { @{ principalId = $_; roleDefinitionId = $gaId; directoryScopeId = '/'; assignmentType = 'Assigned'; endDateTime = $null } })
    $plans = @($gates.licences.required_service_plans.Keys) + @($gates.licences.any_of_service_plans.plans.Keys)
    $s.subscribed_skus = @([ordered]@{ skuId = 'e0000000-0000-0000-0000-000000000001'; skuPartNumber = 'EXAMPLE_E5'; capabilityStatus = [string] $gates.licences.capability_status; prepaidUnits = @{ enabled = 5; suspended = 0; warning = 0 }; consumedUnits = 1; servicePlans = @($plans | ForEach-Object { @{ servicePlanName = $_; servicePlanId = [string] $(if ($gates.licences.required_service_plans.ContainsKey($_)) { $gates.licences.required_service_plans[$_].service_plan_id } else { $gates.licences.any_of_service_plans.plans[$_].service_plan_id }); provisioningStatus = [string] $gates.licences.provisioning_status; appliesTo = 'User' } }) })
    # A break-glass sign-in test one day ago for each member (inside the data cadence), with no Conditional Access evaluated (excluded).
    $now = (Get-FakeClockBase).AddSeconds([int] $s.clock_seconds)
    $s.sign_ins = @($s.sign_ins) + @($members | ForEach-Object { [ordered]@{ id = [guid]::NewGuid().ToString(); createdDateTime = $now.AddDays(-1).ToString('o'); userId = $_; status = @{ errorCode = 0 }; appliedConditionalAccessPolicies = @() } })
    Save-FakeState $s
}
