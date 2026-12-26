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
    Write-WholeFile -Path (Get-FakeStatePath) -Text ($State | ConvertTo-Json -Depth 16)   # a test looks into it while a run writes it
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
        # member_listing_lag: the next n listings of a group's members do not show them yet, though they are members.
        member_listing_lag  = 0
        # agent_token_expired: the host pool's registration token has run out (a day after the build).
        agent_token_expired = $false
        tf_replace          = @()
        add_ip_rule_throws  = $false
        stamp_objects       = @()
        # tf_state: the addresses the fake Terraform state holds. Plan, Apply and Destroy answer with addresses and actions
        # computed against it, as `terraform show -json` gives the live client (D4), never a constant count.
        tf_state            = @()
        # strength_description_override: TEST ONLY. The description the fake Apply sends for the strength instead of data's
        # (the 121-character twin); the limit it is refused against is tests/pester/fakes/live-service.json, never data/.
        strength_description_override = $null
        # find_devices_throws: GET /devices fails (the "a failed device read is an error" twin).
        find_devices_throws = $false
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
        ca_state_stays      = $false   # terraform says done, and the rules keep their state
        ca_platforms_stay   = $false   # a state change that leaves the platforms as they were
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
        account             = [ordered]@{ tenantId = $TenantId; id = '44444444-4444-4444-4444-444444444444'; tenantDisplayName = 'Practice Company'; user = [ordered]@{ name = 'you@practice.example'; type = 'user' } }
        # tf_user: what the last apply sent for the desktop's user. desktop_user_patch_fails: Azure refuses that PATCH.
        tf_user             = $null
        desktop_user_patch_fails = $false
        # directory_users: GET /users rows, with licences (service plan ids), mfa ($true, $false, or 'unread') and admin_roles.
        directory_users     = @(
            [ordered]@{ id = '88888888-1111-4000-8000-000000000001'; userPrincipalName = 'daily@example.onmicrosoft.com'; userType = 'Member'; accountEnabled = $true; licences = @('21b439ba-a0ca-424f-a6cc-52f954a5b111'); mfa = $true; admin_roles = @() }
        )
        # signed_out: after stamp signout, until the next sign-in.
        signed_out          = $false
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
        review_age_days     = 0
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
        # stamp key (lib/identity/Key.ps1). The fake Graph is as strict as the real one, because a fake that says yes to everything
        # hides the accident: a LIST of applications answers every keyCredentials row with key null; only the GET of ONE
        # application carries it; a PATCH with keyCredentials REPLACES the whole list, and a row sent without its key is a 400.
        # key_proof_lag: a certificate added by PATCH is refused with AADSTS700027 for this many token requests. key_never_accepted:
        # for ever. key_proof_error: another error text for every token request with a new certificate. key_single_get_without_key:
        # the single GET answers one row without its key. key_other_pc_patch: right after the next PATCH another computer's PATCH
        # lands, built from the list as it was before (the row just added is lost, its own row is there).
        # no_tpm: this fake PC has no TPM (the signer's own named refusal). key_store_delete_fails: the store refuses to delete a key.
        no_tpm              = $false
        key_store_delete_fails = $false
        # key_stop_at: ONE run stops there as if it were killed, then the knob clears itself: 'new-after' (the key is made, its
        # thumbprint not yet written down), 'patch-before', 'patch-after' (the row is on the app), 'token' (while proving).
        key_stop_at         = ''
        key_proof_lag       = 0
        key_never_accepted  = $false
        key_proof_error     = ''
        key_single_get_without_key = $false
        key_other_pc_patch  = $false
        # key_stale_reads: after the next PATCH of the application, this many GETs of that ONE application answer with the
        # certificate rows as they were before the PATCH (Graph reads its own write a little late). key_stale_rows holds them.
        key_stale_reads     = 0
        key_stale_rows      = $null
        key_new_rows        = @()
        token_calls         = @()
        # J10b: the state location bootstrap makes outside the stamp's state. resource_groups: ARM rows {id, name, location}.
        # storage_accounts: ARM rows {id, name, location, sku, kind, properties{provisioningState, allowSharedKeyAccess, ...}}.
        # blob_services[<account>]: {isVersioningEnabled}. containers[<account>]: names. The operator holds Owner on the
        # subscription (azure_role_assignments; the N1 twin removes it).
        resource_groups     = @()
        # resource_providers: namespace -> registrationState. A POST register reads Registering once, then Registered.
        resource_providers  = [ordered]@{ 'Microsoft.Storage' = 'Registered'; 'Microsoft.Network' = 'Registered'; 'Microsoft.Compute' = 'Registered'; 'Microsoft.DesktopVirtualization' = 'Registered'; 'Microsoft.OperationalInsights' = 'Registered' }
        probe_lag           = 0
        # Connect (A1, A6, B). operator_upn: what GET /me returns as userPrincipalName. avd_service_principals: the rows a
        # servicePrincipals filter on the Azure Virtual Desktop app id returns; avd_sp_lag_polls: that many reads answer none
        # first (the principal appears after the provider is registered).
        operator_upn        = 'operator@example.onmicrosoft.com'
        avd_service_principals = @([ordered]@{ id = '99999999-0000-4000-8000-000000000009'; appId = '9cdead84-a844-4324-93f2-b2e6bb768d07' })
        avd_sp_lag_polls    = 0
        # features: '<namespace>/<name>' -> state, as Microsoft.Features answers. A POST register sets Registering; it then
        # reads Registering for feature_registering_reads more reads (-1: for ever) and Registered after. feature_read_throws:
        # the GET answers 403. remote_sign_in: $true | $false | 'refused' (the operator's read of Windows Cloud Login).
        features            = [ordered]@{ 'Microsoft.Compute/EncryptionAtHost' = 'Registered' }
        feature_registering_reads = 1
        feature_read_throws = $false
        remote_sign_in      = $true
        # The desktop, as ARM answers for it. vm: { vm_id (the unique id, new for every VM made), power_state,
        # encryption_at_host } or $null. vm_read_throws: GET VM answers 403. session_host: { status, last_heartbeat,
        # assigned_user } or $null; session_host_never_registers: the agent never registers it. assigned_vm_id: the unique id
        # of the VM the user assignment last ran for. tf_values: the values-file keys the fake plan saw (the live client
        # keeps the values too). launcher_calls: what the fake launcher was asked to open; ms_avd_handler: whether a handler
        # for the Windows App link is registered on this machine.
        vm                  = $null
        vm_read_throws      = $false
        session_host        = $null
        session_host_never_registers = $false
        # stamp stop and stamp start. A POST puts the VM on its way and ARM shows the word on the way for power_reads more
        # reads, then the new one; power_stuck: it stays on its way for ever; start_falls_back: the start ends deallocated
        # again (no room in the region); power_forbidden: both POSTs answer 403. host_reads: how many reads of the session
        # host after a start still say Unavailable; host_keeps_word: the service goes on saying what it said before the stop,
        # with the old heartbeat. user_sessions: the state words; user_sessions_throw: the listing answers 403.
        power_reads         = 1
        power_stuck         = $false
        start_falls_back    = $false
        power_forbidden     = $false
        host_reads          = 1
        host_keeps_word     = $false
        user_sessions       = @()
        user_sessions_throw = $false
        # stamp app. win32_apps: the Win32 apps as Intune holds them (assignments and content versions with them). The upload goes to
        # a file beside this state; the commit decrypts it as the service does and refuses what does not fit. app_reads: how many
        # looks at the desktop still show the old state after an assignment (a restart sets it to 0). installed: product code ->
        # version on the desktop. app_file_state: a word GetFile answers instead; app_publish_never; app_forbidden: 403.
        win32_apps          = @()
        installed           = [ordered]@{}
        app_reads           = 1
        app_file_state      = ''
        app_publish_never   = $false
        app_forbidden       = $false
        app_look_throws     = $false
        assigned_vm_id      = ''
        tf_values           = [ordered]@{}
        # Workstation. host_pool_rdp: the host pool's property string as ARM answers it ($null: no host pool yet);
        # host_pool_read_throws: the GET answers 403. device_hidden_reads: how many reads of GET /devices still answer
        # nothing before the desktop's device shows (it registers some minutes after the VM is made). device_reads: one
        # row per GET /devices, with the state account's network settings AT THAT MOMENT (the wait must hold nothing open).
        host_pool_rdp       = $null
        host_pool_read_throws = $false
        device_hidden_reads = 0
        device_reads        = @()
        avd_role_assignments = @()
        launcher_calls      = @()
        ms_avd_handler      = $false
        storage_accounts    = @()
        blob_services       = [ordered]@{}
        containers          = [ordered]@{}
    }
    $state.azure_role_assignments = @([ordered]@{ id = '/subscriptions/44444444-4444-4444-4444-444444444444/providers/Microsoft.Authorization/roleAssignments/0f0f0f0f-0000-4000-8000-0000000000aa'; name = '0f0f0f0f-0000-4000-8000-0000000000aa'; properties = [ordered]@{ roleDefinitionId = '/subscriptions/44444444-4444-4444-4444-444444444444/providers/Microsoft.Authorization/roleDefinitions/8e3af657-a8ff-443c-a75c-2fe8c4bcb635'; principalId = [string] $state.operator_object_id; principalType = 'User'; scope = '/subscriptions/44444444-4444-4444-4444-444444444444' } })
    $env:STAMP_FAKE_STATE_DIR = $Dir
    [System.IO.File]::WriteAllText((Join-Path $Dir 'fake-state.json'), ($state | ConvertTo-Json -Depth 16))
    return $state
}

function Write-FakeProgressRows {
    # stamp.ps1 -Progress on the fakes: what the live client's line reader would write, one started and one done event per
    # changed address, two in flight at a time, spaced by STAMP_FAKE_EVENT_DELAY_MS (ui.ps1 -Offline sets it from
    # data/ui.json so a practice build can be watched; unset means no wait). Without -Progress it does nothing.
    param([AllowNull()][AllowEmptyCollection()][object[]] $Rows)
    if (-not (Test-StampProgress)) { return }
    $delay = 0
    $null = [int]::TryParse([string] $env:STAMP_FAKE_EVENT_DELAY_MS, [ref] $delay)
    $kind = [string] (Get-StampData 'terraform').progress.resource_kind
    $names = @{ create = 'create'; update = 'update'; delete = 'delete'; replace = 'create' }
    $list = @($Rows | Where-Object { $null -ne $_ })
    for ($i = 0; $i -le $list.Count; $i++) {
        if ($i -lt $list.Count) { Write-StampProgress -Kind $kind -Id ([string] $list[$i].address) -State started -More ([ordered]@{ action = [string] $names[[string] $list[$i].action] }) }
        if ($delay -gt 0 -and $list.Count -gt 0) { Start-Sleep -Milliseconds $delay }
        if ($i -gt 0) { Write-StampProgress -Kind $kind -Id ([string] $list[$i - 1].address) -State done -Seconds ([math]::Round(2 * $delay / 1000, 1)) -More ([ordered]@{ action = [string] $names[[string] $list[$i - 1].action] }) }
    }
}

