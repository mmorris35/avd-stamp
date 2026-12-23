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
        apply_fails_after   = ''
        # assign_ignored: an Intune assign answers 200 and changes nothing.
        assign_ignored      = $false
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
        # allowedCombinations). az_scopes and the signin_* fields: the operator token scopes (J12, below).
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
        # J12: the fakes tell the truth about scopes. az_scopes is the Azure CLI's FIXED Graph scope set (the fixture; published,
        # not read from our tenant): the token the CLI gives (graph) carries exactly it. The operator's OWN Graph sign-in
        # (graph_operator) grants what the verb declared (signin_requested, set by stamp.ps1 through the signin client), minus
        # signin_consent_denied, plus signin_extra_scopes (an earlier consent), plus openid and profile; it happens lazily, on
        # the first call that needs it (signin_count). signin_mode 'az' is the OLD wiring twin: every operator call gets the CLI's
        # scopes. signin_force_requested stands in for the declaration (the lazy-choice twin).
        az_scopes           = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'fixtures' 'live-clients' 'az-cli-graph-scopes.json') -Raw | ConvertFrom-Json).scopes)
        signin_mode         = 'browser'
        signin_other_account = $false   # the operator consents in the browser as someone else: refused after the consent
        signin_answered     = $false
        signin_verb         = $null
        signin_requested    = $null
        signin_force_requested = $null
        signin_consent_denied = @()
        signin_extra_scopes = @()
        signin_count        = 0
        token_calls         = @()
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
        # J10 stamp bootstrap, under the operator's delegated sign-in. apps: /applications rows (id, appId, displayName,
        # passwordCredentials, keyCredentials[].customKeyIdentifier = the SHA-1 thumbprint as 40 hex characters, as Graph returns them, never the key).
        # sps: /servicePrincipals rows (id, appId, displayName). app_role_assignments: {id, principalId, resourceId, appRoleId}.
        # azure_role_assignments: ARM rows {id, name, properties{roleDefinitionId, principalId, principalType, scope}}.
        # bootstrap_writes: every POST or PUT the fake bootstrap client took (the 0-writes twins count it).
        apps                = @()
        sps                 = @()
        app_role_assignments = @()
        azure_role_assignments = @()
        role_definitions    = @()
        bootstrap_writes    = 0
        # J10b: the state location bootstrap makes outside the stamp's state. resource_groups: ARM rows {id, name, location}.
        # storage_accounts: ARM rows {id, name, location, sku, kind, properties{provisioningState, allowSharedKeyAccess, ...}}.
        # blob_services[<account>]: {isVersioningEnabled}. containers[<account>]: names. The operator holds Owner on the
        # subscription (azure_role_assignments; the N1 twin removes it).
        resource_groups     = @()
        # resource_providers: namespace -> registrationState. A POST register reads Registering once, then Registered.
        resource_providers  = [ordered]@{ 'Microsoft.Storage' = 'Registered'; 'Microsoft.Network' = 'Registered'; 'Microsoft.Compute' = 'Registered'; 'Microsoft.DesktopVirtualization' = 'Registered'; 'Microsoft.OperationalInsights' = 'Registered' }
        probe_lag           = 0
        storage_accounts    = @()
        blob_services       = [ordered]@{}
        containers          = [ordered]@{}
        # J11: the identity location fence. named_locations: /identity/conditionalAccess/namedLocations rows (id, displayName,
        # isTrusted, ipRanges[].cidrAddress); the fence policy bootstrap creates lands in ca_policies with its full conditions.
        # list_named_locations_throws models a 403 on the stamp identity's read (the N2 twin).
        named_locations     = @()
        # federated_credentials: rows (app = the application object id, id, name) of /applications/{id}/federatedIdentityCredentials.
        federated_credentials = @()
        list_named_locations_throws = $false
    }
    $state.azure_role_assignments = @([ordered]@{ id = '/subscriptions/44444444-4444-4444-4444-444444444444/providers/Microsoft.Authorization/roleAssignments/0f0f0f0f-0000-4000-8000-0000000000aa'; name = '0f0f0f0f-0000-4000-8000-0000000000aa'; properties = [ordered]@{ roleDefinitionId = '/subscriptions/44444444-4444-4444-4444-444444444444/providers/Microsoft.Authorization/roleDefinitions/8e3af657-a8ff-443c-a75c-2fe8c4bcb635'; principalId = [string] $state.operator_object_id; principalType = 'User'; scope = '/subscriptions/44444444-4444-4444-4444-444444444444' } })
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
    # GET /identity/conditionalAccess/namedLocations : the value array (id, displayName, isTrusted, ipRanges). J11.
    $graph | Add-Member ScriptMethod ListNamedLocations {
        $s = Read-FakeState
        if ($s.list_named_locations_throws) { throw 'fake: GET identity/conditionalAccess/namedLocations failed (403 Authorization_RequestDenied)' }
        @($(if ($s.Contains('named_locations')) { $s.named_locations } else { @() })) }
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
        if (-not $s.assign_ignored) { $hit[0].assignments = @($body.assignments) }
        $s.calls += @("POST deviceManagement/deviceCompliancePolicies/$id/assign $(@($body.assignments).Count)")
        Save-FakeState $s; @{ value = @($body.assignments) } }
    # POST /deviceManagement/configurationPolicies/{id}/assign {assignments:[...]} : 200.
    $graph | Add-Member ScriptMethod AssignConfigurationPolicy { param($id, $body)
        $s = Read-FakeState
        $hit = @($s.configuration_policies | Where-Object { $_.id -eq $id })
        if ($hit.Count -ne 1) { throw "fake: configuration policy $id not found" }
        if (-not $s.assign_ignored) { $hit[0].assignments = @($body.assignments) }
        $s.calls += @("POST deviceManagement/configurationPolicies/$id/assign $(@($body.assignments).Count)")
        Save-FakeState $s; @{ value = @($body.assignments) } }

    # The operator's DELEGATED Graph client (break-glass). It has no delete method at all: the stamp never deletes these.
    $operator = [pscustomobject]@{ kind = 'fake'; name = 'OperatorGraph' }
    $operator | Add-Member ScriptMethod GetScopes { @(Get-FakeSignInScopes) }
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
        # probe_lag: how many more probes answer 403 while the rule or the data role reaches the data plane.
        if ($allowed -and [int] $s.probe_lag -gt 0) { $s.probe_lag = [int] $s.probe_lag - 1; Save-FakeState $s; $allowed = $false }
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
        # apply_fails_after: the stage after which every terraform apply fails, with that stage's objects made ('none': before any).
        $failsAfter = [string] $s.apply_fails_after
        if ($failsAfter) { $stageNames = @($stageNames | Where-Object { $_ -eq $failsAfter }) }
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
        if ($failsAfter) { Save-FakeState $s; throw (New-Refusal 'terraform-failed' "refused: terraform apply exited 1 after stage '$failsAfter' (fake)") }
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
    # GET /subscriptions/{id}/resourceGroups/{rg}/resources?$filter=tagName eq '<tag>' : the value array (id, type, tags).
    $arm | Add-Member ScriptMethod ListStampResources { param($resourceGroup, $tagKey)
        $s = Read-FakeState
        if ($s.list_resources_throws) { throw 'fake: GET resources failed (429 TooManyRequests)' }
        @($s.azure_resources | Where-Object { $_.resourceGroup -eq $resourceGroup -and $null -ne $_.tags -and $_.tags.Contains($tagKey) }) }

    # The clock: a fixed base plus clock_seconds, so polls and windows are deterministic. Sleep advances it and records the call.
    $clock = [pscustomobject]@{ kind = 'fake'; name = 'Clock' }
    $clock | Add-Member ScriptMethod Now { return (Get-FakeClockBase).AddSeconds([int] (Read-FakeState).clock_seconds) }
    $clock | Add-Member ScriptMethod Sleep { param([int] $Seconds) $s = Read-FakeState; $s.calls += @("sleep $Seconds"); $s.clock_seconds = [int] $s.clock_seconds + $Seconds; Save-FakeState $s }

    # J10: the operator's delegated Graph and ARM client for stamp bootstrap and the plan-time identity check, the surface of
    # lib/identity/BootstrapClient.ps1 (Invoke, List, AccountShow) over the fake world; every POST and PUT counts as a write.
    $bootstrap = [pscustomobject]@{ kind = 'fake'; name = 'Bootstrap' }
    $bootstrap | Add-Member ScriptMethod Invoke { param([string] $Method, [string] $Url, [string] $BodyJson) Invoke-FakeBootstrapRequest -Method $Method -Url $Url -BodyJson $BodyJson }
    $bootstrap | Add-Member ScriptMethod List { param([string] $Url) @((Invoke-FakeBootstrapRequest -Method 'GET' -Url $Url -BodyJson $null).value) }
    $bootstrap | Add-Member ScriptMethod AccountShow { (Read-FakeState).account }
    $bootstrap | Add-Member ScriptMethod GetScopes { param([string] $Url)
        # J12: the scopes of the token that would serve this URL, by the same data prefix rule as the live client.
        if ((Resolve-FakeBootstrapResource -Url $Url) -ceq [string] (Get-StampData 'live-clients').operator.signin_resource) { return @(Get-FakeSignInScopes) }
        return @((Read-FakeState).az_scopes) }
    # J12: the operator's own Graph sign-in, the surface of lib/clients/OperatorSignIn.ps1 New-OperatorGraphSignInProvider:
    # Request(verb, scopes) declares what the run asks for; Count() is the number of browser sign-ins so far.
    $signin = [pscustomobject]@{ kind = 'fake'; name = 'OperatorSignIn' }
    $signin | Add-Member ScriptMethod Request { param([string] $Verb, [string[]] $Scopes) $s = Read-FakeState; $s.signin_verb = $Verb; $s.signin_requested = @($Scopes); Save-FakeState $s }
    $signin | Add-Member ScriptMethod Count { [int] (Read-FakeState).signin_count }
    $signin | Add-Member ScriptMethod Consented { $s = Read-FakeState; [int] $s.signin_count -gt 0 -or [bool] $s.signin_answered }
    $signin | Add-Member ScriptMethod Identity { $s = Read-FakeState; if ([int] $s.signin_count -eq 0) { return $null }; @{ tid = [string] $s.organization.tenant_id; oid = [string] $s.operator_object_id; appid = [string] (Get-StampData 'operator-signin').client_id } }
    # J10: the signer entry (lib/clients/Tokens.ps1 New-StampSignerSource): Pair($values, $create, $held) -> @{ Signer; Info }, with
    # signers/software.ps1's rules: a named thumbprint, else one of the held ones, else EVERY create makes a new key, else a refusal.
    $signer = [pscustomobject]@{ kind = 'fake'; name = 'Signer' }
    $signer | Add-Member ScriptMethod Pair { param([hashtable] $values, [bool] $create, [string[]] $held)
        $named = if ($values.ContainsKey('signer_thumbprint')) { [string] $values['signer_thumbprint'] } else { '' }
        if ($named) { return (Find-FakeSignerPair -AnyOf @($named)) }
        if ($held) { return (Find-FakeSignerPair -AnyOf $held) }
        if ($create) { return (New-FakeSignerPair) }
        throw 'refused: software-signer-cert-unspecified: give -Thumbprint, or -Create to make a new key' }
    return @{ graph = $graph; operator = $operator; storage = $storage; network = $network; terraform = $terraform; arm = $arm; bootstrap = $bootstrap; signer = $signer; clock = $clock; signin = $signin }
}

