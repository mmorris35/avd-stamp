# The live Graph clients (J8a): the stamp identity's Graph client and the operator's delegated OperatorGraph client,
# method for method with tests/pester/fakes/Clients.ps1. Each method is ONE documented Graph call named in
# data/live-clients.json graph.calls / graph.operator_calls; the request is built by New-GraphClientRequest (stamp) or
# New-OperatorGraphRequest (operator) and sent through lib/clients/Http.ps1 (paging to the end, Retry-After, named refusals).
Set-StrictMode -Version Latest

function New-GraphUrl {
    param([Parameter(Mandatory)][string] $ApiVersion, [Parameter(Mandatory)][string] $Path)
    if (-not $Path.StartsWith('/')) { throw (New-Refusal 'graph-path' "refused: Graph path '$Path' does not start with /") }
    if ($ApiVersion -cnotin @('v1.0', 'beta')) { throw (New-Refusal 'graph-api-version' "refused: Graph api version '$ApiVersion' is not v1.0 or beta") }
    return "$((Get-LiveClientRules).graph.base_url)/$ApiVersion$Path"
}

function Get-SingletonApiVersion {
    # The api version data/singletons.json names for a singleton URL; an unlisted URL is refused (no other object is PATCHed).
    param([Parameter(Mandatory)][string] $Url)
    $defs = (Get-StampData 'singletons').singletons
    foreach ($k in @($defs.Keys)) { if ([string] $defs[$k].graph_url -ceq $Url) { return [string] $defs[$k].api_version } }
    throw (New-Refusal 'singleton-unknown' "refused: '$Url' is not a singleton named in data/singletons.json")
}

function Format-GraphDateTime {
    param([Parameter(Mandatory)] $Value)
    return ([datetime] $Value).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture)
}

function Test-GraphId {
    param([AllowNull()][AllowEmptyString()][string] $Id, [Parameter(Mandatory)][string] $What)
    if (-not (Test-Guid $Id)) { throw (New-Refusal 'graph-id-shape' "refused: $What '$Id' is not a GUID") }
    return $Id.ToLowerInvariant()
}

function ConvertTo-GraphBody {
    param([Parameter(Mandatory)] $Body)
    if ($Body -is [string]) { return $Body }
    return ($Body | ConvertTo-Json -Depth 16 -Compress)
}