function New-FakeClients {
    $graph = [pscustomobject]@{ kind = 'fake'; name = 'Graph' }
    $graph | Add-Member ScriptMethod GetOrganization { (Read-FakeState).organization }
    # GET <item url> for a tenant singleton (for example /policies/identitySecurityDefaultsEnforcementPolicy): the object.
    $graph | Add-Member ScriptMethod GetSingleton { param($url)
        $s = Read-FakeState
        if ($s.Contains('singleton_read_throws') -and $s.singleton_read_throws) { throw 'fake: 503 ServiceUnavailable' }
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
    $graph | Add-Member ScriptMethod ListCompliancePolicies {
        # compliance_hidden: @{ name; reads }: a policy that was just made is missing from the list for that many reads.
        $s = Read-FakeState
        if ($s.Contains('compliance_hidden') -and $null -ne $s.compliance_hidden -and [int] $s.compliance_hidden.reads -gt 0) {
            $s.compliance_hidden.reads = [int] $s.compliance_hidden.reads - 1; Save-FakeState $s
            return @($s.compliance_policies | Where-Object { [string] $_.displayName -cne [string] $s.compliance_hidden.name })
        }
        @($s.compliance_policies) }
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
    $graph | Add-Member ScriptMethod FindDevicesByDisplayName { param($name) @(Get-FakeDevicesForRead -Name $name) }
    # GET /groups/{id}/members : directoryObject rows (id); a missing group is an error (404), never an empty list.
    $graph | Add-Member ScriptMethod ListGroupMembers { param($groupId)
        $s = Read-FakeState; $g = @($s.groups | Where-Object { $_.id -eq $groupId })
        if ($g.Count -ne 1) { throw "fake: group $groupId not found" }
        $members = @($g[0].members)
        if ([int] $s.member_listing_lag -gt 0) { $s.member_listing_lag = [int] $s.member_listing_lag - 1; Save-FakeState $s; $members = @($members | Where-Object { $_ -notin @($s.devices | ForEach-Object { $_.id }) }) }
        @($members | ForEach-Object { @{ id = $_ } }) }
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
        # probe_lag: how many more probes answer 403 while the rule or the data role reaches the data plane.
        if ($allowed -and [int] $s.probe_lag -gt 0) { $s.probe_lag = [int] $s.probe_lag - 1; Save-FakeState $s; $allowed = $false }
        @{ status = $(if ($allowed) { 200 } else { 403 }) } }

    $network = [pscustomobject]@{ kind = 'fake'; name = 'Network' }
    $network | Add-Member ScriptMethod GetEgressAddress { (Read-FakeState).egress }

    $terraform = [pscustomobject]@{ kind = 'fake'; name = 'Terraform' }
    # Plan returns what `terraform show -json` gives the live client (lib/clients/Terraform.ps1 Get-TerraformPlanSummary): the
    # resource count, changes (one row {stage; address; action} per resource the whole root would change against the fake
    # Terraform state, D4) and ca_state_changes, one row {id, display_name, from, to} per stamped Conditional Access policy
    # whose state differs from the state TF_VAR_ca_enforced asks for (J7 owner N1: named before the typed apply confirmation).
    # The singleton preconditions of modules/tenant-singletons fail a plan as they fail an apply.
    $terraform | Add-Member ScriptMethod Plan { param($values, $variables)
        $s = Read-FakeState; $s.calls += @("plan:$($values.mode)")
        $s.tf_values = [ordered]@{}
        foreach ($k in 'desktop_user_object_id', 'desktop_user_upn', 'avd_service_principal_object_id', 'subscription_id', 'resource_group_name', 'profile') { if ($values.ContainsKey($k)) { $s.tf_values[$k] = [string] $values[$k] } }
        $vars = @{}
        if ($null -ne $variables) { foreach ($k in @($variables.Keys)) { $s.calls += @("plan tfvar $k=$($variables[$k])"); $vars[[string] $k] = [string] $variables[$k] } }
        $gates = Get-StampData 'gates'
        $enforcedVar = "TF_VAR_$($gates.enforce.ca_enforced_variable)"
        $desired = if ($vars.ContainsKey($enforcedVar) -and $vars[$enforcedVar] -eq 'true') { [string] $gates.enforce.ca_enabled_state } else { [string] (Get-StampData 'ca-templates').state.report_only }
        $changes = @(foreach ($p in @($s.ca_policies | Where-Object { (Test-StampPolicyName -Kind 'conditional-access-policy' -Name $_.displayName) -and [string] $_.state -ne $desired })) {
            [ordered]@{ id = [string] $p.id; display_name = [string] $p.displayName; from = [string] $p.state; to = $desired } })
        Save-FakeState $s
        $null = Test-FakeSingletonPreconditions -State $s -Vars $vars -Stages @('all')
        $rows = @(Get-FakeTerraformStageChanges -State $s -Vars $vars -Stage 'all' -Label 'plan')
        foreach ($line in @(Get-TerraformChangeLines -Changes $rows)) { Write-StampLog $line }   # as the live client logs each stage
        @{ resources_planned = $rows.Count; ca_state_changes = @($changes); changes = @($rows) } }
    # Apply models what the providers would do to the tenant: the stamped Conditional Access policies (report-only, emergency
    # group excluded), the strength, the Intune objects (unassigned) and the tagged Azure resources appear in the fake Graph and
    # ARM listings (idempotent by name), and operator sign-ins land for each policy. The TF_VAR_ singleton values are applied as
    # modules/tenant-singletons would: equal values hold; a change needs allow_change AND (N1) the CA MFA policy enabled; (C1)
    # holding Security Defaults off while TF_VAR_ca_enforced is true needs the CA MFA policy enabled too, on every run.
    # Review B1: every stamped policy's state follows TF_VAR_ca_enforced as modules/ca would (enabled when true, else
    # report-only), on any stage that plans module.ca: the ca and all stages, AND the singletons stage, whose -target pulls
    # module.ca in as a dependency. The N1 data read happens at plan time, so it sees the live state BEFORE this run's writes.
    # It answers with the addresses each stage changed (D4), and refuses what the live service refused (A:
    # tests/pester/fakes/live-service.json): a strength description over the service's limit (nothing made), and the VM's
    # Entra join while a device already carries the VM's name (the VM is then there without a join).
    $terraform | Add-Member ScriptMethod Apply { param($planId, $stages, $variables, $plannedChanges)
        if ($null -eq $plannedChanges) { Assert-DestructionPlanned -Stage '(none)' -Changes @() -Planned $null }   # as the live client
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
        $touchesSingletons = ($stageNames -contains 'singletons') -or ($stageNames -contains 'all')
        # A2 (live 2026-12-23): Graph answers 400 to a strength whose description is longer than its limit. The strength is the
        # first object of the stage and the policies depend on it, so nothing is made.
        if (($touchesIdentity -or $touchesSingletons) -and @($s.auth_strengths | Where-Object { $_.displayName -eq (Get-FakeStampNames).strength.displayName }).Count -eq 0) {
            $fact = (Get-FakeLiveService).facts.strength_description_max
            $description = if ($s.Contains('strength_description_override') -and $null -ne $s.strength_description_override) { [string] $s.strength_description_override } else { [string] (Get-StampData 'auth-strength').description }
            if ($description.Length -gt [int] $fact.limit) { Save-FakeState $s; throw (New-Refusal 'terraform-failed' "refused: terraform apply exited 1: $([string] $fact.error) (fake; the description has $($description.Length) characters)") }
        }
        $sdChange = Test-FakeSingletonPreconditions -State $s -Vars $vars -Stages $stageNames
        $rows = @()
        $joinRefused = $null
        foreach ($name in $stageNames) {
            $stageRows = @(Get-FakeTerraformStageChanges -State $s -Vars $vars -Stage $name -Label $name)
            try { Assert-DestructionPlanned -Stage $name -Changes $stageRows -Planned $plannedChanges } catch { Save-FakeState $s; throw }   # as the live client, before anything of the stage
            if ($name -in @('ca', 'singletons', 'all')) { Add-FakeStampIdentityObjects -State $s }
            if ($name -eq 'desktop-user') {
                $userRefused = Set-FakeDesktopUser -State $s -Vars $vars
                if ($null -ne $userRefused) { Save-FakeState $s; throw (New-Refusal 'terraform-failed' "refused: terraform apply (desktop-user) exited 1: $userRefused (fake)") }
            }
            if ($name -eq 'all') { $joinRefused = Add-FakeStampDeviceObjects -State $s -ReplaceCompliance:(@(Get-FakeOtherComplianceAddresses -State $s).Count -gt 0) }
            if ($name -eq 'all' -and $null -eq $joinRefused) {
                # The session host with what a connection needs (A2, A3, A6); a refusal here stops the stage as Terraform would.
                $desktopRefused = Add-FakeDesktop -State $s -Vars $vars
                if ($null -ne $desktopRefused) {
                    $s.tf_state = @(@($s.tf_state) + @($stageRows | Where-Object { $_.action -eq 'create' -and $_.address -notin @($desktopRefused.not_made) } | ForEach-Object { $_.address }) | Select-Object -Unique)
                    Save-FakeState $s
                    throw (New-Refusal 'terraform-failed' "refused: terraform apply (all) exited 1: $($desktopRefused.error) (fake)")
                }
            }
            if ($null -ne $joinRefused) { $stageRows = @($stageRows | Where-Object { $_.address -ne (Get-FakeTerraformAddresses).join }) }
            $s.tf_state = @(@($s.tf_state) + @($stageRows | Where-Object { $_.action -eq 'create' } | ForEach-Object { $_.address }) | Where-Object { $_ -notin @($stageRows | Where-Object { $_.action -eq 'delete' } | ForEach-Object { $_.address }) } | Select-Object -Unique)
            foreach ($line in @(Get-TerraformChangeLines -Changes $stageRows)) { Write-StampLog $line }
            $rows += $stageRows
            if ($name -eq 'all') { $s.tf_replace = @() }
            if ($null -ne $joinRefused) { break }
        }
        if ($touchesIdentity -or $touchesSingletons) {
            $gates = Get-StampData 'gates'
            $enforcedVar = "TF_VAR_$($gates.enforce.ca_enforced_variable)"
            $caState = if ($vars.ContainsKey($enforcedVar) -and $vars[$enforcedVar] -eq 'true') { [string] $gates.enforce.ca_enabled_state } else { [string] (Get-StampData 'ca-templates').state.report_only }
            foreach ($p in @($s.ca_policies | Where-Object { (Test-StampPolicyName -Kind 'conditional-access-policy' -Name $_.displayName) })) {
                if ([string] $p.state -ne $caState -and -not $s.ca_state_stays) { $p.state = $caState; $s.calls += @("terraform ca-policy $($p.id) state=$caState") }
                $template = @((Get-StampData 'ca-templates').templates.Values | Where-Object { "$($gates.name_conflicts.policy_prefix): $($_.display_name)" -ceq $p.displayName })[0]
                if (-not $s.ca_platforms_stay) { $p.conditions.platforms = Get-FakePlatforms -Template $template -Enforced ($caState -ceq [string] $gates.enforce.ca_enabled_state) }
            }
        }
        if ($null -ne $sdChange -and $null -eq $joinRefused) {
            $s.singletons['/policies/identitySecurityDefaultsEnforcementPolicy'].isEnabled = $sdChange
            $s.calls += @("PATCH /policies/identitySecurityDefaultsEnforcementPolicy isEnabled=$sdChange (terraform)")
        }
        if ($s.egress_after_body) { $s.egress = $s.egress_after_body }
        if ($null -ne $joinRefused) { Save-FakeState $s; throw (New-Refusal 'terraform-failed' "refused: terraform apply (all) exited 1: $joinRefused (fake)") }
        if ($failsAfter) { Save-FakeState $s; throw (New-Refusal 'terraform-failed' "refused: terraform apply exited 1 after stage '$failsAfter' (fake)") }
        Write-FakeProgressRows -Rows $rows
        Save-FakeState $s; @{ resources_changed = $rows.Count; changes = @($rows) } }
    # Destroy in stages (identity objects first, Azure resources last), answering with the addresses each stage deleted (D4).
    # Within the identity stage the policies go first and the strength after them, as Terraform orders them (module.ca depends
    # on module.authstrength); the strength delete is refused while any Conditional Access policy still references it (A5,
    # Learn), and then no later stage runs. The VM's Entra device is NOT removed (A6): deleting a VM leaves its device object.
    # The destroyed Graph listing stays stale for listing_lag_polls calls.
    $terraform | Add-Member ScriptMethod Destroy { param($stages)
        $s = Read-FakeState
        $names = @()
        foreach ($st in @($stages | Where-Object { $null -ne $_ })) { $s.calls += @("terraform destroy $($st.name): $(@($st.arguments) -join ' ')"); $names += [string] $st.name }
        if ($names.Count -eq 0) { $names = @('all') }
        $before = @($s.stamp_objects)
        $a = Get-FakeTerraformAddresses -State $s
        $identity = @($a.singleton, $a.compliance, $a.updates) + @($a.catalog.Values) + @($a.policies.Values) + @($a.strength)
        $rows = @()
        foreach ($name in $names) {
            $scope = if ($name -eq 'identity') { $identity } else { @($s.tf_state) }
            $gone = @($s.tf_state | Where-Object { $_ -in $scope })
            if ($name -in @('identity', 'all')) {
                Remove-FakeStampIdentityObjects -State $s -KeepStrength
                $strength = @($s.auth_strengths | Where-Object { $_.displayName -eq (Get-FakeStampNames).strength.displayName })
                $users = @(foreach ($sp in $strength) { $s.ca_policies | Where-Object { $g = Get-ReadbackField -Object $_ -Name 'grantControls'; $st = if ($null -ne $g) { Get-ReadbackField -Object $g -Name 'authenticationStrength' } else { $null }; $null -ne $st -and [string] (Get-ReadbackField -Object $st -Name 'id') -eq [string] $sp.id } })
                if ($users.Count -gt 0) {
                    $gone = @($gone | Where-Object { $_ -ne $a.strength })
                    $s.tf_state = @($s.tf_state | Where-Object { $_ -notin $gone })
                    Save-FakeState $s
                    $refused = New-Refusal 'terraform-failed' "refused: terraform apply ($name) exited 1: $([string] (Get-FakeLiveService).facts.strength_delete_referenced.error) (fake; $($users.Count) polic$(if ($users.Count -eq 1) { 'y' } else { 'ies' }) outside the stamp)"
                    Set-FailedStageName -Exception $refused -Stage $name   # as the live client marks the stage it stopped in (B)
                    throw $refused
                }
                Remove-FakeStampIdentityObjects -State $s
            }
            if ($name -eq 'all') { Remove-FakeStampDeviceObjects -State $s; $s.azure_resources = @() }
            $s.tf_state = @($s.tf_state | Where-Object { $_ -notin $gone })
            $stageRows = @($gone | ForEach-Object { [ordered]@{ stage = $name; address = [string] $_; action = 'delete' } })
            foreach ($line in @(Get-TerraformChangeLines -Changes $stageRows)) { Write-StampLog $line }
            $rows += $stageRows
        }
        if ([int] $s.listing_lag_polls -gt 0 -and $before.Count -gt 0) { $s.stale_objects = $before; $s.stale_polls_left = [int] $s.listing_lag_polls }
        Write-FakeProgressRows -Rows $rows
        $s.calls += @('destroy'); Save-FakeState $s; @{ resources_changed = $rows.Count; changes = @($rows) } }

    # ARM (az) side: the signed-in account and the resource-group listing.
    $arm = [pscustomobject]@{ kind = 'fake'; name = 'Arm' }
    # GET /subscriptions/{id}/resourceGroups/{rg}/resources?$filter=tagName eq '<tag>' : the value array (id, type, tags).
    $arm | Add-Member ScriptMethod ListStampResources { param($resourceGroup, $tagKey)
        $s = Read-FakeState
        if ($s.list_resources_throws) { throw 'fake: GET resources failed (429 TooManyRequests)' }
        @($s.azure_resources | Where-Object { $_.resourceGroup -eq $resourceGroup -and $null -ne $_.tags -and $_.tags.Contains($tagKey) }) }

    # Status and the plan's encryption read (lib/clients/Arm.ps1): $null when the resource is not there.
    $arm | Add-Member ScriptMethod GetVirtualMachine { param($vmId)
        $s = Read-FakeState
        if ($s.vm_read_throws) { throw (New-Refusal 'forbidden' 'refused: ARM GetVirtualMachine answered 403 AuthorizationFailed (fake)') }
        if ($null -eq $s.vm -or @($s.azure_resources | Where-Object { $_.id -eq $vmId }).Count -eq 0) { return $null }
        if ($s.vm.Contains('next') -and -not $s.power_stuck) {
            if ([int] $s.vm.reads -gt 0) { $s.vm.reads = [int] $s.vm.reads - 1 }
            else {
                $s.vm.power_state = [string] $s.vm.next; $s.vm.Remove('next')
                if ($s.vm.power_state -eq 'running' -and $null -ne $s.session_host) { $s.session_host['reads'] = [int] $s.host_reads }
            }
            Save-FakeState $s
        }
        [ordered]@{ vm_id = [string] $s.vm.vm_id; power_state = [string] $s.vm.power_state; encryption_at_host = [bool] $s.vm.encryption_at_host } }
    $arm | Add-Member ScriptMethod GetSessionHost { param($hostPoolId, $name)
        $null = $hostPoolId, $name
        $s = Read-FakeState
        if ($null -eq $s.session_host) { return $null }
        if ($s.session_host.Contains('reads') -and -not $s.host_keeps_word) {
            # The agent reports in again some reads after the machine runs: the word and the heartbeat move together.
            if ([int] $s.session_host.reads -gt 0) { $s.session_host.reads = [int] $s.session_host.reads - 1; $s.session_host.status = 'Unavailable' }
            else { $s.session_host.Remove('reads'); $s.session_host.status = 'Available'; $s.session_host.last_heartbeat = (Get-FakeClockBase).AddSeconds([int] $s.clock_seconds).ToString('o') }
            Save-FakeState $s
        }
        [ordered]@{ status = [string] $s.session_host.status; last_heartbeat = [string] $s.session_host.last_heartbeat; assigned_user = [string] $s.session_host.assigned_user } }
    # stamp stop and stamp start: Azure takes the request (202) and goes on by itself. The service keeps the session host's last
    # word after a stop, as the live one does for some minutes.
    $arm | Add-Member ScriptMethod DeallocateVirtualMachine { param($vmId) Invoke-FakePowerAction -VmId $vmId -Action 'deallocate' -On 'deallocating' -Next 'deallocated' }
    $arm | Add-Member ScriptMethod StartVirtualMachine { param($vmId) Invoke-FakePowerAction -VmId $vmId -Action 'start' -On 'starting' -Next $(if ((Read-FakeState).start_falls_back) { 'deallocated' } else { 'running' }) }
    $arm | Add-Member ScriptMethod ListUserSessionStates { param($hostPoolId)
        $null = $hostPoolId
        $s = Read-FakeState
        if ($s.user_sessions_throw) { throw (New-Refusal 'forbidden' 'refused: ARM ListUserSessions answered 403 AuthorizationFailed (fake)') }
        @($s.user_sessions | ForEach-Object { [string] $_ }) }
    $arm | Add-Member ScriptMethod RestartVirtualMachine { param($vmId) $null = $vmId; $s = Read-FakeState; $s.calls += @('POST vm restart'); $s.app_reads = 0; Save-FakeState $s }
    # The Intune agent on the desktop, seen through the one look: what is assigned and published is installed after app_reads looks.
    $arm | Add-Member ScriptMethod ReadInstalledVersion { param($vmId, $upgradeCode)
        $null = $vmId
        $s = Read-FakeState
        if ($s.app_look_throws) { throw (New-Refusal 'app-look' 'refused: the look at the desktop gave no answer (fake)') }
        if ([int] $s.app_reads -gt 0) { $s.app_reads = [int] $s.app_reads - 1 }
        else {
            foreach ($a in @($s.win32_apps | Where-Object { $_.publishingState -eq 'published' -and @($_.assignments).Count -eq 1 })) {
                $m = $a.msiInformation
                if ([string] $a.assignments[0].intent -eq 'required') {
                    # A major upgrade takes the versions with the same upgrade code away and puts the new one there.
                    foreach ($k in @($s.installed.Keys)) { if ([string] $s.installed[$k].upgrade -ieq [string] $m.upgradeCode) { $s.installed.Remove($k) } }
                    $s.installed[[string] $m.productCode] = [ordered]@{ version = [string] $m.productVersion; upgrade = [string] $m.upgradeCode }
                } elseif ($s.installed.Contains([string] $m.productCode)) { $s.installed.Remove([string] $m.productCode) }   # uninstall: only the product code Intune knows
            }
        }
        Save-FakeState $s
        $have = @($s.installed.Values | Where-Object { [string] $_.upgrade -ieq [string] $upgradeCode } | ForEach-Object { [string] $_.version } | Sort-Object); if ($have.Count -gt 0) { $have -join ', ' } else { 'none' } }
    # GET the host pool: properties.customRdpProperty as the service holds it; $null when there is no host pool.
    $arm | Add-Member ScriptMethod GetHostPoolRdpProperties { param($hostPoolId)
        $s = Read-FakeState
        if ($s.Contains('host_pool_read_throws') -and $s.host_pool_read_throws) { throw (New-Refusal 'forbidden' 'refused: ARM GetHostPool answered 403 AuthorizationFailed (fake)') }
        if (@($s.azure_resources | Where-Object { $_.id -eq $hostPoolId }).Count -eq 0 -or -not $s.Contains('host_pool_rdp') -or $null -eq $s.host_pool_rdp) { return $null }
        [string] $s.host_pool_rdp }
    $arm | Add-Member ScriptMethod GetDesktopObjectId { param($applicationGroupId) $null = $applicationGroupId; 'd0d0d0d0-0000-4000-8000-00000000000d' }
    $arm | Add-Member ScriptMethod GetWorkspaceObjectId { param($workspaceId) $null = $workspaceId; 'e0e0e0e0-0000-4000-8000-00000000000e' }

    # The clock: a fixed base plus clock_seconds, so polls and windows are deterministic. Sleep advances it and records the call.
    $clock = [pscustomobject]@{ kind = 'fake'; name = 'Clock' }
    $clock | Add-Member ScriptMethod Now { return (Get-FakeClockBase).AddSeconds([int] (Read-FakeState).clock_seconds) }
    # The day the settings review's age is counted from: the shipped review's own day, so no test turns red on a calendar day;
    # review_age_days moves it.
    $clock | Add-Member ScriptMethod Today { return ([datetime]::ParseExact([string] (Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'data' 'settings-review.json') -Raw | ConvertFrom-Json -AsHashtable).day, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, 'AssumeUniversal, AdjustToUniversal')).AddDays([double] (Read-FakeState).review_age_days) }
    $clock | Add-Member ScriptMethod Sleep { param([int] $Seconds) $s = Read-FakeState; $s.calls += @("sleep $Seconds"); $s.clock_seconds = [int] $s.clock_seconds + $Seconds; Save-FakeState $s
        $delay = 0; $null = [int]::TryParse([string] $env:STAMP_FAKE_EVENT_DELAY_MS, [ref] $delay); if ($delay -gt 0) { Start-Sleep -Milliseconds $delay } }   # practice mode: a wait that can be watched

    # J10: the operator's delegated Graph and ARM client for stamp bootstrap and the plan-time identity check, the surface of
    # lib/identity/BootstrapClient.ps1 (Invoke, List, AccountShow) over the fake world; every POST and PUT counts as a write.
    $bootstrap = [pscustomobject]@{ kind = 'fake'; name = 'Bootstrap' }
    $bootstrap | Add-Member ScriptMethod Invoke { param([string] $Method, [string] $Url, [string] $BodyJson) Invoke-FakeBootstrapRequest -Method $Method -Url $Url -BodyJson $BodyJson }
    $bootstrap | Add-Member ScriptMethod List { param([string] $Url) @((Invoke-FakeBootstrapRequest -Method 'GET' -Url $Url -BodyJson $null).value) }
    $bootstrap | Add-Member ScriptMethod AccountShow { $s = Read-FakeState; if ($s.signed_out) { throw (New-Refusal 'operator-not-signed-in' 'refused: the stamp is not signed in') }; $s.account }
    # stamp signin: the two az calls are recorded; the fake account is what it already was, signed in again.
    $bootstrap | Add-Member ScriptMethod SignIn { param([string] $TenantId, [string] $SubscriptionId) $s = Read-FakeState; $s.calls += @("az login --tenant $TenantId", "az account set --subscription $SubscriptionId"); $s.signed_out = $false; Save-FakeState $s }
    $bootstrap | Add-Member ScriptMethod SignOut { $s = Read-FakeState; $s.calls += @('az account clear'); $s.signed_out = $true; Save-FakeState $s }
    # stamp connect: the launcher records what it was asked to open and opens nothing.
    $launcher = [pscustomobject]@{ kind = 'fake'; name = 'Launcher' }
    $launcher | Add-Member ScriptMethod HasHandler { param([string] $Scheme) $null = $Scheme; [bool] (Read-FakeState).ms_avd_handler }
    $launcher | Add-Member ScriptMethod Open { param([string] $Address) $s = Read-FakeState; $s.launcher_calls = @($s.launcher_calls) + @($Address); Save-FakeState $s }
    # J10: the signer entry (lib/clients/Tokens.ps1 New-StampSignerSource): Pair($values, $create, $held) -> @{ Signer; Info }, with
    # signers/software.ps1's rules: a named thumbprint, else one of the held ones, else EVERY create makes a new key, else a refusal.
    $signer = [pscustomobject]@{ kind = 'fake'; name = 'Signer' }
    $signer | Add-Member ScriptMethod Pair { param([hashtable] $values, [bool] $create, [string[]] $held)
        $named = if ($values.ContainsKey('signer_thumbprint')) { [string] $values['signer_thumbprint'] } else { '' }
        if ($named) {
            # As the live lookup (lib/clients/Tokens.ps1 Get-StampSignerPair): a certificate outside its dates can't sign in.
            $found = Find-FakeSignerPair -AnyOf @($named)
            $problem = Get-SignerCertificateDateProblem -Certificate $found.Info.Certificate
            if ($problem) { throw (New-Refusal 'signer-certificate-dates' "refused: $problem$(if ($found.Info.Certificate.NotAfter.ToUniversalTime() -le [datetime]::UtcNow) { '. The stamp''s own sign-in has ended: run stamp key to give this computer a new key' })") }
            return $found
        }
        if ($held) { return (Find-FakeSignerPair -AnyOf $held) }
        if ($create) { return (New-FakeSignerPair) }
        throw 'refused: software-signer-cert-unspecified: give -Thumbprint, or -Create to make a new key' }
    # stamp key and the status card: the surface of lib/clients/Tokens.ps1 New-StampSignerSource (Find, Open, New, Local, Token, Remove).
    $signer | Add-Member ScriptMethod Find { param([hashtable] $values)
        $named = if ($values.ContainsKey('signer_thumbprint')) { [string] $values['signer_thumbprint'] } else { '' }
        if (-not $named) { return $null }
        try { return (Find-FakeSignerPair -AnyOf @($named)) } catch { return $null } }
    $signer | Add-Member ScriptMethod Open { param([hashtable] $values, [string] $name, [string] $thumbprint)
        $null = $values
        $pair = Find-FakeSignerPair -AnyOf @($thumbprint)
        if ([string] $pair.Signer.Name -cne $name) { throw "refused: $name-signer-cert-missing: certificate $thumbprint is not a $name key in the fake store" }
        $problem = Get-SignerCertificateDateProblem -Certificate $pair.Info.Certificate
        if ($problem) { throw (New-Refusal 'signer-certificate-dates' "refused: $problem") }
        return $pair }
    $signer | Add-Member ScriptMethod New { param([hashtable] $values, [string] $name)
        $null = $values
        $s = Read-FakeState
        if ($name -ceq 'tpm' -and $s.ContainsKey('no_tpm') -and $s.no_tpm) { throw 'refused: tpm-signer-unavailable: the Microsoft Platform Crypto Provider is not available on this host (fake); the TPM signer never falls back to the software signer' }
        $stop = ([string] $s.key_stop_at -ceq 'new-after'); if ($stop) { $s.key_stop_at = '' }
        $s.calls += @("signer new $name"); Save-FakeState $s
        $made = New-FakeSignerPair -SignerName $name -Days $(if ($name -ceq 'tpm') { 360 } else { 30 })
        if ($stop) { throw 'the run was stopped right after the key was made (fake)' }
        return $made }
    $signer | Add-Member ScriptMethod Local { param([hashtable] $values)
        $null = $values
        @(Get-FakeSignerCertificates | ForEach-Object { [pscustomobject]@{ Signer = (Get-FakeSignerName -Thumbprint $_.Thumbprint); Thumbprint = [string] $_.Thumbprint; NotBefore = $_.NotBefore.ToUniversalTime(); NotAfter = $_.NotAfter.ToUniversalTime() } } | Sort-Object NotBefore -Descending) }
    $signer | Add-Member ScriptMethod Token { param([hashtable] $values, $pair, [string] $resource)
        $null = $values
        return (Request-FakeStampToken -Thumbprint ([string] $pair.Info.Thumbprint) -Certificate $pair.Info.Certificate -Resource $resource) }
    $signer | Add-Member ScriptMethod Remove { param([hashtable] $values, [string] $thumbprint)
        $null = $values
        $s = Read-FakeState
        if ($s.ContainsKey('key_store_delete_fails') -and $s.key_store_delete_fails) { throw 'the fake store refuses the delete' }
        $s.calls += @("signer remove $thumbprint"); Save-FakeState $s
        return (Remove-FakeSignerCertificate -Thumbprint $thumbprint) }
    # Intune's Win32 apps, as strict as the service: no assignment before the app is published, no content without a commit whose
    # encryption info fits the uploaded bytes.
    $apps = [pscustomobject]@{ kind = 'fake'; name = 'Apps' }
    $apps | Add-Member ScriptMethod List { $s = Read-FakeState; if ($s.app_forbidden) { throw (New-Refusal 'forbidden' 'refused: Intune apps List answered 403 Forbidden (fake)') }; @($s.win32_apps) }
    $apps | Add-Member ScriptMethod Get { param($id) (Get-FakeApp -State (Read-FakeState) -Id $id) }
    $apps | Add-Member ScriptMethod Create { param($body)
        $s = Read-FakeState
        $a = [ordered]@{ id = [guid]::NewGuid().ToString(); publishingState = 'notPublished'; committedContentVersion = $null; lastModifiedDateTime = '2026-12-21T12:00:00Z'; assignments = @(); versions = [ordered]@{} }
        foreach ($k in $body.Keys) { $a[$k] = $body[$k] }
        $s.win32_apps = @($s.win32_apps) + @($a); $s.calls += @('POST app'); Save-FakeState $s; $a.id }
    $apps | Add-Member ScriptMethod Update { param($id, $body)
        $s = Read-FakeState; $a = Get-FakeApp -State $s -Id $id
        if ($body.Contains('committedContentVersion') -and -not ($a.versions.Contains([string] $body.committedContentVersion) -and $a.versions[[string] $body.committedContentVersion].state -eq 'commitFileSuccess')) { throw (New-Refusal 'http-400' 'refused: Intune apps Update answered 400: the content version is not committed (fake)') }
        foreach ($k in $body.Keys) { $a[$k] = $body[$k] }
        if ($a.committedContentVersion -and -not $s.app_publish_never) { $a.publishingState = 'published' }
        $s.calls += @("PATCH app $($body.msiInformation.productVersion)"); Save-FakeState $s }
    $apps | Add-Member ScriptMethod Delete { param($id) $s = Read-FakeState; $s.win32_apps = @($s.win32_apps | Where-Object { $_.id -ne $id }); $s.calls += @('DELETE app'); Save-FakeState $s }
    $apps | Add-Member ScriptMethod ListAssignments { param($id) @((Get-FakeApp -State (Read-FakeState) -Id $id).assignments) }
    $apps | Add-Member ScriptMethod Assign { param($id, $body)
        $s = Read-FakeState; $a = Get-FakeApp -State $s -Id $id
        if ($a.publishingState -ne 'published') { throw (New-Refusal 'http-400' 'refused: Intune apps Assign answered 400: the app is not published (fake)') }
        $a.assignments = @($body.mobileAppAssignments); $s.calls += @("POST app assign $($body.mobileAppAssignments[0].intent)"); Save-FakeState $s }
    $apps | Add-Member ScriptMethod CreateVersion { param($id)
        $s = Read-FakeState; $a = Get-FakeApp -State $s -Id $id
        $n = [string] (1 + $a.versions.Count); $a.versions[$n] = [ordered]@{ state = ''; blocks = [ordered]@{}; file = $null }; Save-FakeState $s; $n }
    $apps | Add-Member ScriptMethod CreateFile { param($id, $version, $body)
        $s = Read-FakeState; $v = (Get-FakeApp -State $s -Id $id).versions[[string] $version]
        $v.file = $body; $v.state = 'azureStorageUriRequestPending'; Save-FakeState $s; "file-$version" }
    $apps | Add-Member ScriptMethod GetFile { param($id, $version, $file)
        $null = $file
        $s = Read-FakeState; $v = (Get-FakeApp -State $s -Id $id).versions[[string] $version]
        $now = $(if ($s.app_file_state) { [string] $s.app_file_state } else { [string] $v.state })
        if ($v.state -eq 'azureStorageUriRequestPending') { $v.state = 'azureStorageUriRequestSuccess' } elseif ($v.state -eq 'commitFilePending') { $v.state = 'commitFileSuccess' }
        Save-FakeState $s
        [ordered]@{ state = $now; address = "https://fake.blob.core.windows.net/$id/$version`?sig=fake" } }
    $apps | Add-Member ScriptMethod UploadBlock { param($address, $block, [byte[]] $bytes) [System.IO.File]::WriteAllBytes((Get-FakeBlobPath -Address $address -Block $block), $bytes) }
    $apps | Add-Member ScriptMethod CommitBlocks { param($address, $blocks)
        $all = [System.IO.MemoryStream]::new()
        foreach ($b in $blocks) { $part = [System.IO.File]::ReadAllBytes((Get-FakeBlobPath -Address $address -Block $b)); $all.Write($part, 0, $part.Length) }
        [System.IO.File]::WriteAllBytes((Get-FakeBlobPath -Address $address -Block 'all'), $all.ToArray()) }
    $apps | Add-Member ScriptMethod CommitFile { param($id, $version, $file, $body)
        $null = $file
        $s = Read-FakeState; $v = (Get-FakeApp -State $s -Id $id).versions[[string] $version]
        $why = Test-FakeAppContent -Path (Get-FakeBlobPath -Address "https://fake.blob.core.windows.net/$id/$version`?sig=fake" -Block 'all') -File $v.file -Info $body.fileEncryptionInfo
        $v.state = $(if ($why) { 'commitFileFailed' } else { 'commitFilePending' }); $s.calls += @("commit $(if ($why) { $why } else { 'ok' })"); Save-FakeState $s }
    # The MSI reader: a fake MSI is a JSON file with the properties.
    $msi = [pscustomobject]@{ kind = 'fake'; name = 'Msi' }
    $msi | Add-Member ScriptMethod Read { param([string] $Path) Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable }
    # stamp new-version: the tag the fake state holds (none: nothing is known); every question is recorded.
    $releases = [pscustomobject]@{ kind = 'fake'; name = 'Releases' }
    $releases | Add-Member ScriptMethod LatestTag { $s = Read-FakeState; $s.calls += @('GET latest release'); Save-FakeState $s; return [string] $(if ($s.ContainsKey('latest_release_tag')) { $s.latest_release_tag } else { '' }) }
    # stamp tools on the fakes: the practice world needs no Terraform and no Azure CLI, so both are there and right unless the
    # fake state says otherwise (tools_missing: names). Get() fetches nothing: it only takes the name off that list.
    $tools = [pscustomobject]@{ kind = 'fake'; name = 'Tools' }
    $tools | Add-Member ScriptMethod Where { return '' }
    $tools | Add-Member ScriptMethod Status {
        $s = Read-FakeState
        $gone = @($(if ($s.ContainsKey('tools_missing')) { $s.tools_missing } else { @() }))
        return @(foreach ($n in @(Get-StampToolNames)) { $row = Get-StampToolRow -Name $n; $there = ($n -notin $gone); [ordered]@{ name = $n; label = [string] $row.label; version = [string] $row.version; state = $(if ($there) { 'right' } else { 'missing' }); found = $(if ($there) { [string] $row.version } else { '' }); source = $(if ($there) { 'own' } else { '' }); path = $(if ($there) { "fake-$n" } else { $null }); needed = (-not $there) } })
    }
    $tools | Add-Member ScriptMethod Get {
        param([string] $Name, [scriptblock] $OnStep)
        $s = Read-FakeState
        $s.calls += @("GET tool $Name")
        $s['tools_missing'] = @(@($(if ($s.ContainsKey('tools_missing')) { $s.tools_missing } else { @() })) | Where-Object { $_ -ne $Name })
        Save-FakeState $s
        if ($OnStep) { & $OnStep 'fetch' 100 $Name }
        return 'fetched'
    }
    return @{ tools = $tools; releases = $releases; apps = $apps; msi = $msi; graph = $graph; operator = $operator; storage = $storage; network = $network; terraform = $terraform; arm = $arm; bootstrap = $bootstrap; signer = $signer; clock = $clock; launcher = $launcher }
}

