# Fake az, terraform and clock for the rehearsal scripts (offline harness only). Loaded by Start-/Stop-Rehearsal.ps1
# when STAMP_REHEARSAL_FAKES names this file; it replaces New-RehearsalClients. The scenario and every call made live in
# JSON files under STAMP_REHEARSAL_FAKE_DIR, so a test can set the world up and read back what the scripts did.
# Each method says which az command and which response field it stands for.
Set-StrictMode -Version Latest

function Get-RehearsalFakeDir {
    if (-not $env:STAMP_REHEARSAL_FAKE_DIR) { throw 'STAMP_REHEARSAL_FAKE_DIR is not set' }
    return $env:STAMP_REHEARSAL_FAKE_DIR
}
function Read-RehearsalFakeScenario { return (Get-Content -LiteralPath (Join-Path (Get-RehearsalFakeDir) 'scenario.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 16) }
function Save-RehearsalFakeScenario { param($S) $S | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath (Join-Path (Get-RehearsalFakeDir) 'scenario.json') -Encoding utf8 }
function Add-RehearsalFakeCall {
    param([string] $Client, [string[]] $Arguments)
    $path = Join-Path (Get-RehearsalFakeDir) 'calls.jsonl'
    ([ordered]@{ client = $Client; args = @($Arguments) } | ConvertTo-Json -Compress -Depth 4) | Add-Content -LiteralPath $path -Encoding utf8
}

function New-RehearsalFakeScenario {
    # The default world: one signed-in subscription, the provider registered, the group absent, one unjoined session host
    # whose health checks appear on the second poll (domain checks failed, the rest succeeded), no leftovers, Azure's
    # NetworkWatcherRG present. Tests edit the result.
    param([Parameter(Mandatory)][string] $Dir)
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    $s = [ordered]@{
        account              = [ordered]@{ id = '0a0a0a0a-0000-4000-8000-000000000001'; name = 'Example Subscription'; tenantId = '11111111-2222-3333-4444-555555555555' }   # az account show: id, name, tenantId
        provider_state       = 'Registered'                                                                                                                                         # az provider show: registrationState
        group_exists         = $false                                                                                                                                               # az group exists
        session_host_statuses = @('Unavailable')                                                                                                                                    # ARM sessionHosts value[].properties.status per poll (last repeats)
        session_host_checks  = @(@{ healthCheckName = 'DomainJoinedCheck'; healthCheckResult = 'HealthCheckFailed' }, @{ healthCheckName = 'DomainTrustCheck'; healthCheckResult = 'HealthCheckFailed' }, @{ healthCheckName = 'SxSStackListenerCheck'; healthCheckResult = 'HealthCheckSucceeded' }, @{ healthCheckName = 'MonitoringAgentCheck'; healthCheckResult = 'HealthCheckSucceeded' }, @{ healthCheckName = 'MetaDataServiceCheck'; healthCheckResult = 'HealthCheckSucceeded' })   # ARM properties.sessionHostHealthCheckResults[] (healthCheckName, healthCheckResult)
        checks_from_poll     = 1                                                                                                                                                    # polls before this index report no checks yet (agent just registered)
        heartbeat_at_seconds = $null                                                                                                                                                # ARM properties.lastHeartBeat FIXED at this fake-clock second (an unjoined host's registration heartbeat never advances); $null = advancing, see the offset
        heartbeat_offset_seconds = 0                                                                                                                                                # ARM properties.lastHeartBeat = the fake clock plus this (negative = stale)
        session_host_count   = 1                                                                                                                                                    # ARM sessionHosts value[] length
        leftovers            = @()                                                                                                                                                  # az resource list --tag: id, name, type, resourceGroup
        network_watcher_rg   = $true                                                                                                                                                # az group exists NetworkWatcherRG
        network_watchers     = @(@{ name = 'NetworkWatcher_eastus'; resourceGroup = 'NetworkWatcherRG'; location = 'eastus' })                                                       # az network watcher list
        outputs              = [ordered]@{ resource_group_name = 'stamp-rehearsal-test'; host_pool_name = 'stamp-hp'; session_host_name = 'stamp-sh-0'; entra_join_extension_count = '0'; desktop_object_id = '33333333-3333-3333-3333-333333333333'; admin_password = 'SENTINEL-PASSWORD-qX7!pL2#' }
        registration_token   = 'SENTINEL-TOKEN-eyJhbGciOi'                                                                                                                          # the host pool registration token, as state would hold it
        apply_exit           = 0
        destroy_exit         = 0
        destroy_leaves_group = $false
        state_path           = ''
        clock_seconds        = 0
        apply_clock_seconds  = 0                                                                                                                                                    # seconds the fake clock advances during apply (a real apply takes minutes; the registration heartbeat falls inside it)
        leftovers_clear_after_polls = 0                                                                                                                                             # az resource list --tag returns `leftovers` for this many polls, then nothing (the eventually consistent listing); 0 = always
        leftover_polls       = 0                                                                                                                                                    # counter: resource list --tag calls so far
    }
    Save-RehearsalFakeScenario $s
    $calls = Join-Path $Dir 'calls.jsonl'
    if (Test-Path -LiteralPath $calls) { Remove-Item -LiteralPath $calls -Force }
    return $s
}

function Get-RehearsalFakeCalls {
    $path = Join-Path (Get-RehearsalFakeDir) 'calls.jsonl'
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    return @(Get-Content -LiteralPath $path | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable })
}

function New-RehearsalClients {
    param([Parameter(Mandatory)][string] $WorkingDirectory)
    $az = [pscustomobject]@{}
    $az | Add-Member -MemberType ScriptMethod -Name AccountShow -Value { Add-RehearsalFakeCall 'az' @('account', 'show'); return (Read-RehearsalFakeScenario).account }
    $az | Add-Member -MemberType ScriptMethod -Name ProviderShow -Value { param($Namespace) Add-RehearsalFakeCall 'az' @('provider', 'show', $Namespace); return @{ namespace = $Namespace; registrationState = (Read-RehearsalFakeScenario).provider_state } }
    $az | Add-Member -MemberType ScriptMethod -Name GroupExists -Value {
        param($Name)
        Add-RehearsalFakeCall 'az' @('group', 'exists', $Name)
        $s = Read-RehearsalFakeScenario
        if ($Name -eq 'NetworkWatcherRG') { return [bool] $s.network_watcher_rg }
        return [bool] $s.group_exists
    }
    $az | Add-Member -MemberType ScriptMethod -Name RestGet -Value {
        param($Url)
        Add-RehearsalFakeCall 'az' @('rest', 'get', $Url)
        $s = Read-RehearsalFakeScenario
        $statuses = @($s.session_host_statuses)
        $i = [int] [math]::Floor(([int] $s.clock_seconds) / 30)   # one status per 30-second poll; the last one repeats
        $status = if ($statuses.Count -eq 0) { 'Unavailable' } elseif ($i -lt $statuses.Count) { $statuses[$i] } else { $statuses[-1] }
        $beatSeconds = if ($s.ContainsKey('heartbeat_at_seconds') -and $null -ne $s.heartbeat_at_seconds) { [int] $s.heartbeat_at_seconds } else { [int] $s.clock_seconds + [int] $s.heartbeat_offset_seconds }
        $now = [datetime]::new(2026, 12, 20, 12, 0, 0, [System.DateTimeKind]::Utc).AddSeconds($beatSeconds)
        $checks = if ($i -ge [int] $s.checks_from_poll) { @($s.session_host_checks) } else { @() }
        $hosts = @(for ($n = 0; $n -lt [int] $s.session_host_count; $n++) { @{ name = "stamp-sh-$n"; properties = @{ status = $status; lastHeartBeat = $now.ToString('o'); sessionHostHealthCheckResults = $checks } } })
        return @{ value = $hosts }
    }
    $az | Add-Member -MemberType ScriptMethod -Name ResourceListByTag -Value {
        param($Key, $Value)
        Add-RehearsalFakeCall 'az' @('resource', 'list', '--tag', "$Key=$Value")
        $s = Read-RehearsalFakeScenario
        $s.leftover_polls = [int] $s.leftover_polls + 1; Save-RehearsalFakeScenario $s
        $clearAfter = [int] $s.leftovers_clear_after_polls
        if ($clearAfter -gt 0 -and [int] $s.leftover_polls -gt $clearAfter) { return @() }   # the listing caught up
        return @($s.leftovers)
    }
    $az | Add-Member -MemberType ScriptMethod -Name NetworkWatcherList -Value { Add-RehearsalFakeCall 'az' @('network', 'watcher', 'list'); return @((Read-RehearsalFakeScenario).network_watchers) }

    $tf = [pscustomobject]@{ WorkingDirectory = $WorkingDirectory }
    $tf | Add-Member -MemberType ScriptMethod -Name Run -Value {
        param([string[]] $Arguments)
        Add-RehearsalFakeCall 'terraform' $Arguments
        $s = Read-RehearsalFakeScenario
        switch ($Arguments[0]) {
            'init' {
                $bc = @($Arguments | Where-Object { $_ -like '-backend-config=path=*' })
                if ($bc.Count -eq 1) { $s.state_path = $bc[0].Substring('-backend-config=path='.Length); Save-RehearsalFakeScenario $s }
                return [ordered]@{ exit = 0; lines = @('Terraform has been successfully initialized!') }
            }
            'plan' { return [ordered]@{ exit = 0; lines = @('Plan: 17 to add, 0 to change, 0 to destroy.') } }
            'apply' {
                if ([int] $s.apply_exit -ne 0) { return [ordered]@{ exit = [int] $s.apply_exit; lines = @('Error: apply failed (fake)') } }
                # Real state holds the sensitive values in clear: model that, so the log twin has something to catch.
                $state = @{ version = 4; outputs = @{ admin_password = @{ value = $s.outputs.admin_password; sensitive = $true } }; resources = @(@{ type = 'azurerm_virtual_desktop_host_pool_registration_info'; instances = @(@{ attributes = @{ token = $s.registration_token } }) }) }
                $state | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $s.state_path -Encoding utf8
                $s.group_exists = $true
                $s.clock_seconds = [int] $s.clock_seconds + [int] $s.apply_clock_seconds   # the apply takes time; the clock moves
                Save-RehearsalFakeScenario $s
                return [ordered]@{ exit = 0; lines = @('Apply complete! Resources: 17 added, 0 changed, 0 destroyed.', '', 'Outputs:', '', "host_pool_name = `"$($s.outputs.host_pool_name)`"", 'admin_password = (sensitive value)') }
            }
            'destroy' {
                if ([int] $s.destroy_exit -ne 0) { return [ordered]@{ exit = [int] $s.destroy_exit; lines = @('Error: destroy failed (fake)') } }
                if (Test-Path -LiteralPath $s.state_path) { Copy-Item -LiteralPath $s.state_path -Destination "$($s.state_path).backup" -Force }   # terraform keeps the previous state as .backup
                @{ version = 4; outputs = @{}; resources = @() } | ConvertTo-Json | Set-Content -LiteralPath $s.state_path -Encoding utf8
                $s.group_exists = [bool] $s.destroy_leaves_group; Save-RehearsalFakeScenario $s
                return [ordered]@{ exit = 0; lines = @('Destroy complete! Resources: 17 destroyed.') }
            }
            'output' {
                $name = $Arguments[-1]
                if ($s.outputs.ContainsKey($name)) { return [ordered]@{ exit = 0; lines = @([string] $s.outputs[$name]) } }   # -raw prints the value in clear, sensitive or not
                return [ordered]@{ exit = 1; lines = @("Error: Output `"$name`" not found") }
            }
            default { return [ordered]@{ exit = 1; lines = @("fake terraform: unknown command $($Arguments[0])") } }
        }
    }

    $clock = [pscustomobject]@{}
    $clock | Add-Member -MemberType ScriptMethod -Name Now -Value { return [datetime]::new(2026, 12, 20, 12, 0, 0, [System.DateTimeKind]::Utc).AddSeconds([int] (Read-RehearsalFakeScenario).clock_seconds) }
    $clock | Add-Member -MemberType ScriptMethod -Name Sleep -Value { param([int] $Seconds) Add-RehearsalFakeCall 'clock' @('sleep', "$Seconds"); $s = Read-RehearsalFakeScenario; $s.clock_seconds = [int] $s.clock_seconds + $Seconds; Save-RehearsalFakeScenario $s }
    return [ordered]@{ az = $az; terraform = $tf; clock = $clock; kind = 'fake' }
}
