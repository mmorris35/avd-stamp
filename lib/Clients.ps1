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
. (Join-Path $PSScriptRoot 'clients' 'Launcher.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Apps.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Msi.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Releases.ps1')
. (Join-Path $PSScriptRoot 'clients' 'Tools.ps1')
. (Join-Path $PSScriptRoot 'identity' 'BootstrapClient.ps1')

function New-WallClock {
    # The live clock. Tests use the fake clock (tests/pester/fakes/Clients.ps1), which advances on Sleep without waiting.
    $clock = [pscustomobject]@{ kind = 'live'; name = 'Clock' }
    $clock | Add-Member -MemberType ScriptMethod -Name Now -Value { return [datetime]::UtcNow }
    $clock | Add-Member -MemberType ScriptMethod -Name Today -Value { return [datetime]::UtcNow }   # what the settings review's age is counted from
    $clock | Add-Member -MemberType ScriptMethod -Name Sleep -Value { param([int] $Seconds) Start-Sleep -Seconds $Seconds }
    return $clock
}

function New-StampClients {
    <#
      .SYNOPSIS
      Returns @{ graph; operator; storage; network; terraform; arm; bootstrap; signer; clock; launcher; apps; msi; releases; tools; kind }. apps and msi are stamp app's (Intune
      programs as the stamp identity; the MSI on this machine). launcher opens the
      desktop's address on this machine (stamp connect, lib/clients/Launcher.ps1). graph is the stamp identity;
      operator is the signed-in operator's delegated Graph client (break-glass only, design section 3.1 / NB5); arm is the
      identity's resource listing (read-back and verify-clean); bootstrap is the operator's delegated Graph and ARM client for
      stamp bootstrap, the plan-time identity check, the account and tenant guards and the state account's network settings
      (lib/identity/BootstrapClient.ps1, J10); signer finds the profile's signer and key (Pair); clock is the wall clock (polls and sign-in windows).
      -Values is the operator's values file (tenant_id, subscription_id, client_id, profile, signer; data/live-clients.json
      values_keys); the live clients read it on their first call, so a set built without it still shows its method surface.
      -Transport, -AssertionSource, -AzInvoker, -Sleeper, -TerraformRunner and -SignerSource exist for the offline tests; the
      defaults are HttpClient, the profile's signer, the az process, Start-Sleep, the terraform process and the profile's signer.
    #>
    param([hashtable] $Values, [scriptblock] $Transport, $AssertionSource, [scriptblock] $AzInvoker, [scriptblock] $Sleeper, [scriptblock] $TerraformRunner, [scriptblock] $SignerSource)
    Set-StampToolValues -Values $Values   # which copy of a tool a verb uses: the values file's path comes first (lib/clients/Tools.ps1)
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
    $bootstrap = New-BootstrapClient -Transport $Transport -AzInvoker $AzInvoker -Sleeper $Sleeper
    return @{
        kind      = 'live'
        graph     = New-LiveGraphClient -Transport $stamp
        operator  = New-LiveOperatorGraphClient -Transport $operator
        storage   = New-LiveStorageClient -Transport $stamp -Operator $bootstrap -Values $Values
        network   = New-LiveNetworkClient -Transport $stamp
        terraform = New-LiveTerraformClient -Values $Values -Runner $TerraformRunner -SignerSource $SignerSource
        arm       = New-LiveArmClient -Transport $stamp -Values $Values
        bootstrap = $bootstrap
        signer    = New-StampSignerSource -SignerSource $SignerSource -Transport $Transport
        clock     = New-WallClock
        launcher  = New-LiveLauncher
        apps      = New-LiveAppsClient -Transport $stamp
        msi       = New-LiveMsiReader
        releases  = New-LiveReleasesClient -Transport $Transport   # stamp new-version: GitHub's latest release, no token
        tools     = New-LiveToolsClient -Values $Values -Transport $Transport   # stamp tools: what is there of Terraform and the Azure CLI, and the fetch
    }
}