function Get-FakeStampClientId { return '0c0c0c0c-0000-4000-8000-00000000000c' }
function Get-FakeGraphServicePrincipalId { return 'aaaaaaaa-0000-0000-0000-000000000003' }

function Get-FakeSignerPath { return (Join-Path (Split-Path -Parent (Get-FakeStatePath)) 'fake-signer.json') }

function Get-FakeSignerStore {
    # fake-signer.json: pfx (the certificates with their keys, oldest first) and signers (thumbprint -> the signer that made it).
    $path = Get-FakeSignerPath
    if (-not (Test-Path -LiteralPath $path)) { return @{ pfx = @(); signers = @{} } }
    $d = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
    if (-not $d.ContainsKey('signers') -or $null -eq $d.signers) { $d['signers'] = @{} }
    $d['pfx'] = @($d.pfx)
    return $d
}

function Save-FakeSignerStore { param([Parameter(Mandatory)] $Store) [System.IO.File]::WriteAllText((Get-FakeSignerPath), ($Store | ConvertTo-Json -Depth 4)) }

function Get-FakeSignerCertificates {
    # The fake world's key store: every certificate made in this fake state dir, oldest first, kept in fake-signer.json (PFXs,
    # test-only, documentation world) so every stamp.ps1 process of a test sees the same store. Never a certificate store and
    # never a TPM. Callers wrap the result in @().
    return @(foreach ($p in @((Get-FakeSignerStore).pfx)) { [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String([string] $p), [string] '', [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable) })
}

function Get-FakeSignerName {
    # Which signer made a certificate of the fake store: 'fake' for the ones the fake world started with (as before), else the name given at New.
    param([Parameter(Mandatory)][string] $Thumbprint)
    $signers = (Get-FakeSignerStore).signers
    if ($signers.ContainsKey($Thumbprint)) { return [string] $signers[$Thumbprint] }
    return 'fake'
}

function ConvertTo-FakeSignerPair {
    param([Parameter(Mandatory)] $Certificate)
    # NewAssertion: the fake signer signs with the certificate's own key (PS256), so stamp key's probe runs the real assertion code.
    $newAssertion = {
        param([Parameter(Mandatory)] $SignerInfo, [Parameter(Mandatory)][string] $ClientId, [Parameter(Mandatory)][string] $Audience, [int] $LifetimeSeconds)
        $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2] $SignerInfo.Certificate
        $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
        $sign = { param([byte[]] $Bytes) $key.SignData($Bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss) }.GetNewClosure()
        New-ClientAssertion -Certificate $cert -ClientId $ClientId -Audience $Audience -LifetimeSeconds $LifetimeSeconds -SignBytes $sign -Algorithm 'PS256'
    }
    # Provider: where the key lies, as the live signers read it from the key. The fake world's first keys are software keys.
    $name = Get-FakeSignerName -Thumbprint $Certificate.Thumbprint
    $settings = Get-SignerSettings
    $provider = if ($name -ceq 'tpm') { [string] $settings.tpm.provider } else { [string] $settings.software.provider }
    return [pscustomobject]@{
        Signer = [pscustomobject]@{ Name = $name; NewAssertion = $newAssertion }
        Info   = [pscustomobject]@{ Signer = 'fake'; Provider = $provider; KeySource = 'fake-world'; Certificate = $Certificate; Thumbprint = $Certificate.Thumbprint; ThumbprintSha256 = (Get-CertificateThumbprintSha256 -Certificate $Certificate); NotAfter = $Certificate.NotAfter.ToUniversalTime(); Exportable = $true; TestOnly = $true }
    }
}