function Resolve-FakeBootstrapResource {
    # The live rule (lib/identity/BootstrapClient.ps1 Resolve-BootstrapResource) over data/bootstrap-client.json, so the fake
    # and the live client can never disagree about which token a URL uses.
    param([Parameter(Mandatory)][string] $Url)
    return [string] (Resolve-BootstrapResource -Url $Url -Rules (Get-StampData 'bootstrap-client'))
}

function Get-FakeSignInScopes {
    # What the operator's token carries. Old wiring twin (signin_mode az): the CLI's fixed set. Otherwise the browser sign-in:
    # refused by name if the verb declared nothing; the first call counts as the one browser sign-in; granted = declared minus
    # denied plus extra plus openid and profile. Callers wrap in @().
    $s = Read-FakeState
    if ([string] $s.signin_mode -eq 'az') { return @($s.az_scopes) }
    $requested = if ($null -ne $s.signin_force_requested) { @($s.signin_force_requested) } else { $s.signin_requested }
    if ($null -eq $requested -or @($requested).Count -eq 0) { throw (New-Refusal 'signin-scopes-undeclared' 'refused: the verb did not declare the delegated scopes this run needs before its first Graph call; no sign-in is started') }
    if ([bool] $s.signin_other_account) {
        # The operator consents, then the account check refuses: a code came back, nothing was accepted.
        $s.signin_answered = $true; Save-FakeState $s
        throw (New-Refusal 'signin-account-mismatch' 'refused: the account signed in to the browser is not the one behind the current az login (oid differs)')
    }
    if ([int] $s.signin_count -eq 0) {
        $s.signin_count = 1
        $s.calls += @("browser sign-in: $($s.signin_verb) $(@($requested) -join ' ')")
        Save-FakeState $s
    }
    $granted = @(@($requested) | Where-Object { $_ -cnotin @($s.signin_consent_denied) }) + @($s.signin_extra_scopes) + @((Get-StampData 'operator-signin').openid_scopes)
    return @($granted | Select-Object -Unique)
}

