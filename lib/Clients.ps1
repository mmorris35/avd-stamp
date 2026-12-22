# The client seam. Live clients (J8a): Graph, OperatorGraph, Storage, Network and Arm are the REST clients in lib/clients/,
# method for method with the fakes (tests/pester/fakes/Clients.ps1, the contract); Terraform is still built with
# New-NotBuiltClient until J8b. Tests set STAMP_FAKE_CLIENTS to a script that defines New-FakeClients.
# Rules the live clients read: data/live-clients.json (URLs, API versions, caps, retry, egress services); the values file
# keys it names; the signer data/profiles.json allows for the profile. Tokens live in memory only.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'clients' 'Http.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Tokens.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Graph.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Arm.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Storage.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Network.ps1')

function New-NotBuiltClient {
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][string[]] $Methods)
    $client = [pscustomobject]@{ kind = 'live'; name = $Name }
    foreach ($m in $Methods) {
        $client | Add-Member -MemberType ScriptMethod -Name $m -Value ([scriptblock]::Create("throw (New-Refusal 'not-built' 'not built yet: live $Name client ($m)')"))
    }
    return $client
}

function New-WallClock {
    # The live clock. Tests use the fake clock (tests/pester/fakes/Clients.ps1), which advances on Sleep without waiting.
    $clock = [pscustomobject]@{ kind = 'live'; name = 'Clock' }
    $clock | Add-Member -MemberType ScriptMethod -Name Now -Value { return [datetime]::UtcNow }
    $clock | Add-Member -MemberType ScriptMethod -Name Sleep -Value { param([int] $Seconds) Start-Sleep -Seconds $Seconds }
    return $clock
}

function New-StampClients {
    <#
      .SYNOPSIS
      Returns @{ graph; operator; storage; network; terraform; arm; clock; kind }. graph is the stamp identity; operator is the
      signed-in operator's delegated Graph client (break-glass only, design section 3.1 / NB5); arm is the identity's view of
      the subscription and the resource listing (J7 gates and verify-clean); clock is the wall clock (polls and sign-in windows).
      -Values is the operator's values file (tenant_id, subscription_id, client_id, profile, signer; data/live-clients.json
      values_keys); the live clients read it on their first call, so a set built without it still shows its method surface.
      -Transport, -AssertionSource, -AzInvoker and -Sleeper exist for the offline tests; the defaults are HttpClient, the
      profile's signer, the az process and Start-Sleep.
    #>
    param([hashtable] $Values, [scriptblock] $Transport, [scriptblock] $AssertionSource, [scriptblock] $AzInvoker, [scriptblock] $Sleeper)
    if ($env:STAMP_FAKE_CLIENTS) {
        # The fake file is dot-sourced by the entry script (a dot-source inside a function dies with the function).
        if (-not (Get-Command New-FakeClients -ErrorAction SilentlyContinue)) { throw (New-Refusal 'fake-clients-missing' "STAMP_FAKE_CLIENTS is set but New-FakeClients is not loaded: $($env:STAMP_FAKE_CLIENTS)") }
        $clients = New-FakeClients
        $clients['kind'] = 'fake'
        return $clients
    }
    if ($null -eq $Values) { $Values = @{} }
    if (-not $Transport) { $Transport = { param($Request) Invoke-LiveHttpTransport -Request $Request } }
    $stamp = New-LiveTransportClient -TokenProvider (New-StampTokenProvider -Values $Values -AssertionSource $AssertionSource -Transport $Transport) -Transport $Transport -Sleeper $Sleeper
    $operator = New-LiveTransportClient -TokenProvider (New-OperatorTokenProvider -AzInvoker $AzInvoker) -Transport $Transport -Sleeper $Sleeper
    return @{
        kind      = 'live'
        graph     = New-LiveGraphClient -Transport $stamp
        operator  = New-LiveOperatorGraphClient -Transport $operator
        storage   = New-LiveStorageClient -Transport $stamp -Values $Values
        network   = New-LiveNetworkClient -Transport $stamp
        terraform = New-NotBuiltClient -Name 'Terraform' -Methods 'Plan', 'Apply', 'Destroy'
        arm       = New-LiveArmClient -Transport $stamp -Values $Values
        clock     = New-WallClock
    }
}