function New-FakeSignerPair {
    # A create: a NEW key and self-signed certificate every time, added to the store, as New-SelfSignedCertificate does.
    # -SignerName: which signer made it ('fake' as before; stamp key asks for 'tpm'). -Days: its lifetime; -EndedDaysAgo: a
    # certificate whose last day lies that many days back (the day after the end).
    param([string] $SignerName = 'fake', [int] $Days = 30, [int] $EndedDaysAgo = 0)
    $store = Get-FakeSignerStore
    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=avd-stamp identity (fake world)', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)
    $now = [datetime]::UtcNow
    $cert = if ($EndedDaysAgo -gt 0) { $request.CreateSelfSigned($now.AddDays(-$EndedDaysAgo - 30), $now.AddDays(-$EndedDaysAgo)) } else { $request.CreateSelfSigned($now.AddMinutes(-5), $now.AddDays($Days)) }
    $store.pfx = @($store.pfx) + @([Convert]::ToBase64String($cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, '')))
    if ($SignerName -cne 'fake') { $store.signers[[string] $cert.Thumbprint] = $SignerName }
    Save-FakeSignerStore -Store $store
    return (ConvertTo-FakeSignerPair -Certificate $cert)
}

function Remove-FakeSignerCertificate {
    # The certificate and its key leave the fake store together. Returns $true when it is gone.
    param([Parameter(Mandatory)][string] $Thumbprint)
    $store = Get-FakeSignerStore
    $keep = @(); foreach ($p in @($store.pfx)) { $c = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String([string] $p), [string] '', [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable); if ($c.Thumbprint -ne $Thumbprint) { $keep += $p } }
    $store.pfx = @($keep); $null = $store.signers.Remove($Thumbprint)
    Save-FakeSignerStore -Store $store
    return (@(Get-FakeSignerCertificates | Where-Object { $_.Thumbprint -eq $Thumbprint }).Count -eq 0)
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

function Request-FakeStampToken {
    # The token endpoint, as strict as Entra: the stamp identity's app must carry the certificate (else AADSTS700027), the
    # certificate must be inside its dates (else AADSTS700027 too: Microsoft says "expired" for both), and a certificate that
    # was just added is not known for key_proof_lag requests. Every request is recorded (token_calls: resource and thumbprint).
    param([Parameter(Mandatory)][string] $Thumbprint, [Parameter(Mandatory)] $Certificate, [Parameter(Mandatory)][string] $Resource)
    $s = Read-FakeState
    $s.token_calls = @($s.token_calls) + @("$Resource $Thumbprint")
    if ([string] $s.key_stop_at -ceq 'token') { $s.key_stop_at = ''; Save-FakeState $s; throw 'the run was stopped while the new key was being proven (fake)' }
    $app = @($s.apps | Where-Object { $_.appId -eq (Get-FakeStampClientId) })
    $onApp = ($app.Count -eq 1 -and @($app[0].keyCredentials | Where-Object { [string] $_.customKeyIdentifier -eq $Thumbprint }).Count -gt 0)
    $isNew = (@($s.key_new_rows) -contains $Thumbprint)
    $why = $null
    if (-not $onApp) { $why = "AADSTS700027: The certificate with identifier used to sign the client assertion is not registered on application. [Reason - The key was not found., Thumbprint of key used by client: '$Thumbprint']" }
    elseif ($null -ne (Get-SignerCertificateDateProblem -Certificate $Certificate)) { $why = "AADSTS700027: Client assertion failed signature validation. [Reason - The key used is expired., Thumbprint of key used by client: '$Thumbprint']" }
    elseif ($isNew -and [string] $s.key_proof_error) { $why = [string] $s.key_proof_error }
    elseif ($isNew -and ($s.key_never_accepted -or [int] $s.key_proof_lag -gt 0)) {
        if ([int] $s.key_proof_lag -gt 0) { $s.key_proof_lag = [int] $s.key_proof_lag - 1 }
        $why = "AADSTS700027: The certificate with identifier used to sign the client assertion is not registered on application. [Reason - The key was not found., Thumbprint of key used by client: '$Thumbprint']"
    }
    Save-FakeState $s
    if ($why) { throw (New-Refusal 'token-request-failed' "refused: the token request for $Resource answered 401; the stamp identity could not sign in. Microsoft says: invalid_client: $why") }
    return $true
}

function New-FakeOtherComputerCertificate {
    # A certificate whose key is on ANOTHER computer: it is never in this fake world's store.
    param([int] $Days = 360)
    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=avd-stamp identity another computer (fake world)', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $now = [datetime]::UtcNow
    $cert = if ($Days -lt 0) { $request.CreateSelfSigned($now.AddDays($Days - 30), $now.AddDays($Days)) } else { $request.CreateSelfSigned($now.AddMinutes(-5), $now.AddDays($Days)) }
    return [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert))
}

