# The client seam. Live clients (J8a, J8b): Graph, OperatorGraph, Storage, Network and Arm are the REST clients in
# lib/clients/, Terraform is the CLI client in lib/clients/Terraform.ps1, each method for method with the fakes
# (tests/pester/fakes/Clients.ps1, the contract). No client is built as a placeholder: the live-seam check (ci/live-seam.ps1)
# asserts that. Tests set STAMP_FAKE_CLIENTS to a script that defines New-FakeClients.
# Rules the live clients read: data/live-clients.json (URLs, API versions, caps, retry, egress services) and
# data/terraform.json (the CLI, the backend names, the root variables, the plan summary); the values file keys they name;
# the signer data/profiles.json allows for the profile. Tokens live in memory only.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'clients' 'Http.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Tokens.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Graph.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Arm.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Storage.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Network.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Terraform.ps1')
. (Join-Path $PSScriptRoot 'identity' 'BootstrapClient.ps1')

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
      Returns @{ graph; operator; storage; network; terraform; arm; bootstrap; signer; clock; signin; kind }. signin is the
      operator's own Graph sign-in (J12): Request(verb, scopes) declares what the run asks for, Count() how many browser sign-ins happened. graph is the stamp identity;
      operator is the signed-in operator's delegated Graph client (break-glass only, design section 3.1 / NB5); arm is the
      identity's resource listing (read-back and verify-clean); bootstrap is the operator's delegated Graph and ARM client for
      stamp bootstrap, the plan-time identity check, the account and tenant guards and the state account's network settings
      (lib/identity/BootstrapClient.ps1, J10); signer finds the profile's signer and key (Pair); clock is the wall clock (polls and sign-in windows).
      -Values is the operator's values file (tenant_id, subscription_id, client_id, profile, signer; data/live-clients.json
      values_keys); the live clients read it on their first call, so a set built without it still shows its method surface.
      -Transport, -AssertionSource, -AzInvoker, -Sleeper, -TerraformRunner and -SignerSource exist for the offline tests; the
      defaults are HttpClient, the profile's signer, the az process, Start-Sleep, the terraform process and the profile's signer.
    #>
    param([hashtable] $Values, [scriptblock] $Transport, $AssertionSource, [scriptblock] $AzInvoker, [scriptblock] $Sleeper, [scriptblock] $TerraformRunner, [scriptblock] $SignerSource, [scriptblock] $Browser, $SignInRules, [int] $SignInTimeoutSeconds = 0)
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
    # J12: ONE operator provider: the CLI's token for graph and arm, the operator's own Graph sign-in (lib/clients/OperatorSignIn.ps1)
    # for graph_operator. The OperatorGraph client runs on the sign-in alone; the bootstrap client gets the shared provider and
    # data/bootstrap-client.json decides, URL prefix by URL prefix, which resource a call uses. The browser opens lazily.
    $az = New-OperatorTokenProvider -AzInvoker $AzInvoker -Resources @((Get-LiveClientRules).operator.bootstrap_resources)
    $signin = New-OperatorGraphSignInProvider -Values $Values -Transport $Transport -AzProvider $az -Browser $Browser -Rules $SignInRules -TimeoutSeconds $SignInTimeoutSeconds
    $az.GraphSignIn = $signin
    $operator = New-LiveTransportClient -TokenProvider $signin -Transport $Transport -Sleeper $Sleeper
    $bootstrap = New-BootstrapClient -Transport $Transport -AzInvoker $AzInvoker -Sleeper $Sleeper -TokenProvider $az
    return @{
        kind      = 'live'
        graph     = New-LiveGraphClient -Transport $stamp
        operator  = New-LiveOperatorGraphClient -Transport $operator
        storage   = New-LiveStorageClient -Transport $stamp -Operator $bootstrap -Values $Values
        network   = New-LiveNetworkClient -Transport $stamp
        terraform = New-LiveTerraformClient -Values $Values -Runner $TerraformRunner -SignerSource $SignerSource
        arm       = New-LiveArmClient -Transport $stamp -Values $Values
        bootstrap = $bootstrap
        signer    = New-StampSignerSource -SignerSource $SignerSource
        clock     = New-WallClock
        signin    = $signin
    }
}