function Register-FakeBootstrapCall {
    # J12 check 6: every bootstrap request's token resource is recorded (token_calls), and a request that needs the operator's
    # own sign-in triggers it lazily, as the live transport does when it asks the provider for the token.
    param([Parameter(Mandatory)][string] $Method, [Parameter(Mandatory)][string] $Url)
    $resource = Resolve-FakeBootstrapResource -Url $Url
    $s = Read-FakeState
    $s.token_calls += @("$resource $Method $(($Url -split '\?')[0])")
    Save-FakeState $s
    if ($resource -ceq [string] (Get-StampData 'live-clients').operator.signin_resource) { $null = Get-FakeSignInScopes }
}

function Get-FakeStampClientId { return '0c0c0c0c-0000-4000-8000-00000000000c' }
function Get-FakeGraphServicePrincipalId { return 'aaaaaaaa-0000-0000-0000-000000000003' }

function Get-FakeSignerPath { return (Join-Path (Split-Path -Parent (Get-FakeStatePath)) 'fake-signer.json') }

function Get-FakeSignerCertificates {
    # The fake world's key store: every certificate made in this fake state dir, oldest first, kept in fake-signer.json (PFXs,
    # test-only, documentation world) so every stamp.ps1 process of a test sees the same store. Never a certificate store and
    # never a TPM. Callers wrap the result in @().
    $path = Get-FakeSignerPath
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    return @(foreach ($p in @((Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).pfx)) { [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String([string] $p), [string] '', [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable) })
}

function ConvertTo-FakeSignerPair {
    param([Parameter(Mandatory)] $Certificate)
    return [pscustomobject]@{
        Signer = [pscustomobject]@{ Name = 'fake' }
        Info   = [pscustomobject]@{ Signer = 'fake'; KeySource = 'fake-world'; Certificate = $Certificate; Thumbprint = $Certificate.Thumbprint; ThumbprintSha256 = (Get-CertificateThumbprintSha256 -Certificate $Certificate); NotAfter = $Certificate.NotAfter.ToUniversalTime(); Exportable = $true; TestOnly = $true }
    }
}

function New-FakeSignerPair {
    # A create: a NEW key and self-signed certificate every time, added to the store, as New-SelfSignedCertificate does.
    $held = @(Get-FakeSignerCertificates)
    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=avd-stamp identity (fake world)', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)
    $now = [datetime]::UtcNow
    $cert = $request.CreateSelfSigned($now.AddMinutes(-5), $now.AddDays(30))
    $pfx = @(@($held) + @($cert) | ForEach-Object { [Convert]::ToBase64String($_.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, '')) })
    [System.IO.File]::WriteAllText((Get-FakeSignerPath), (@{ pfx = $pfx } | ConvertTo-Json))
    return (ConvertTo-FakeSignerPair -Certificate $cert)
}