function ConvertTo-FakeKeyCredential {
    # What Graph holds for an uploaded certificate: customKeyIdentifier (the SHA-1 thumbprint, 40 hex characters), keyId, type, usage, displayName, its dates.
    param([Parameter(Mandatory)] $Certificate, [string] $DisplayName = '')
    # In the fake STATE the row holds its key (the public certificate); the LIST answer strips it, the single GET gives it.
    return [ordered]@{ customKeyIdentifier = [string] $Certificate.Thumbprint; keyId = [guid]::NewGuid().ToString(); type = 'AsymmetricX509Cert'; usage = 'Verify'; displayName = $DisplayName; startDateTime = $Certificate.NotBefore.ToUniversalTime().ToString('o'); endDateTime = $Certificate.NotAfter.ToUniversalTime().ToString('o'); key = [Convert]::ToBase64String($Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)) }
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
    $s = Read-FakeState
    # As live: without the person's sign-in the Azure CLI has no token, and nothing is asked.
    if ($s.signed_out) { throw (New-Refusal 'operator-not-signed-in' 'refused: the stamp is not signed in') }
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
            if ($appIdFilter -eq '9cdead84-a844-4324-93f2-b2e6bb768d07') {
                # The Azure Virtual Desktop service principal: there after the provider is registered, which can lag.
                if ([int] $s.avd_sp_lag_polls -gt 0) { $s.avd_sp_lag_polls = [int] $s.avd_sp_lag_polls - 1; Save-FakeState $s; return (& $out @()) }
                return (& $out @($s.avd_service_principals))
            }
            return (& $out @($s.sps | Where-Object { ($null -eq $appIdFilter -or $_.appId -eq $appIdFilter) -and ($null -eq $nameFilter -or $_.displayName -ceq $nameFilter) }))
        }
        "^GET $G/users$" {
            $upnFilter = if ($query -match "userPrincipalName eq '((?:[^']|'')*)'") { $Matches[1].Replace("''", "'") } else { $null }
            return (& $out @($s.directory_users | Where-Object { $_.userPrincipalName -ieq $upnFilter } | ForEach-Object { [ordered]@{ id = $_.id; userPrincipalName = $_.userPrincipalName; userType = $_.userType; accountEnabled = $_.accountEnabled } }))
        }
        "^GET $G/users/([^/]+)/licenseDetails$" {
            $u = @($s.directory_users | Where-Object { $_.id -ceq $Matches[1] })[0]
            return (& $out @([ordered]@{ id = 'x'; servicePlans = @($u.licences | ForEach-Object { [pscustomobject]@{ servicePlanId = $_; provisioningStatus = 'Success' } }) }))
        }
        "^GET $G/reports/authenticationMethods/userRegistrationDetails/([^/]+)$" {
            $u = @($s.directory_users | Where-Object { $_.id -ceq $Matches[1] })[0]
            if ([string] $u.mfa -eq 'unread') { throw (New-Refusal 'forbidden' 'refused: 403') }
            return [pscustomobject]@{ id = $u.id; isMfaRegistered = [bool] $u.mfa }
        }
        "^GET $G/users/([^/]+)/transitiveMemberOf/microsoft\.graph\.directoryRole$" {
            throw (New-Refusal 'bad-request' 'refused: 400: an OData cast needs ConsistencyLevel: eventual and $count')
        }
        "^GET $G/users/([^/]+)/transitiveMemberOf$" {
            # Everybody is in a group; a role stands beside it, told apart by @odata.type only.
            $u = @($s.directory_users | Where-Object { $_.id -ceq $Matches[1] })[0]
            return (& $out @(@([pscustomobject]@{ '@odata.type' = '#microsoft.graph.group'; id = 'g'; displayName = 'Everybody' }) + @($u.admin_roles | ForEach-Object { [pscustomobject]@{ '@odata.type' = '#microsoft.graph.directoryRole'; id = 'r'; displayName = $_ } })))
        }
        "^GET $G/applications$" {
            # A LIST: every keyCredentials row comes back with key null (Learn, keyCredential: key is returned only for a single object).
            $rows = @($s.apps | Where-Object { ($null -eq $appIdFilter -or $_.appId -eq $appIdFilter) -and ($null -eq $nameFilter -or $_.displayName -ceq $nameFilter) } | ForEach-Object {
                    $copy = [ordered]@{}; foreach ($k in @($_.Keys)) { $copy[$k] = $_[$k] }
                    $copy['keyCredentials'] = @(foreach ($kc in @($_.keyCredentials)) { $row = [ordered]@{}; foreach ($k in @($kc.Keys)) { $row[$k] = $kc[$k] }; $row['key'] = $null; [pscustomobject] $row })
                    $copy })
            return (& $out $rows)
        }
        "^GET $G/applications/([^/]+)$" {
            $hit = @($s.apps | Where-Object { $_.id -ceq $Matches[1] })
            if ($hit.Count -ne 1) { throw (New-Refusal 'not-found' "refused: bootstrap GET $path answered 404 Request_ResourceNotFound") }
            $copy = [ordered]@{}; foreach ($k in @($hit[0].Keys)) { $copy[$k] = $hit[0][$k] }
            $first = $true
            $held = @($hit[0].keyCredentials)
            if ($s.ContainsKey('key_stale_rows') -and $null -ne $s.key_stale_rows -and [int] $s.key_stale_reads -gt 0) {
                # The list as it was before the PATCH, for key_stale_reads reads.
                $held = @($s.key_stale_rows); $s.key_stale_reads = [int] $s.key_stale_reads - 1
                if ([int] $s.key_stale_reads -eq 0) { $s.key_stale_rows = $null }
                $s.calls += @('GET application (stale)'); Save-FakeState $s
            }
            $copy['keyCredentials'] = @(foreach ($kc in @($held)) { $row = [ordered]@{}; foreach ($k in @($kc.Keys)) { $row[$k] = $kc[$k] }; if ($first -and $s.key_single_get_without_key) { $row['key'] = $null }; $first = $false; [pscustomobject] $row })
            return [pscustomobject] $copy
        }
        "^PATCH $G/applications/([^/]+)$" {
            # keyCredentials REPLACES the whole list (Learn, applications-how-to-add-certificate). A row without its key is a 400.
            $hit = @($s.apps | Where-Object { $_.id -ceq $Matches[1] })
            if ($hit.Count -ne 1) { throw (New-Refusal 'not-found' "refused: bootstrap PATCH $path answered 404 Request_ResourceNotFound") }
            if ($null -eq $body -or -not $body.ContainsKey('keyCredentials')) { throw "fake bootstrap: PATCH $path without keyCredentials is not modelled" }
            if ([string] $s.key_stop_at -ceq 'patch-before') { $s.key_stop_at = ''; Save-FakeState $s; throw 'the run was stopped before the PATCH was sent (fake)' }
            $before = @($hit[0].keyCredentials)
            $had = @($before | ForEach-Object { [string] $_.customKeyIdentifier })
            $rows = @(foreach ($k in @($body.keyCredentials)) {
                    if ([string]::IsNullOrWhiteSpace([string] $k.key)) { throw (New-Refusal 'bad-request' "refused: bootstrap PATCH $path answered 400 KeyCredentialsInvalidKey") }
                    $c = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String([string] $k.key))
                    $row = ConvertTo-FakeKeyCredential -Certificate $c -DisplayName ([string] $k.displayName)
                    if ($k.ContainsKey('keyId') -and $k.keyId) { $row.keyId = [string] $k.keyId }
                    $row })
            $added = @($rows | Where-Object { $had -notcontains [string] $_.customKeyIdentifier })
            $hit[0].keyCredentials = @($rows)
            if ($s.ContainsKey('key_stale_reads') -and [int] $s.key_stale_reads -gt 0) { $s.key_stale_rows = @($before) }
            $s.key_new_rows = @($s.key_new_rows) + @($added | ForEach-Object { [string] $_.customKeyIdentifier })
            if ($s.key_other_pc_patch) {
                # Another computer's PATCH lands right after this one, built from the list as it was before: its own row is there, ours is gone.
                $other = New-FakeOtherComputerCertificate
                $hit[0].keyCredentials = @($before) + @((ConvertTo-FakeKeyCredential -Certificate $other -DisplayName 'stamp computer OTHER-PC'))
                $s.key_other_pc_patch = $false
            }
            $stopAfter = ([string] $s.key_stop_at -ceq 'patch-after'); if ($stopAfter) { $s.key_stop_at = '' }
            & $write "PATCH applications $($hit[0].id) keyCredentials=$(@($body.keyCredentials).Count)"
            if ($stopAfter) { throw 'the run was stopped right after the PATCH landed (fake)' }
            return $null
        }
        "^POST $G/applications$" {
            $keys = @(foreach ($k in @($body.keyCredentials)) { $der = [Convert]::FromBase64String([string] $k.key); $c = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($der); ConvertTo-FakeKeyCredential -Certificate $c -DisplayName ([string] $k.displayName) })
            $app = [ordered]@{ id = [guid]::NewGuid().ToString(); appId = [guid]::NewGuid().ToString(); displayName = [string] $body.displayName; signInAudience = [string] $body.signInAudience; passwordCredentials = @($body.passwordCredentials); keyCredentials = $keys }
            $s.apps = @($s.apps) + @($app); & $write "POST applications $($app.id)"
            return [pscustomobject] $app
        }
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
        "^GET $G/me$" { return [pscustomobject]@{ id = [string] $s.operator_object_id; userPrincipalName = [string] $s.operator_upn } }
        "^GET $G/servicePrincipals\(appId='([^']+)'\)/remoteDesktopSecurityConfiguration$" {
            if ([string] $s.remote_sign_in -eq 'refused') { throw (New-Refusal 'forbidden' "refused: bootstrap GET $path answered 403 Authorization_RequestDenied") }
            return [pscustomobject]@{ id = 'config'; isRemoteDesktopProtocolEnabled = [bool] $s.remote_sign_in }
        }
        '^GET https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.Features/providers/([^/]+)/features/([^/]+)$' {
            $key = "$($Matches[1])/$($Matches[2])"
            if ($s.feature_read_throws) { throw (New-Refusal 'forbidden' "refused: bootstrap GET $path answered 403 AuthorizationFailed") }
            if (-not $s.features.Contains($key)) { throw (New-Refusal 'not-found' "refused: bootstrap GET $path answered 404 FeatureNotFound") }
            $now = [string] $s.features[$key]
            if ($now -eq 'Registering' -and [int] $s.feature_registering_reads -ge 0) {
                if ([int] $s.feature_registering_reads -eq 0) { $s.features[$key] = 'Registered'; $now = 'Registered' } else { $s.feature_registering_reads = [int] $s.feature_registering_reads - 1 }
                Save-FakeState $s
            }
            return [pscustomobject]@{ name = $key; properties = [pscustomobject]@{ state = $now } }
        }
        '^POST https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.Features/providers/([^/]+)/features/([^/]+)/register$' {
            $key = "$($Matches[1])/$($Matches[2])"; $s.features[$key] = 'Registering'; & $write "POST feature register $key"
            return [pscustomobject]@{ name = $key; properties = [pscustomobject]@{ state = 'Registering' } }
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
            # A member reference is a directory object id. A device's deviceId is another value: the service finds no such object.
            if (@($(if ($s.Contains('devices')) { $s.devices } else { @() }) | Where-Object { [string] $_.deviceId -eq $member -and [string] $_.id -ne $member }).Count -gt 0) {
                throw (New-Refusal 'not-found' "refused: bootstrap POST $path answered $([string] (Get-FakeLiveService).facts.group_member_is_directory_object.error) (fake)")
            }
            if (@($g[0].members) -contains $member) { throw (New-Refusal 'http-400' "refused: bootstrap POST $path answered 400 Request_BadRequest: One or more added object references already exist for the following modified properties: 'members'. (fake)") }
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

function Get-FakeApp {
    param([Parameter(Mandatory)] $State, [Parameter(Mandatory)][string] $Id)
    $hit = @($State.win32_apps | Where-Object { $_.id -eq $Id })
    if ($hit.Count -ne 1) { throw (New-Refusal 'not-found' 'refused: Intune apps answered 404 ResourceNotFound (fake)') }
    return $hit[0]
}

function Get-FakeBlobPath {
    param([Parameter(Mandatory)][string] $Address, [Parameter(Mandatory)][string] $Block)
    $dir = Join-Path (Split-Path -Parent (Get-FakeStatePath)) ('blob' + ((([uri] $Address).AbsolutePath) -replace '[^A-Za-z0-9\-]', '-'))
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir ($Block -replace '[^A-Za-z0-9]', '_'))
}