function New-GraphClientRequest {
    <#
      .SYNOPSIS
      The one request builder for the stamp identity's Graph client: method name plus its arguments -> request object
      (method, url, headers without the token, body). Sub-collection requests take -Sub ('assignments' / 'settings').
    #>
    param([Parameter(Mandatory)][string] $Name, [hashtable] $Arguments = @{}, [string] $Sub)
    $calls = (Get-LiveClientRules).graph.calls
    $call = Get-LiveField $calls $Name
    if ($null -eq $call) { throw (New-Refusal 'graph-call-unknown' "refused: no Graph call named '$Name' in data/live-clients.json") }
    $what = "Graph $Name"
    switch ($Name) {
        'GetOrganization' { return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version $call.path) -Resource 'graph' -What $what }
        'GetSingleton' {
            $url = [string] $Arguments.url
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl (Get-SingletonApiVersion $url) $url) -Resource 'graph' -What "$what $url"
        }
        'UpdateSingleton' {
            $url = [string] $Arguments.url
            return New-LiveRequest -Method 'PATCH' -Url (New-GraphUrl (Get-SingletonApiVersion $url) $url) -Body (ConvertTo-GraphBody $Arguments.body) -Resource 'graph' -What "$what $url"
        }
        'FindGroupByDisplayName' {
            $path = ([string] $call.path).Replace('{name}', (ConvertTo-ODataLiteral ([string] $Arguments.name))).Replace(' ', '%20')
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version $path) -Resource 'graph' -What $what
        }
        'GetGroup' {
            $id = Test-GraphId ([string] $Arguments.id) 'group id'
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version (([string] $call.path).Replace('{id}', $id))) -Resource 'graph' -What "$what $id"
        }
        'ListGroupMembers' {
            $id = Test-GraphId ([string] $Arguments.id) 'group id'
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version (([string] $call.path).Replace('{id}', $id))) -Resource 'graph' -What "$what $id"
        }
        'FindDevicesByDisplayName' {
            $path = ([string] $call.path).Replace('{name}', (ConvertTo-ODataLiteral ([string] $Arguments.name))).Replace(' ', '%20')
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version $path) -Resource 'graph' -What $what
        }
        'ListSubscribedSkus' { return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version $call.path) -Resource 'graph' -What $what }
        'ListSignIns' {
            $id = Test-GraphId ([string] $Arguments.userId) 'user id'
            $path = ([string] $call.path).Replace('{userId}', $id).Replace('{from}', (Format-GraphDateTime $Arguments.fromUtc)).Replace('{to}', (Format-GraphDateTime $Arguments.toUtc))
            $headers = @{}
            if ($null -ne $Arguments.headers) { foreach ($k in @($Arguments.headers.Keys)) { $headers[[string] $k] = [string] $Arguments.headers[$k] } }
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version ($path.Replace(' ', '%20'))) -Headers $headers -Resource 'graph' -What "$what $id"
        }
        { $_ -in 'ListConditionalAccessPolicies', 'ListAuthenticationStrengthPolicies', 'ListNamedLocations' } {
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version $call.path) -Resource 'graph' -What $what
        }
        { $_ -in 'ListCompliancePolicies', 'ListConfigurationPolicies' } {
            if ($Sub) {
                $subPath = [string] (Get-LiveField $call.sub_collections $Sub)
                if (-not $subPath) { throw (New-Refusal 'graph-call-unknown' "refused: $Name has no sub-collection '$Sub' in data/live-clients.json") }
                $id = Test-GraphId ([string] $Arguments.id) 'policy id'
                return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version ($subPath.Replace('{id}', $id))) -Resource 'graph' -What "$what $Sub $id"
            }
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version $call.path) -Resource 'graph' -What $what
        }
        { $_ -in 'AssignCompliancePolicy', 'AssignConfigurationPolicy' } {
            $id = Test-GraphId ([string] $Arguments.id) 'policy id'
            return New-LiveRequest -Method 'POST' -Url (New-GraphUrl $call.api_version (([string] $call.path).Replace('{id}', $id))) -Body (ConvertTo-GraphBody $Arguments.body) -Resource 'graph' -What "$what $id"
        }
        default { throw (New-Refusal 'graph-call-unknown' "refused: '$Name' is listed in data but New-GraphClientRequest does not build it") }
    }
}

function Get-OrganizationShape {
    # /organization -> the shape the fakes and lib/Confirm.ps1 use: tenant_id (id) and default_domain (verifiedDomains isDefault).
    param([Parameter(Mandatory)] $Rows, [Parameter(Mandatory)][string] $What)
    $list = @($Rows | Where-Object { $null -ne $_ })
    if ($list.Count -ne 1) { throw (New-Refusal 'graph-organization-invalid' "refused: $What returned $($list.Count) organization rows, not 1") }
    $org = $list[0]
    $default = @(@(Get-LiveField $org 'verifiedDomains') | Where-Object { $null -ne $_ -and [bool] (Get-LiveField $_ 'isDefault') })
    if ($default.Count -ne 1) { throw (New-Refusal 'graph-organization-invalid' "refused: $What returned $($default.Count) default verified domains, not 1") }
    return [ordered]@{ tenant_id = [string] (Get-LiveField $org 'id'); default_domain = [string] (Get-LiveField $default[0] 'name') }
}