function Find-FakeSignerPair {
    param([Parameter(Mandatory)][string[]] $AnyOf)
    $hit = @(Get-FakeSignerCertificates | Where-Object { $AnyOf -contains $_.Thumbprint })
    if ($hit.Count -eq 0) { throw "refused: software-signer-cert-missing: none of $($AnyOf.Count) certificate(s) is in the fake store" }
    return (ConvertTo-FakeSignerPair -Certificate $hit[0])
}

function Get-FakeSignerPair {
    # The FIRST key of the fake world, made when there is none: what Add-FakeStampIdentity puts on the app and tests compare with.
    $held = @(Get-FakeSignerCertificates)
    if ($held.Count -eq 0) { return (New-FakeSignerPair) }
    return (ConvertTo-FakeSignerPair -Certificate $held[0])
}

function ConvertTo-FakeKeyCredential {
    # What Graph returns for an uploaded certificate: customKeyIdentifier (the SHA-1 thumbprint, 40 hex characters), keyId, type, usage, displayName; key null.
    param([Parameter(Mandatory)] $Certificate, [string] $DisplayName = '')
    return [ordered]@{ customKeyIdentifier = [string] $Certificate.Thumbprint; keyId = [guid]::NewGuid().ToString(); type = 'AsymmetricX509Cert'; usage = 'Verify'; displayName = $DisplayName; key = $null }
}

function Add-FakeStampIdentity {
    # The stamp identity bootstrap made: one app registration with the data display name carrying the fake signer's certificate,
    # and its service principal, with the fake client id (Get-FakeStampClientId). Grants and roles are added by stamp bootstrap itself.
    param([Parameter(Mandatory)] $State)
    $name = [string] (Get-StampData 'bootstrap').display_name
    if (@($State.apps | Where-Object { $_.displayName -ceq $name }).Count -gt 0) { return }
    $pair = Get-FakeSignerPair
    $State.apps = @($State.apps) + @([ordered]@{ id = '0d0d0d0d-0000-4000-8000-00000000000d'; appId = (Get-FakeStampClientId); displayName = $name; passwordCredentials = @(); keyCredentials = @((ConvertTo-FakeKeyCredential -Certificate $pair.Info.Certificate -DisplayName "stamp signer $($pair.Info.Thumbprint)")) })
    $State.sps = @($State.sps) + @([ordered]@{ id = '0e0e0e0e-0000-4000-8000-00000000000e'; appId = (Get-FakeStampClientId); displayName = $name })
}