function Test-FakeAppContent {
    # What the service does with an uploaded file: sizes, the HMAC over IV and cipher text, the decryption, the digest of the zip,
    # and the setup file in it. Written from Microsoft's sample, not from lib/App.ps1. Returns '' or what does not fit.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)] $File, [Parameter(Mandatory)] $Info)
    $all = [System.IO.File]::ReadAllBytes($Path)
    if ($all.Length -ne [long] $File.sizeEncrypted) { return 'sizeEncrypted' }
    $hmac = [System.Security.Cryptography.HMACSHA256]::new([Convert]::FromBase64String([string] $Info.macKey))
    $mac = $hmac.ComputeHash($all, 32, $all.Length - 32)
    if ([Convert]::ToBase64String($mac) -cne [string] $Info.mac -or [Convert]::ToBase64String($all[0..31]) -cne [string] $Info.mac) { return 'mac' }
    if ([Convert]::ToBase64String($all[32..47]) -cne [string] $Info.initializationVector) { return 'iv' }
    $aes = [System.Security.Cryptography.Aes]::Create(); $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'
    $key = [Convert]::FromBase64String([string] $Info.encryptionKey)
    if ($key.Length -ne 32) { return 'key length' }
    try { $plain = $aes.CreateDecryptor($key, [byte[]] $all[32..47]).TransformFinalBlock($all, 48, $all.Length - 48) } catch { return 'decrypt' }
    if ($plain.Length -ne [long] $File.size) { return 'size' }
    if ([Convert]::ToBase64String([System.Security.Cryptography.SHA256]::Create().ComputeHash($plain)) -cne [string] $Info.fileDigest) { return 'digest' }
    if ([string] $Info.profileIdentifier -cne 'ProfileVersion1' -or [string] $Info.fileDigestAlgorithm -cne 'SHA256') { return 'profile' }
    $zip = [System.IO.Compression.ZipArchive]::new([System.IO.MemoryStream]::new($plain))
    if (@($zip.Entries).Count -ne 1 -or $zip.Entries[0].FullName -cne 'package.msi') { return 'zip' }
    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($zip.Entries[0], "$Path.msi", $true)
    return ''
}

function Invoke-FakePowerAction {
    # POST {vm}/start or /deallocate: 404 for a VM that is not there, 403 without the role, else 202 and the VM is on its way.
    param([Parameter(Mandatory)][string] $VmId, [Parameter(Mandatory)][string] $Action, [Parameter(Mandatory)][string] $On, [Parameter(Mandatory)][string] $Next)
    $s = Read-FakeState
    $s.calls += @("POST vm $Action"); Save-FakeState $s
    if ($s.power_forbidden) { throw (New-Refusal 'forbidden' "refused: ARM $Action answered 403 AuthorizationFailed (fake)") }
    if ($null -eq $s.vm -or @($s.azure_resources | Where-Object { $_.id -eq $VmId }).Count -eq 0) { throw (New-Refusal 'not-found' "refused: ARM $Action answered 404 ResourceNotFound (fake)") }
    $s.vm.power_state = $On; $s.vm['next'] = $Next; $s.vm['reads'] = [int] $s.power_reads
    Save-FakeState $s
}

function Get-FakeClockBase { return [datetime]::new(2026, 12, 21, 12, 0, 0, [System.DateTimeKind]::Utc) }