function Add-GraphSubCollections {
    # Intune list rows plus their documented sub-collections, so each row carries assignments (and settings) like the fakes.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)] $Rows)
    $call = Get-LiveField (Get-LiveClientRules).graph.calls $Name
    $subs = Get-LiveField $call 'sub_collections'
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($row in @($Rows)) {
        $id = [string] (Get-LiveField $row 'id')
        $copy = [ordered]@{}
        if ($row -is [System.Collections.IDictionary]) { foreach ($k in $row.Keys) { $copy[[string] $k] = $row[$k] } }
        else { foreach ($p in $row.PSObject.Properties) { $copy[$p.Name] = $p.Value } }
        foreach ($sub in @($subs.Keys | Sort-Object)) {
            $copy[$sub] = @(Invoke-LivePagedList -Client $Client -Request (New-GraphClientRequest -Name $Name -Arguments @{ id = $id } -Sub $sub))
        }
        $out.Add([pscustomobject] $copy)
    }
    return @($out.ToArray())
}

function New-LiveGraphClient {
    param([Parameter(Mandatory)] $Transport)
    $graph = [pscustomobject]@{ kind = 'live'; name = 'Graph'; Transport = $Transport }
    $graph | Add-Member ScriptMethod GetOrganization {
        $rows = @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'GetOrganization'))
        Get-OrganizationShape -Rows $rows -What 'Graph GetOrganization' }
    $graph | Add-Member ScriptMethod GetSingleton { param($url)
        $r = Invoke-LiveJson -Client $this.Transport -Request (New-GraphClientRequest -Name 'GetSingleton' -Arguments @{ url = $url })
        if ($null -eq $r) { throw (New-Refusal 'response-shape' "refused: Graph GetSingleton $url returned no object") }
        $r }
    $graph | Add-Member ScriptMethod UpdateSingleton { param($url, $body)
        $null = Invoke-LiveJson -Client $this.Transport -Request (New-GraphClientRequest -Name 'UpdateSingleton' -Arguments @{ url = $url; body = $body }) }
    $graph | Add-Member ScriptMethod ListStampObjects {
        $rules = (Get-LiveClientRules).graph.stamp_object_types
        $prefix = "$((Get-StampData 'gates').name_conflicts.policy_prefix): "
        $strength = [string] (Get-StampData 'auth-strength').display_name   # the one stamp object named without the prefix
        $out = @()
        foreach ($listing in @($rules.Keys | Sort-Object)) {
            $rows = @($this.PSObject.Methods[$listing].Invoke() | Where-Object { $null -ne $_ })
            $field = [string] $rules[$listing].name_field
            foreach ($row in $rows) {
                $name = [string] (Get-LiveField $row $field)
                if ($name.StartsWith($prefix, [System.StringComparison]::Ordinal) -or $name -ceq $strength) {
                    $out += , ([ordered]@{ id = [string] (Get-LiveField $row 'id'); type = [string] $rules[$listing].type })
                }
            }
        }
        @($out) }
    $graph | Add-Member ScriptMethod FindGroupByDisplayName { param($name)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'FindGroupByDisplayName' -Arguments @{ name = $name })) }
    $graph | Add-Member ScriptMethod GetGroup { param($groupId)
        Invoke-LiveJson -Client $this.Transport -Request (New-GraphClientRequest -Name 'GetGroup' -Arguments @{ id = $groupId }) }
    $graph | Add-Member ScriptMethod FindDevicesByDisplayName { param($name)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'FindDevicesByDisplayName' -Arguments @{ name = $name })) }
    $graph | Add-Member ScriptMethod ListGroupMembers { param($groupId)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'ListGroupMembers' -Arguments @{ id = $groupId })) }
    $graph | Add-Member ScriptMethod ListSubscribedSkus {
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'ListSubscribedSkus')) }
    $graph | Add-Member ScriptMethod ListSignIns { param($userId, $fromUtc, $toUtc, $headers)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'ListSignIns' -Arguments @{ userId = $userId; fromUtc = $fromUtc; toUtc = $toUtc; headers = $headers })) }
    $graph | Add-Member ScriptMethod ListConditionalAccessPolicies {
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'ListConditionalAccessPolicies')) }
    $graph | Add-Member ScriptMethod ListNamedLocations {
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'ListNamedLocations')) }
    $graph | Add-Member ScriptMethod ListAuthenticationStrengthPolicies {
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'ListAuthenticationStrengthPolicies')) }
    $graph | Add-Member ScriptMethod ListCompliancePolicies {
        $rows = @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'ListCompliancePolicies'))
        @(Add-GraphSubCollections -Client $this.Transport -Name 'ListCompliancePolicies' -Rows $rows) }
    $graph | Add-Member ScriptMethod ListConfigurationPolicies {
        $rows = @(Invoke-LivePagedList -Client $this.Transport -Request (New-GraphClientRequest -Name 'ListConfigurationPolicies'))
        @(Add-GraphSubCollections -Client $this.Transport -Name 'ListConfigurationPolicies' -Rows $rows) }
    $graph | Add-Member ScriptMethod AssignCompliancePolicy { param($id, $body)
        Invoke-LiveJson -Client $this.Transport -Request (New-GraphClientRequest -Name 'AssignCompliancePolicy' -Arguments @{ id = $id; body = $body }) }
    $graph | Add-Member ScriptMethod AssignConfigurationPolicy { param($id, $body)
        Invoke-LiveJson -Client $this.Transport -Request (New-GraphClientRequest -Name 'AssignConfigurationPolicy' -Arguments @{ id = $id; body = $body }) }
    return $graph
}

