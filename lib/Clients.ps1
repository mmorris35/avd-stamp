# The client seam. Live clients are not built in J2 (identity arrives in J3, the module calls in J4 to J7):
# every live method refuses by name. Tests set STAMP_FAKE_CLIENTS to a script that defines New-FakeClients.
Set-StrictMode -Version Latest

function New-NotBuiltClient {
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][string[]] $Methods)
    $client = [pscustomobject]@{ kind = 'live'; name = $Name }
    foreach ($m in $Methods) {
        $client | Add-Member -MemberType ScriptMethod -Name $m -Value ([scriptblock]::Create("throw (New-Refusal 'not-built' 'not built yet: live $Name client ($m)')"))
    }
    return $client
}

function New-StampClients {
    # Returns @{ graph; operator; storage; network; terraform; kind }. graph is the stamp identity; operator is the signed-in
    # operator's delegated Graph client (break-glass only, design section 3.1 / NB5).
    if ($env:STAMP_FAKE_CLIENTS) {
        # The fake file is dot-sourced by the entry script (a dot-source inside a function dies with the function).
        if (-not (Get-Command New-FakeClients -ErrorAction SilentlyContinue)) { throw (New-Refusal 'fake-clients-missing' "STAMP_FAKE_CLIENTS is set but New-FakeClients is not loaded: $($env:STAMP_FAKE_CLIENTS)") }
        $clients = New-FakeClients
        $clients['kind'] = 'fake'
        return $clients
    }
    return @{
        kind      = 'live'
        graph     = New-NotBuiltClient -Name 'Graph' -Methods 'GetOrganization', 'GetSingleton', 'UpdateSingleton', 'ListStampObjects', 'FindGroupByDisplayName', 'ListConditionalAccessPolicies', 'ListAuthenticationStrengthPolicies', 'ListCompliancePolicies', 'ListConfigurationPolicies'
        operator  = New-NotBuiltClient -Name 'OperatorGraph' -Methods 'GetScopes', 'GetDefaultDomain', 'FindGroupByDisplayName', 'ListGroupMembers', 'CreateGroup', 'CreateUser', 'AddGroupMember', 'ListUserAuthenticationMethods', 'AssignDirectoryRole', 'ListRoleAssignmentScheduleInstances', 'ListRoleEligibility', 'GetMyObjectId'
        storage   = New-NotBuiltClient -Name 'Storage' -Methods 'ListIpRules', 'AddIpRule', 'RemoveIpRule', 'SetPublicNetworkAccess', 'GetPublicNetworkAccess', 'ProbeBlob', 'PutBlobIfAbsent', 'GetBlob'
        network   = New-NotBuiltClient -Name 'Network' -Methods 'GetEgressAddress'
        terraform = New-NotBuiltClient -Name 'Terraform' -Methods 'Plan', 'Apply', 'Destroy'
    }
}