function Get-FakeLiveService {
    # What the live service does, with a source per fact (tests/pester/fakes/live-service.json). The fakes take every limit
    # from here and NEVER from data/*.json: a wrong value in data must not move the fake's limit with it.
    return (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'live-service.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 16)
}

function Get-FakeVmName { return [string] (Get-StampData 'avd').session_host.vm_name }   # the one source of the VM's name (C1)

function Get-FakeTerraformAddresses {
    # The Terraform addresses of what the stamp makes, as the root module names them (modules/authstrength, ca, intune,
    # tenant-singletons, avd). The AVD module is stood for by its host pool, its VM and the VM's Entra join extension.
    # -State: the fake world, for the profile its plan saw: the compliance policy's instance key follows the settings the
    # profile leaves out (modules/intune compliance_shape). Without it, the test worlds' default profile.
    param([AllowNull()] $State)
    $names = Get-FakeStampNames
    $profileName = if ($null -ne $State -and $State.Contains('tf_values') -and $null -ne $State.tf_values -and $State.tf_values.Contains('profile')) { [string] $State.tf_values.profile } else { 'personal-research' }
    $policies = [ordered]@{}; foreach ($k in $names.policies.Keys) { $policies[$k] = "module.ca.azuread_conditional_access_policy.this[`"$k`"]" }
    $catalog = [ordered]@{}; foreach ($k in $names.catalog.Keys) { $catalog[$k] = "module.intune.msgraph_resource.catalog[`"$k`"]" }
    return [ordered]@{
        strength   = 'module.authstrength.msgraph_resource.strength'
        policies   = $policies
        compliance = (Get-FakeComplianceAddress -ProfileName $profileName)
        updates    = 'module.intune.msgraph_resource.updates'
        catalog    = $catalog
        singleton  = 'module.tenant_singletons.msgraph_update_resource.security_defaults[0]'
        host_pool  = 'module.avd.azurerm_virtual_desktop_host_pool.this'
        vm         = 'module.avd.azurerm_windows_virtual_machine.session_host'
        join       = 'module.avd.azurerm_virtual_machine_extension.entra_join[0]'
        token      = 'module.avd.azurerm_virtual_desktop_host_pool_registration_info.this[0]'
        agent_run  = 'module.avd.azurerm_virtual_machine_run_command.register_session_host'
        password   = 'module.avd.random_password.admin'   # its NAME holds a word the bundle scan forbids
        roles      = [ordered]@{
            application_group = 'module.avd.azurerm_role_assignment.desktop_user_application_group[0]'
            virtual_machine   = 'module.avd.azurerm_role_assignment.desktop_user_vm_login[0]'
            resource_group    = 'module.avd.azurerm_role_assignment.avd_power_on[0]'
        }
        assign     = 'module.avd.azapi_resource_action.assign_desktop_user[0]'
    }
}

function Test-FakeSingletonPreconditions {
    # modules/tenant-singletons, as a plan evaluates it (before this run's writes): equal values hold; a change needs
    # allow_change AND (N1) the CA MFA policy enabled; (C1) holding Security Defaults off while TF_VAR_ca_enforced is true needs
    # the CA MFA policy enabled too. Throws as Terraform fails; returns the value Security Defaults changes to, or $null.
    param([Parameter(Mandatory)] $State, [Parameter(Mandatory)][hashtable] $Vars, [AllowEmptyCollection()][string[]] $Stages)
    $touchesSingletons = ($Stages -contains 'singletons') -or ($Stages -contains 'all')
    $sdChange = $null
    if ($touchesSingletons -and $Vars.ContainsKey('TF_VAR_security_defaults_is_enabled') -and $Vars.ContainsKey('TF_VAR_security_defaults_current')) {
        $want = [string] $Vars['TF_VAR_security_defaults_is_enabled']; $cur = [string] $Vars['TF_VAR_security_defaults_current']
        $allow = $Vars.ContainsKey('TF_VAR_allow_change') -and ([string] $Vars['TF_VAR_allow_change']) -eq 'true'
        if ($want -ne $cur) {
            if (-not $allow) { throw "fake terraform: precondition failed: singleton securityDefaults: a stamp plan never changes isEnabled (current $cur, requested $want)" }
            $mfaName = "stamp: $((Get-StampData 'ca-templates').templates[(Get-StampData 'gates').enforce.ca_mfa_template].display_name)"
            $mfa = @($State.ca_policies | Where-Object { $_.displayName -eq $mfaName })
            $mfaState = if ($mfa.Count -eq 1) { [string] $mfa[0].state } else { 'absent' }
            if ($want -eq 'false' -and $mfaState -ne 'enabled') { throw "fake terraform: precondition failed: singleton securityDefaults: allow_change would turn isEnabled off but the Conditional Access MFA policy reads state '$mfaState', not 'enabled' (N1)" }
            $sdChange = ($want -eq 'true')
        }
    }
    if ($touchesSingletons -and $Vars.ContainsKey('TF_VAR_security_defaults_is_enabled') -and [string] $Vars['TF_VAR_security_defaults_is_enabled'] -eq 'false') {
        # Review C1 (modules/tenant-singletons precondition): ca_enforced AND Security Defaults held off needs the MFA policy
        # enabled, read at plan time (before this run's writes). Not keyed on Security Defaults off alone.
        $c1Gates = Get-StampData 'gates'
        $c1Var = "TF_VAR_$($c1Gates.enforce.ca_enforced_variable)"
        if ($Vars.ContainsKey($c1Var) -and [string] $Vars[$c1Var] -eq 'true') {
            $mfaName = "stamp: $((Get-StampData 'ca-templates').templates[$c1Gates.enforce.ca_mfa_template].display_name)"
            $mfa = @($State.ca_policies | Where-Object { $_.displayName -eq $mfaName })
            $mfaState = if ($mfa.Count -eq 1) { [string] $mfa[0].state } else { 'absent' }
            if ($mfaState -ne 'enabled') { throw "fake terraform: precondition failed: singleton securityDefaults: the stamp says enforced (ca_enforced) and holds isEnabled off but the Conditional Access MFA policy reads state '$mfaState', not 'enabled' (C1)" }
        }
    }
    return $sdChange
}

function Get-FakeTerraformStageChanges {
    # What one stage changes, as rows {stage; address; action}, against the fake Terraform state: a create for every address
    # the stage wants and the state lacks, an update for a stamped policy whose state differs from TF_VAR_ca_enforced and for a
    # held singleton whose value changes, a delete for a held singleton the module no longer writes. The singleton is written
    # as modules/tenant-singletons decides (sd_write): both variables given, and not "reads on, held on". Callers wrap in @().
    param([Parameter(Mandatory)] $State, [Parameter(Mandatory)][hashtable] $Vars, [Parameter(Mandatory)][string] $Stage, [Parameter(Mandatory)][string] $Label)
    $a = Get-FakeTerraformAddresses -State $State
    if (-not $State.Contains('tf_state') -or $null -eq $State.tf_state) { $State['tf_state'] = @() }
    $have = @($State.tf_state)
    $want = $(if ($Stage -eq 'desktop-user') { @($(if ($a.vm -in $have) { $a.assign })) } else { @($a.strength) + @($a.policies.Values) })
    $sdGiven = $Vars.ContainsKey('TF_VAR_security_defaults_is_enabled') -and $Vars.ContainsKey('TF_VAR_security_defaults_current')
    $sdWrite = $sdGiven -and -not ([string] $Vars['TF_VAR_security_defaults_is_enabled'] -eq 'true' -and [string] $Vars['TF_VAR_security_defaults_current'] -eq 'true')
    $inScope = $Stage -in @('singletons', 'all')
    if ($inScope -and $sdWrite) { $want += @($a.singleton) }
    if ($Stage -eq 'all') { $want += @($a.compliance, $a.updates) + @($a.catalog.Values) + @($a.password, $a.host_pool, $a.vm, $a.join, $a.agent_run) + @($a.roles.Values) + @($a.assign) }
    # The registration token: made only when the run asks for it, deleted when it is held and not asked for. agent_token_expired:
    # the service answers without a token any more, so a refresh drops it from the state (the provider's read).
    $tokenAsked = [string] $Vars['TF_VAR_agent_registration_needed'] -eq 'true'
    if ([bool] $State.agent_token_expired) { $have = @($have | Where-Object { $_ -ne $a.token }) }
    if ($Stage -eq 'all' -and $tokenAsked) { $want += @($a.token) }
    $rows = @(foreach ($address in $want) { if ($address -notin $have) { [ordered]@{ stage = $Label; address = [string] $address; action = 'create' } } })
    if ($Stage -eq 'all' -and -not $tokenAsked -and $a.token -in $have) { $rows += [ordered]@{ stage = $Label; address = [string] $a.token; action = 'delete' } }
    # A compliance policy held under another instance key (other settings left out) is deleted; the new one is the create above.
    if ($Stage -eq 'all') { foreach ($old in @(Get-FakeOtherComplianceAddresses -State $State)) { $rows += [ordered]@{ stage = $Label; address = [string] $old; action = 'delete' } } }
    # A6: the VM that exists is updated when encryption at host differs from what this run sends. A3 (N2): the user's
    # assignment is replaced when the VM's unique id is not the one it last ran for (a VM rebuilt under the same name).
    if ($Stage -eq 'all' -and $a.vm -in $have -and $null -ne $State.vm) {
        $wantEncryption = $Vars.ContainsKey('TF_VAR_encryption_at_host_enabled') -and [string] $Vars['TF_VAR_encryption_at_host_enabled'] -eq 'true'
        if ([bool] $State.vm.encryption_at_host -ne $wantEncryption) { $rows += [ordered]@{ stage = $Label; address = [string] $a.vm; action = 'update'; attributes = @('encryption_at_host_enabled') } }
        if ($a.assign -in $have -and [string] $State.assigned_vm_id -ne [string] $State.vm.vm_id) { $rows += [ordered]@{ stage = $Label; address = [string] $a.assign; action = 'replace' } }
    }
    # The desktop's user (modules/avd): another person in the values file replaces the two role assignments and updates the
    # assignment; so does another value of the force parameter. The desktop-user stage holds the assignment alone.
    if ($Stage -in @('all', 'desktop-user') -and $a.vm -in $have -and $State.Contains('tf_user') -and $null -ne $State.tf_user) {
        $force = [string] $Vars['TF_VAR_desktop_user_takeover'] -eq 'true'
        if ($a.assign -in $have -and ([string] $State.tf_user.assigned_upn -cne [string] $State.tf_values.desktop_user_upn -or [bool] $State.tf_user.force -ne $force) -and [string] $State.assigned_vm_id -eq [string] $State.vm.vm_id) { $rows += [ordered]@{ stage = $Label; address = [string] $a.assign; action = 'update' } }
        if ($Stage -eq 'all' -and [string] $State.tf_user.role_principal -cne [string] $State.tf_values.desktop_user_object_id) {
            foreach ($role in @($a.roles.application_group, $a.roles.virtual_machine)) { if ($role -in $have) { $rows += [ordered]@{ stage = $Label; address = [string] $role; action = 'replace' } } }
        }
    }
    # tf_replace: addresses that Terraform now replaces (a changed image, for one); done once an all stage has applied.
    if ($Stage -eq 'all') { foreach ($r in @($State.tf_replace | Where-Object { $_ -and $_ -in $have })) { $rows += [ordered]@{ stage = $Label; address = [string] $r; action = 'replace' } } }
    $gates = Get-StampData 'gates'
    $enforcedVar = "TF_VAR_$($gates.enforce.ca_enforced_variable)"
    $caState = if ($Vars.ContainsKey($enforcedVar) -and $Vars[$enforcedVar] -eq 'true') { [string] $gates.enforce.ca_enabled_state } else { [string] (Get-StampData 'ca-templates').state.report_only }
    $names = Get-FakeStampNames
    if ($Stage -eq 'desktop-user') { return @($rows) }
    foreach ($k in $names.policies.Keys) {
        $live = @($State.ca_policies | Where-Object { $_.displayName -eq $names.policies[$k].displayName })
        if ($a.policies[$k] -in $have -and $live.Count -eq 1 -and [string] $live[0].state -ne $caState) { $rows += [ordered]@{ stage = $Label; address = [string] $a.policies[$k]; action = 'update' } }
    }
    if ($inScope -and $a.singleton -in $have) {
        if (-not $sdWrite) { $rows += [ordered]@{ stage = $Label; address = [string] $a.singleton; action = 'delete' } }
        elseif ([string] $Vars['TF_VAR_security_defaults_is_enabled'] -ne [string] $Vars['TF_VAR_security_defaults_current']) { $rows += [ordered]@{ stage = $Label; address = [string] $a.singleton; action = 'update' } }
    }
    return @($rows)
}

function Get-FakePlatforms {
    # The platform condition of a template as Graph holds it (camel case); $null when the policy has none.
    param([Parameter(Mandatory)] $Template, [Parameter(Mandatory)][bool] $Enforced)
    $p = $(if (-not $Enforced -and $Template.ContainsKey('platforms_report_only')) { $Template.platforms_report_only } elseif ($Template.ContainsKey('platforms')) { $Template.platforms })
    if ($null -eq $p) { return $null }
    return @{ includePlatforms = @($p.include_platforms); excludePlatforms = @($p.exclude_platforms) }
}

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
        updates    = [ordered]@{ id = 'aaaaaaaa-1111-1111-1111-222222222222'; displayName = "$prefix$($intune.updates.display_name)" }
        catalog    = $catalog
    }
}

function Get-FakeServiceOrder {
    # A3 (live 2026-12-23): Graph returns allowedCombinations in its own order, not the order they were sent in. The fake
    # answers in reverse; a single combination can't be reordered, so nothing is claimed for it.
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Combinations)
    $out = @($Combinations); [array]::Reverse($out)
    return @($out)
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
        $State.ca_policies = @($State.ca_policies) + @([ordered]@{ id = $p.id; displayName = $p.displayName; state = [string] $ca.state.report_only; conditions = @{ users = @{ excludeGroups = $excludes }; platforms = (Get-FakePlatforms -Template $ca.templates[$k] -Enforced $false) }; grantControls = @{ builtInControls = @(); authenticationStrength = $(if ($k -eq (Get-StampData 'gates').enforce.ca_mfa_template) { @{ id = $names.strength.id } } else { $null }) } })
        $State.stamp_objects = @($State.stamp_objects) + @(@{ id = $p.id; type = 'conditionalAccessPolicy' })
        $created += $p
    }
    if (@($State.auth_strengths | Where-Object { $_.displayName -eq $names.strength.displayName }).Count -eq 0) {
        $State.auth_strengths = @($State.auth_strengths) + @([ordered]@{ id = $names.strength.id; displayName = $names.strength.displayName; allowedCombinations = @(Get-FakeServiceOrder -Combinations @($strength.combinations)) })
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
    # -KeepStrength: the first half of the identity stage, the policies and the Intune objects; the strength is deleted after
    # them, and only when no policy references it any more (A5).
    param([Parameter(Mandatory)] $State, [switch] $KeepStrength)
    $names = Get-FakeStampNames
    $State.ca_policies = @($State.ca_policies | Where-Object { -not (Test-StampPolicyName -Kind 'conditional-access-policy' -Name $_.displayName) })
    $State.compliance_policies = @($State.compliance_policies | Where-Object { -not (Test-StampPolicyName -Kind 'intune-compliance' -Name $_.displayName) })
    $State.configuration_policies = @($State.configuration_policies | Where-Object { -not (Test-StampPolicyName -Kind 'intune-catalog' -Name $_.name) })
    $gone = @('conditionalAccessPolicy', 'deviceCompliancePolicy', 'configurationPolicy')
    if (-not $KeepStrength) {
        $State.auth_strengths = @($State.auth_strengths | Where-Object { $_.displayName -ne $names.strength.displayName })
        $gone += 'authenticationStrengthPolicy'
    }
    $State.stamp_objects = @($State.stamp_objects | Where-Object { $_.type -notin $gone })
}