function New-OperatorGraphRequest {
    <#
      .SYNOPSIS
      The one request builder for the operator's delegated Graph client (break-glass; design 18.4 NB5). No delete and no
      Conditional Access write exists here, by construction: the method list is the fake's.
    #>
    param([Parameter(Mandatory)][string] $Name, [hashtable] $Arguments = @{})
    $rules = (Get-LiveClientRules).graph
    $call = Get-LiveField $rules.operator_calls $Name
    if ($null -eq $call) { throw (New-Refusal 'graph-call-unknown' "refused: no operator Graph call named '$Name' in data/live-clients.json") }
    $what = "OperatorGraph $Name"
    $res = [string] (Get-LiveClientRules).operator.signin_resource   # J12: the operator's own Graph sign-in (graph_operator), decided in data
    switch ($Name) {
        { $_ -in 'GetDefaultDomain', 'GetMyObjectId' } { return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version $call.path) -Resource $res -What $what }
        'FindGroupByDisplayName' {
            $path = ([string] $call.path).Replace('{name}', (ConvertTo-ODataLiteral ([string] $Arguments.name))).Replace(' ', '%20')
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version $path) -Resource $res -What $what
        }
        'ListGroupMembers' {
            $id = Test-GraphId ([string] $Arguments.id) 'group id'
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version (([string] $call.path).Replace('{id}', $id))) -Resource $res -What "$what $id"
        }
        { $_ -in 'CreateGroup', 'CreateUser', 'AssignDirectoryRole' } {
            return New-LiveRequest -Method 'POST' -Url (New-GraphUrl $call.api_version $call.path) -Body (ConvertTo-GraphBody $Arguments.body) -Resource $res -What $what
        }
        'AddGroupMember' {
            $group = Test-GraphId ([string] $Arguments.groupId) 'group id'
            $user = Test-GraphId ([string] $Arguments.userId) 'user id'
            $body = @{ '@odata.id' = ([string] $rules.directory_object_template).Replace('{id}', $user) }
            return New-LiveRequest -Method 'POST' -Url (New-GraphUrl $call.api_version (([string] $call.path).Replace('{id}', $group))) -Body (ConvertTo-GraphBody $body) -Resource $res -What "$what $group"
        }
        'ListUserAuthenticationMethods' {
            $id = Test-GraphId ([string] $Arguments.id) 'user id'
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version (([string] $call.path).Replace('{id}', $id))) -Resource $res -What "$what $id"
        }
        { $_ -in 'ListRoleAssignmentScheduleInstances', 'ListRoleEligibility' } {
            $id = Test-GraphId ([string] $Arguments.id) 'principal id'
            return New-LiveRequest -Method 'GET' -Url (New-GraphUrl $call.api_version (([string] $call.path).Replace('{id}', $id).Replace(' ', '%20'))) -Resource $res -What "$what $id"
        }
        default { throw (New-Refusal 'graph-call-unknown' "refused: '$Name' is listed in data but New-OperatorGraphRequest does not build it") }
    }
}