function Invoke-FakeBootstrapRequest {
    # Graph and ARM, the subset stamp bootstrap and the plan-time identity check use (lib/identity/Bootstrap.ps1, BootstrapPlan.ps1).
    # Responses are pscustomobjects as the live client returns them; anything unexpected throws by URL.
    param([Parameter(Mandatory)][string] $Method, [Parameter(Mandatory)][string] $Url, [AllowNull()][AllowEmptyString()][string] $BodyJson)
    Register-FakeBootstrapCall -Method $Method -Url $Url
    $s = Read-FakeState
    $body = if ($BodyJson) { $BodyJson | ConvertFrom-Json -AsHashtable -Depth 20 } else { $null }
    $path = ($Url -split '\?')[0]
    $query = if ($Url.Contains('?')) { [uri]::UnescapeDataString(($Url -split '\?', 2)[1]) } else { '' }
    $nameFilter = if ($query -match "displayName eq '((?:[^']|'')*)'") { $Matches[1].Replace("''", "'") } else { $null }
    $appIdFilter = if ($query -match "appId eq '([^']*)'") { $Matches[1] } else { $null }
    $principalFilter = if ($query -match "principalId eq '([^']*)'") { $Matches[1] } else { $null }
    $out = { param($items) return ([pscustomobject]@{ value = @($items | ForEach-Object { [pscustomobject] $_ }) }) }
    $G = 'https://graph.microsoft.com/v1.0'
    $write = { param([string] $line) $s.calls += @($line); $s.bootstrap_writes = [int] $s.bootstrap_writes + 1; Save-FakeState $s }
    switch -Regex ("$Method $path") {
        "^GET $G/organization$" { return (& $out @([ordered]@{ id = $s.organization.tenant_id; verifiedDomains = @([ordered]@{ name = $s.organization.default_domain; isDefault = $true }) })) }
        "^GET $G/servicePrincipals$" {
            if ($appIdFilter -eq '00000003-0000-0000-c000-000000000000') { return (& $out @([ordered]@{ id = (Get-FakeGraphServicePrincipalId); appId = $appIdFilter })) }
            return (& $out @($s.sps | Where-Object { ($null -eq $appIdFilter -or $_.appId -eq $appIdFilter) -and ($null -eq $nameFilter -or $_.displayName -ceq $nameFilter) }))
        }
        "^GET $G/applications$" { return (& $out @($s.apps | Where-Object { ($null -eq $appIdFilter -or $_.appId -eq $appIdFilter) -and ($null -eq $nameFilter -or $_.displayName -ceq $nameFilter) })) }
        "^GET $G/applications/([^/]+)$" {
            $hit = @($s.apps | Where-Object { $_.id -ceq $Matches[1] })
            if ($hit.Count -ne 1) { throw "fake bootstrap: 404 $path" }
            return [pscustomobject] $hit[0]
        }
        "^POST $G/applications$" {
            $keys = @(foreach ($k in @($body.keyCredentials)) { $der = [Convert]::FromBase64String([string] $k.key); $c = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($der); ConvertTo-FakeKeyCredential -Certificate $c -DisplayName ([string] $k.displayName) })
            $app = [ordered]@{ id = [guid]::NewGuid().ToString(); appId = [guid]::NewGuid().ToString(); displayName = [string] $body.displayName; signInAudience = [string] $body.signInAudience; passwordCredentials = @($body.passwordCredentials); keyCredentials = $keys }
            $s.apps = @($s.apps) + @($app); & $write "POST applications $($app.id)"
            return [pscustomobject] $app
        }
        "^GET $G/servicePrincipals/([^/]+)$" {
            $hit = @($s.sps | Where-Object { $_.id -ceq $Matches[1] })
            if ($hit.Count -ne 1) { throw "fake bootstrap: 404 $path" }
            return [pscustomobject] $hit[0]
        }
        "^GET $G/applications/([^/]+)/federatedIdentityCredentials$" { $app = $Matches[1]; return (& $out @($s.federated_credentials | Where-Object { $_.app -ceq $app })) }
        "^POST $G/servicePrincipals$" {
            $app = @($s.apps | Where-Object { $_.appId -eq [string] $body.appId })
            if ($app.Count -ne 1) { throw "fake bootstrap: no application with appId $($body.appId)" }
            $sp = [ordered]@{ id = [guid]::NewGuid().ToString(); appId = [string] $body.appId; displayName = $app[0].displayName; accountEnabled = $true }
            $s.sps = @($s.sps) + @($sp); & $write "POST servicePrincipals $($sp.id)"
            return [pscustomobject] $sp
        }
        "^POST $G/servicePrincipals/([^/]+)/appRoleAssignments$" {
            $a = [ordered]@{ id = [guid]::NewGuid().ToString(); principalId = [string] $body.principalId; resourceId = [string] $body.resourceId; appRoleId = [string] $body.appRoleId }
            $s.app_role_assignments = @($s.app_role_assignments) + @($a); & $write "POST appRoleAssignments $($a.appRoleId)"
            return [pscustomobject] $a
        }
        "^GET $G/servicePrincipals/([^/]+)/appRoleAssignments$" { $sp = $Matches[1]; return (& $out @($s.app_role_assignments | Where-Object { $_.principalId -ceq $sp })) }
        '^PUT https://management\.azure\.com(/subscriptions/.+)/providers/Microsoft\.Authorization/roleAssignments/([^/]+)$' {
            # Any scope: the subscription, a resource group, or the state storage account (J10b).
            $scope = $Matches[1]; $guid = $Matches[2]
            # Azure refuses a role assignment on a resource group that does not exist (first live run, 2026-12-22).
            if ($scope -match '(?i)/resourceGroups/([^/]+)') { $rgName = $Matches[1]; if (@($s.resource_groups | Where-Object { $_.name -ieq $rgName }).Count -eq 0) { throw (New-Refusal 'not-found' "refused: bootstrap PUT $path answered 404 ResourceGroupNotFound") } }
            $props = [ordered]@{}; foreach ($k in $body.properties.Keys) { $props[$k] = $body.properties[$k] }; $props['scope'] = $scope
            $a = [ordered]@{ id = $path.Replace('https://management.azure.com', ''); name = $guid; properties = $props }
            $s.azure_role_assignments = @($s.azure_role_assignments) + @($a); & $write "PUT roleAssignments $scope $($props.roleDefinitionId)"
            return [pscustomobject] $a
        }
        '^GET https://management\.azure\.com(/subscriptions/.+?)/providers/Microsoft\.Authorization/roleAssignments$' {
            # $filter: principalId eq 'x' (the identity read-back), assignedTo('x') (N1: the operator's, direct and inherited),
            # atScope() (J10b: at or above the requested scope).
            $scope = $Matches[1].TrimEnd('/')
            $assignedTo = if ($query -match "assignedTo\('([^']*)'\)") { $Matches[1] } else { $null }
            $atScope = $query -match 'atScope\(\)'
            $rows = @($s.azure_role_assignments | Where-Object {
                    $p = $_.properties
                    ($null -eq $principalFilter -or $p.principalId -ceq $principalFilter) -and ($null -eq $assignedTo -or $p.principalId -ieq $assignedTo) -and
                    (-not $atScope -or $scope.ToLowerInvariant().StartsWith(([string] $p.scope).TrimEnd('/').ToLowerInvariant()))
                })
            return (& $out $rows)
        }
        "^GET $G/me$" { return [pscustomobject]@{ id = [string] $s.operator_object_id } }
        "^GET $G/subscribedSkus$" { return (& $out @($s.subscribed_skus)) }
        "^GET $G/identity/conditionalAccess/namedLocations$" { return (& $out @($(if ($s.Contains('named_locations')) { $s.named_locations } else { @() }) | Where-Object { $null -eq $nameFilter -or $_.displayName -ceq $nameFilter })) }
        "^POST $G/identity/conditionalAccess/namedLocations$" {
            $loc = [ordered]@{ id = [guid]::NewGuid().ToString(); '@odata.type' = [string] $body['@odata.type']; displayName = [string] $body.displayName; isTrusted = [bool] $body.isTrusted; ipRanges = @($body.ipRanges) }
            $s.named_locations = @($(if ($s.Contains('named_locations')) { $s.named_locations } else { @() })) + @($loc); & $write "POST namedLocations $($loc.id)"
            return [pscustomobject] $loc
        }
        "^GET $G/identity/conditionalAccess/policies$" { return (& $out @($s.ca_policies | Where-Object { $null -eq $nameFilter -or $_.displayName -ceq $nameFilter })) }
        "^GET $G/identity/conditionalAccess/policies/([^/]+)$" {
            $hit = @($s.ca_policies | Where-Object { $_.id -ceq $Matches[1] })
            if ($hit.Count -ne 1) { throw "fake bootstrap: 404 $path" }
            return [pscustomobject] $hit[0]
        }
        "^POST $G/identity/conditionalAccess/policies$" {
            $pol = [ordered]@{ id = [guid]::NewGuid().ToString(); displayName = [string] $body.displayName; state = [string] $body.state; conditions = $body.conditions; grantControls = $body.grantControls }
            $s.ca_policies = @($s.ca_policies) + @($pol); & $write "POST conditionalAccess/policies $($pol.id)"
            return [pscustomobject] $pol
        }
        "^PATCH $G/identity/conditionalAccess/policies/([^/]+)$" {
            $hit = @($s.ca_policies | Where-Object { $_.id -ceq $Matches[1] })
            if ($hit.Count -ne 1) { throw "fake bootstrap: 404 $path" }
            foreach ($k in $body.Keys) { $hit[0][$k] = $body[$k] }
            & $write "PATCH conditionalAccess/policies/$($Matches[1]) $(@($body.Keys) -join ',')"
            return $null
        }
        "^GET $G/groups$" { return (& $out @($s.groups | Where-Object { $null -eq $nameFilter -or $_.displayName -ceq $nameFilter } | ForEach-Object { [ordered]@{ id = $_.id; displayName = $_.displayName; mailNickname = $_.mailNickname; securityEnabled = $_.securityEnabled; mailEnabled = $false } })) }
        "^POST $G/groups$" {
            $g = [ordered]@{ id = [guid]::NewGuid().ToString(); displayName = [string] $body.displayName; mailNickname = [string] $body.mailNickname; securityEnabled = [bool] $body.securityEnabled; members = @() }
            $s.groups = @($s.groups) + @($g); & $write "POST groups $($g.id)"
            return [pscustomobject]@{ id = $g.id; displayName = $g.displayName; mailNickname = $g.mailNickname; securityEnabled = $g.securityEnabled; mailEnabled = $false }
        }
        "^GET $G/groups/([^/]+)/members$" {
            $g = @($s.groups | Where-Object { $_.id -eq $Matches[1] })
            if ($g.Count -ne 1) { throw "fake bootstrap: 404 $path" }
            return (& $out @(@($g[0].members) | ForEach-Object { [ordered]@{ id = $_ } }))
        }
        "^POST $G/groups/([^/]+)/members/\`$ref$" {
            $gid = $Matches[1]; $member = ([string] $body['@odata.id'] -split '/')[-1]
            $g = @($s.groups | Where-Object { $_.id -eq $gid })
            if ($g.Count -ne 1) { throw "fake bootstrap: 404 $path" }
            foreach ($row in $s.groups) { if ($row.id -eq $gid) { $row.members = @($row.members) + @($member) } }
            & $write "POST groups/$gid/members/`$ref $member"
            return $null
        }
        '^GET https://management\.azure\.com/subscriptions/[^/]+/providers/([^/]+)$' {
            $ns = $Matches[1]
            if (-not $s.resource_providers.Contains($ns)) { throw "fake bootstrap: 404 $path" }
            $now = [string] $s.resource_providers[$ns]
            if ($now -eq 'Registering') { $s.resource_providers[$ns] = 'Registered'; Save-FakeState $s }
            return [pscustomobject]@{ namespace = $ns; registrationState = $now }
        }
        '^POST https://management\.azure\.com/subscriptions/[^/]+/providers/([^/]+)/register$' {
            $ns = $Matches[1]; $s.resource_providers[$ns] = 'Registering'; & $write "POST register $ns"
            return [pscustomobject]@{ namespace = $ns; registrationState = 'Registering' }
        }
        '^GET https://management\.azure\.com/subscriptions/[^/]+/resourcegroups$' { return (& $out $s.resource_groups) }
        '^PUT https://management\.azure\.com(/subscriptions/[^/]+)/resourcegroups/([^/]+)$' {
            $rg = [ordered]@{ id = "$($Matches[1])/resourceGroups/$($Matches[2])"; name = $Matches[2]; location = [string] $body.location }
            if ($body.ContainsKey('tags')) { $rg['tags'] = $body.tags }
            $s.resource_groups = @($s.resource_groups | Where-Object { $_.name -ine $rg.name }) + @($rg); & $write "PUT resourceGroups $($rg.name)"
            return [pscustomobject] $rg
        }
        '^GET https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.Storage/storageAccounts$' { return (& $out $s.storage_accounts) }
        '^PUT https://management\.azure\.com(/subscriptions/[^/]+/resourcegroups/[^/]+)/providers/Microsoft\.Storage/storageAccounts/([^/]+)$' {
            $name = $Matches[2]
            if ($s.resource_providers['Microsoft.Storage'] -ne 'Registered') { throw (New-Refusal 'conflict' "refused: bootstrap PUT $path answered 409 MissingSubscriptionRegistration") }
            $props = [ordered]@{}; foreach ($k in $body.properties.Keys) { $props[$k] = $body.properties[$k] }; $props['provisioningState'] = 'Succeeded'
            $acct = [ordered]@{ id = "$($Matches[1])/providers/Microsoft.Storage/storageAccounts/$name"; name = $name; location = [string] $body.location; sku = $body.sku; kind = [string] $body.kind; properties = $props }
            $s.storage_accounts = @($s.storage_accounts) + @($acct)
            $s.blob_services[$name] = [ordered]@{ isVersioningEnabled = $false }
            $s.containers[$name] = @()
            & $write "PUT storageAccounts $name"
            return [pscustomobject] $acct
        }
        '^GET https://management\.azure\.com/subscriptions/[^/]+/resourcegroups/[^/]+/providers/Microsoft\.Storage/storageAccounts/([^/]+)$' {
            $hit = @($s.storage_accounts | Where-Object { $_.name -ceq $Matches[1] })
            if ($hit.Count -ne 1) { throw "fake bootstrap: 404 $path" }
            return [pscustomobject] $hit[0]
        }
        '^GET https://management\.azure\.com/subscriptions/[^/]+/resourcegroups/[^/]+/providers/Microsoft\.Storage/storageAccounts/([^/]+)/blobServices/default$' {
            if (-not $s.blob_services.Contains($Matches[1])) { throw "fake bootstrap: 404 $path" }
            return [pscustomobject]@{ properties = $s.blob_services[$Matches[1]] }
        }
        '^PUT https://management\.azure\.com/subscriptions/[^/]+/resourcegroups/[^/]+/providers/Microsoft\.Storage/storageAccounts/([^/]+)/blobServices/default$' {
            if (-not $s.blob_services.Contains($Matches[1])) { throw "fake bootstrap: 404 $path" }
            foreach ($k in $body.properties.Keys) { $s.blob_services[$Matches[1]][$k] = $body.properties[$k] }
            & $write "PUT blobServices $($Matches[1])"
            return [pscustomobject]@{ properties = $s.blob_services[$Matches[1]] }
        }
        '^GET https://management\.azure\.com/subscriptions/[^/]+/resourcegroups/[^/]+/providers/Microsoft\.Storage/storageAccounts/([^/]+)/blobServices/default/containers$' {
            if (-not $s.containers.Contains($Matches[1])) { throw "fake bootstrap: 404 $path" }
            return (& $out @(@($s.containers[$Matches[1]]) | ForEach-Object { [ordered]@{ name = $_ } }))
        }
        '^PUT https://management\.azure\.com/subscriptions/[^/]+/resourcegroups/[^/]+/providers/Microsoft\.Storage/storageAccounts/([^/]+)/blobServices/default/containers/([^/]+)$' {
            if (-not $s.containers.Contains($Matches[1])) { throw "fake bootstrap: 404 $path" }
            $s.containers[$Matches[1]] = @($s.containers[$Matches[1]]) + @($Matches[2])
            & $write "PUT containers $($Matches[1])/$($Matches[2])"
            return [pscustomobject]@{ name = $Matches[2] }
        }
        '^PUT https://management\.azure\.com(/subscriptions/[^/]+)/providers/Microsoft\.Authorization/roleDefinitions/([^/]+)$' {
            $d = [ordered]@{ id = $path.Replace('https://management.azure.com', ''); name = $Matches[2]; properties = $body.properties }
            $s.role_definitions = @($s.role_definitions | Where-Object { $_.id -ne $d.id }) + @($d); & $write "PUT roleDefinitions $($d.name)"
            return [pscustomobject] $d
        }
        default { throw "fake bootstrap client: unexpected $Method $path" }
    }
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
    # J11: the Workload ID Premium SKU the identity location fence needs (data/fleet-identity.json workload_identity_licence, first part number).
    $wid = (Get-StampData 'fleet-identity').workload_identity_licence
    $s.subscribed_skus += @([ordered]@{ skuId = 'e0000000-0000-0000-0000-000000000002'; skuPartNumber = [string] $wid.sku_part_numbers[0]; capabilityStatus = [string] $wid.capability_status; prepaidUnits = @{ enabled = 5; suspended = 0; warning = 0 }; consumedUnits = 1; servicePlans = @() })
    # A break-glass sign-in test one day ago for each member (inside the data cadence), with no Conditional Access evaluated (excluded).
    $now = (Get-FakeClockBase).AddSeconds([int] $s.clock_seconds)
    $s.sign_ins = @($s.sign_ins) + @($members | ForEach-Object { [ordered]@{ id = [guid]::NewGuid().ToString(); createdDateTime = $now.AddDays(-1).ToString('o'); userId = $_; status = @{ errorCode = 0 }; appliedConditionalAccessPolicies = @() } })
    # J10: the stamp identity bootstrap made (the plan-time identity check resolves the values file's client_id to it).
    Add-FakeStampIdentity -State $s
    Save-FakeState $s
}