function Add-FakeStampDeviceObjects {
    # What modules/intune and modules/avd create: the compliance policy and the catalog policies equal to data, UNASSIGNED; tagged Azure resources.
    # Returns $null, or the service's error text when the VM's Entra join is refused (A6).
    # -ReplaceCompliance: the policy held under another instance key is deleted and a new one made (a new id, no assignment).
    # A setting the profile leaves out is not on the new policy at all. A policy that is NOT replaced keeps every value it
    # has: the provider's PATCH never sends a removed key (data/intune.json compliance.left_out provider_source).
    param([Parameter(Mandatory)] $State, [switch] $ReplaceCompliance)
    $names = Get-FakeStampNames
    $d = Get-StampData 'intune'
    $complianceId = [string] $names.compliance.id
    if ($ReplaceCompliance) {
        $old = @($State.compliance_policies | Where-Object { $_.displayName -eq $names.compliance.displayName } | ForEach-Object { [string] $_.id })
        $State.compliance_policies = @($State.compliance_policies | Where-Object { $_.displayName -ne $names.compliance.displayName })
        $State.stamp_objects = @($State.stamp_objects | Where-Object { -not ($_.type -eq 'deviceCompliancePolicy' -and [string] $_.id -in $old) })
        $State.calls += @("terraform compliance policy replaced ($($old.Count) deleted)")
        $complianceId = [guid]::NewGuid().ToString()
    }
    if (@($State.compliance_policies | Where-Object { $_.displayName -eq $names.compliance.displayName }).Count -eq 0) {
        $row = [ordered]@{ id = $complianceId; '@odata.type' = $d.graph.compliance.odata_type; displayName = $names.compliance.displayName; assignments = @() }
        $profileName = if ($State.Contains('tf_values') -and $null -ne $State.tf_values -and $State.tf_values.Contains('profile')) { [string] $State.tf_values.profile } else { 'personal-research' }
        $leftOut = @(if ($d.compliance.left_out.profiles.Contains($profileName)) { $d.compliance.left_out.profiles[$profileName].Keys })
        foreach ($k in $d.compliance.settings.Keys) { if ($k -notin $leftOut) { $row[$k] = $d.compliance.settings[$k].default } }
        $State.compliance_policies = @($State.compliance_policies) + @($row)
        $State.stamp_objects = @($State.stamp_objects) + @(@{ id = $complianceId; type = 'deviceCompliancePolicy' })
    }
    # The update rule: a second compliance policy with one setting. One that is there already is patched to data's version.
    $rule = @($State.compliance_policies | Where-Object { $_.displayName -eq $names.updates.displayName })
    if ($rule.Count -eq 0) {
        $State.compliance_policies = @($State.compliance_policies) + @([ordered]@{ id = [string] $names.updates.id; '@odata.type' = $d.graph.compliance.odata_type; displayName = $names.updates.displayName; assignments = @(); osMinimumVersion = [string] $d.updates.os_minimum_version })
        $State.stamp_objects = @($State.stamp_objects) + @(@{ id = [string] $names.updates.id; type = 'deviceCompliancePolicy' })
    } else { $rule[0]['osMinimumVersion'] = [string] $d.updates.os_minimum_version }
    # The host pool's property string, as modules/avd builds it from data.
    if (-not $State.Contains('host_pool_rdp') -or $null -eq $State.host_pool_rdp) { $State['host_pool_rdp'] = Get-FakeRdpPropertyString }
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
    $vmName = Get-FakeVmName
    $rg = 'rg-stamp-example'
    $vmId = "/subscriptions/$($State.account.id)/resourceGroups/$rg/providers/Microsoft.Compute/virtualMachines/$vmName"
    if (@($State.azure_resources).Count -eq 0) {
        $State.azure_resources = @(
            [ordered]@{ id = "/subscriptions/$($State.account.id)/resourceGroups/$rg/providers/Microsoft.DesktopVirtualization/hostPools/hp-stamp"; type = 'Microsoft.DesktopVirtualization/hostPools'; resourceGroup = $rg; tags = @{ $tag = 'true' } },
            [ordered]@{ id = $vmId; type = 'Microsoft.Compute/virtualMachines'; resourceGroup = $rg; tags = @{ $tag = 'true' } },
            [ordered]@{ id = "/subscriptions/$($State.account.id)/resourceGroups/$rg/providers/Microsoft.DesktopVirtualization/applicationGroups/dag-stamp"; type = 'Microsoft.DesktopVirtualization/applicationGroups'; resourceGroup = $rg; tags = @{ $tag = 'true' } },
            [ordered]@{ id = "/subscriptions/$($State.account.id)/resourceGroups/$rg/providers/Microsoft.DesktopVirtualization/workspaces/ws-stamp"; type = 'Microsoft.DesktopVirtualization/workspaces'; resourceGroup = $rg; tags = @{ $tag = 'true' } }
        )
    }
    # The VM joins Entra and registers a device named after it (J9): deviceId is the value the device filter compares.
    # A6 (Learn, howto-vm-sign-in-azure-ad-windows): a VM can't join while a device already has its name. A VM whose join is
    # in the fake Terraform state made that device itself; any other VM is refused the join, and is there without it.
    if (-not $State.Contains('devices')) { $State['devices'] = @() }
    $joined = (Get-FakeTerraformAddresses).join -in @($State.tf_state)
    $sameName = @($State.devices | Where-Object { $_.displayName -eq $vmName })
    if (-not $joined -and $sameName.Count -gt 0) { return [string] (Get-FakeLiveService).facts.vm_join_duplicate_hostname.error }
    if ($sameName.Count -eq 0) {
        $State.devices = @($State.devices) + @([ordered]@{ id = 'de01de01-0000-4000-8000-000000000001'; deviceId = '55555555-5555-5555-5555-555555555555'; displayName = $vmName; trustType = 'AzureAd'; operatingSystem = 'Windows' })
    }
    return $null
}

function Add-FakeDesktop {
    <#
      What modules/avd makes for a connection, as the live service would answer (tests/pester/fakes/live-service.json):
      the VM (a NEW unique id for every VM made; encryption at host as TF_VAR_encryption_at_host_enabled says, refused while
      the subscription feature is not registered), the session host the agent registers, the three role assignments, and the
      user's assignment. The assignment runs when the VM's unique id is not the one it last ran for (modules/avd ties the
      action to virtual_machine_id): refused until the host is registered, and refused for a host assigned to another user.
      Returns $null, or @{ error; not_made } when the service refuses.
    #>
    param([Parameter(Mandatory)] $State, [Parameter(Mandatory)][hashtable] $Vars)
    $facts = (Get-FakeLiveService).facts
    $a = Get-FakeTerraformAddresses
    $want = $Vars.ContainsKey('TF_VAR_encryption_at_host_enabled') -and [string] $Vars['TF_VAR_encryption_at_host_enabled'] -eq 'true'
    $featureRegistered = [string] $State.features['Microsoft.Compute/EncryptionAtHost'] -eq 'Registered'
    if ($want -and -not $featureRegistered -and -not ($null -ne $State.vm -and [bool] $State.vm.encryption_at_host)) {
        return @{ error = [string] $facts.encryption_at_host_feature_required.error; not_made = @($a.vm, $a.join, $a.assign) + @($a.roles.Values) }
    }
    if ($null -eq $State.vm) {
        $State.vm = [ordered]@{ vm_id = [guid]::NewGuid().ToString(); power_state = 'running'; encryption_at_host = $want }
        $State.session_host = $(if ($State.session_host_never_registers) { $null } else { [ordered]@{ status = 'Available'; last_heartbeat = (Get-FakeClockBase).AddSeconds([int] $State.clock_seconds).ToString('o'); assigned_user = '' } })
    } elseif ([bool] $State.vm.encryption_at_host -ne $want) { $State.vm.encryption_at_host = $want; $State.calls += @("terraform vm encryption_at_host=$want") }
    $tf = $State.tf_values
    $rgScope = "/subscriptions/$($tf.subscription_id)/resourceGroups/$($tf.resource_group_name)"
    $State.avd_role_assignments = @(
        [ordered]@{ role = 'Desktop Virtualization User'; principal = [string] $tf.desktop_user_object_id; scope = "$rgScope/providers/Microsoft.DesktopVirtualization/applicationGroups/dag-stamp" },
        [ordered]@{ role = 'Virtual Machine User Login'; principal = [string] $tf.desktop_user_object_id; scope = "$rgScope/providers/Microsoft.Compute/virtualMachines/$(Get-FakeVmName)" },
        [ordered]@{ role = 'Desktop Virtualization Power On Contributor'; principal = [string] $tf.avd_service_principal_object_id; scope = $rgScope }
    )
    if ($null -eq $State['tf_user']) { $State['tf_user'] = [ordered]@{ assigned_upn = ''; force = $false; role_principal = '' } }
    $State.tf_user.role_principal = [string] $tf.desktop_user_object_id
    $refused = Set-FakeDesktopUser -State $State -Vars $Vars
    if ($null -ne $refused) { return @{ error = $refused; not_made = @($a.assign) } }
    return $null
}

function Set-FakeDesktopUser {
    # The one PATCH of assignedUser: sent when the VM, the person or the force parameter is not the one of the last time. The
    # service refuses a host that has another user, unless force is sent (live-service.json). Returns $null or the error text.
    param([Parameter(Mandatory)] $State, [Parameter(Mandatory)][hashtable] $Vars)
    $facts = (Get-FakeLiveService).facts
    if ($null -eq $State['tf_user']) { $State['tf_user'] = [ordered]@{ assigned_upn = ''; force = $false; role_principal = '' } }
    $upn = [string] $State.tf_values.desktop_user_upn
    $force = [string] $Vars['TF_VAR_desktop_user_takeover'] -eq 'true'
    if ([string] $State.assigned_vm_id -eq [string] $State.vm.vm_id -and [string] $State.tf_user.assigned_upn -ceq $upn -and [bool] $State.tf_user.force -eq $force) { return $null }
    if ($null -eq $State.session_host) { return [string] $facts.session_host_assign_before_registration.error }
    $held = [string] $State.session_host.assigned_user
    if ($State.desktop_user_patch_fails -or ($held -and $held -ine $upn -and -not $force)) { return [string] $facts.session_host_assigned_to_another.error }
    $State.session_host.assigned_user = $upn
    $State.assigned_vm_id = [string] $State.vm.vm_id
    $State.tf_user.assigned_upn = $upn; $State.tf_user.force = $force
    $State.calls += @("terraform sessionHosts assignedUser PATCH$(if ($force) { ' force' })")
    return $null
}

function Remove-FakeStampDeviceObjects {
    param([Parameter(Mandatory)] $State)
    $State.vm = $null; $State.session_host = $null; $State.assigned_vm_id = ''; $State.avd_role_assignments = @(); $State['host_pool_rdp'] = $null
    $State.compliance_policies = @($State.compliance_policies | Where-Object { -not (Test-StampPolicyName -Kind 'intune-compliance' -Name $_.displayName) })
    $State.configuration_policies = @($State.configuration_policies | Where-Object { -not (Test-StampPolicyName -Kind 'intune-catalog' -Name $_.name) })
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
    # J10: the stamp identity bootstrap made (the plan-time identity check resolves the values file's client_id to it).
    Add-FakeStampIdentity -State $s
    Save-FakeState $s
}

# ---- Workstation (added at the end; nothing above is reordered) ----

function Get-FakeComplianceAddress {
    # The compliance policy's Terraform address for a profile: "full" when the profile leaves nothing out, else a key made
    # from the left-out set, as modules/intune names it (the fake's hash need not equal Terraform's).
    param([string] $ProfileName)
    $profiles = (Get-StampData 'intune').compliance.left_out.profiles
    $keys = @(if ($ProfileName -and $profiles.Contains($ProfileName)) { $profiles[$ProfileName].Keys | Sort-Object })
    $shape = 'full'
    if ($keys.Count -gt 0) {
        $sha = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(($keys -join ',')))
        $shape = 'without-' + ([System.BitConverter]::ToString($sha).Replace('-', '').ToLowerInvariant().Substring(0, 12))
    }
    return "module.intune.msgraph_resource.compliance[`"$shape`"]"
}

function Get-FakeOtherComplianceAddresses {
    # The compliance addresses the fake Terraform state holds under ANOTHER instance key than this profile's. Callers wrap in @().
    param([Parameter(Mandatory)] $State)
    $mine = (Get-FakeTerraformAddresses -State $State).compliance
    return @(@($State.tf_state) | Where-Object { $null -ne $_ -and ([string] $_).StartsWith('module.intune.msgraph_resource.compliance') -and [string] $_ -ne $mine })
}

function Get-FakeRdpPropertyString {
    # What modules/avd sends for the host pool: the values, then every device redirection with send true, ';' after each.
    $r = (Get-StampData 'avd').rdp_properties
    $parts = @($r.values) + @($r.device_redirection | Where-Object { [bool] $_.send } | ForEach-Object { "$($_.name):$($_.type):$($_.value)" })
    return (($parts -join ';') + ';')
}

function Get-FakeDevicesForRead {
    # GET /devices?$filter=displayName eq '<name>'. Every read is noted with the state account's network settings at that
    # moment (device_reads), and the first device_hidden_reads reads answer nothing, as a device that has not registered yet.
    param([string] $Name)
    $s = Read-FakeState
    if ($s.Contains('find_devices_throws') -and $s.find_devices_throws) { throw 'fake: GET devices failed (403 Authorization_RequestDenied)' }
    $rows = @($(if ($s.Contains('devices')) { $s.devices } else { @() }) | Where-Object { $_.displayName -eq $Name })
    $openRules = 0; $public = ''
    foreach ($account in @($s.storage.Keys)) { $openRules += @($s.storage[$account].rules).Count; $public = [string] $s.storage[$account].public_network_access }
    $hidden = $s.Contains('device_hidden_reads') -and [int] $s.device_hidden_reads -gt 0
    $s['device_reads'] = @($(if ($s.Contains('device_reads')) { $s.device_reads } else { @() })) + @([ordered]@{ open_rules = $openRules; public_network_access = $public; answered = $(if ($hidden) { 0 } else { $rows.Count }) })
    if ($hidden) { $s.device_hidden_reads = [int] $s.device_hidden_reads - 1 }
    Save-FakeState $s
    if ($hidden) { return @() }
    return @($rows)
}