function New-LiveOperatorGraphClient {
    param([Parameter(Mandatory)] $Transport)
    $op = [pscustomobject]@{ kind = 'live'; name = 'OperatorGraph'; Transport = $Transport }
    $op | Add-Member ScriptMethod GetScopes {
        $token = $this.Transport.TokenProvider.Get([string] (Get-LiveClientRules).operator.signin_resource)
        try { @(Get-TokenScopes -Token ([string] $token)) } finally { $token = $null } }
    $op | Add-Member ScriptMethod GetDefaultDomain {
        $rows = @(Invoke-LivePagedList -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'GetDefaultDomain'))
        [string] (Get-OrganizationShape -Rows $rows -What 'OperatorGraph GetDefaultDomain').default_domain }
    $op | Add-Member ScriptMethod FindGroupByDisplayName { param($name)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'FindGroupByDisplayName' -Arguments @{ name = $name })) }
    $op | Add-Member ScriptMethod ListGroupMembers { param($groupId)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'ListGroupMembers' -Arguments @{ id = $groupId })) }
    $op | Add-Member ScriptMethod CreateGroup { param($body)
        $r = Invoke-LiveJson -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'CreateGroup' -Arguments @{ body = $body })
        if ($null -eq $r -or -not (Test-Guid ([string] (Get-LiveField $r 'id')))) { throw (New-Refusal 'response-shape' 'refused: OperatorGraph CreateGroup returned no group id') }
        $r }
    $op | Add-Member ScriptMethod CreateUser { param($body)
        $r = Invoke-LiveJson -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'CreateUser' -Arguments @{ body = $body })
        if ($null -eq $r -or -not (Test-Guid ([string] (Get-LiveField $r 'id')))) { throw (New-Refusal 'response-shape' 'refused: OperatorGraph CreateUser returned no user id') }
        $r }
    $op | Add-Member ScriptMethod AddGroupMember { param($groupId, $userId)
        $null = Invoke-LiveJson -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'AddGroupMember' -Arguments @{ groupId = $groupId; userId = $userId }) }
    $op | Add-Member ScriptMethod ListUserAuthenticationMethods { param($userId)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'ListUserAuthenticationMethods' -Arguments @{ id = $userId })) }
    $op | Add-Member ScriptMethod AssignDirectoryRole { param($principalId, $roleDefinitionId, $directoryScopeId)
        $body = [ordered]@{ '@odata.type' = '#microsoft.graph.unifiedRoleAssignment'; principalId = (Test-GraphId ([string] $principalId) 'principal id'); roleDefinitionId = (Test-GraphId ([string] $roleDefinitionId) 'role definition id'); directoryScopeId = [string] $directoryScopeId }
        $r = Invoke-LiveJson -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'AssignDirectoryRole' -Arguments @{ body = $body })
        if ($null -eq $r) { throw (New-Refusal 'response-shape' 'refused: OperatorGraph AssignDirectoryRole returned no assignment') }
        $r }
    $op | Add-Member ScriptMethod ListRoleAssignmentScheduleInstances { param($principalId)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'ListRoleAssignmentScheduleInstances' -Arguments @{ id = $principalId })) }
    $op | Add-Member ScriptMethod ListRoleEligibility { param($principalId)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'ListRoleEligibility' -Arguments @{ id = $principalId })) }
    $op | Add-Member ScriptMethod GetMyObjectId {
        $r = Invoke-LiveJson -Client $this.Transport -Request (New-OperatorGraphRequest -Name 'GetMyObjectId')
        $id = [string] (Get-LiveField $r 'id')
        if (-not (Test-Guid $id)) { throw (New-Refusal 'response-shape' 'refused: OperatorGraph GetMyObjectId returned no id') }
        $id }
    return $op
}
