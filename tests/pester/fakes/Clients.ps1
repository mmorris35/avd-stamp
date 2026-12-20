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
        security_defaults   = [ordered]@{ id = 'securityDefaults'; is_enabled = $true }
        egress              = $Egress
        egress_after_body   = $null
        apply_delay_seconds = 0
        add_ip_rule_throws  = $false
        stamp_objects       = @()
        storage             = [ordered]@{ $Account = [ordered]@{ public_network_access = 'Disabled'; rules = @() } }
        calls               = @()
    }
    $env:STAMP_FAKE_STATE_DIR = $Dir
    [System.IO.File]::WriteAllText((Join-Path $Dir 'fake-state.json'), ($state | ConvertTo-Json -Depth 16))
    return $state
}

function New-FakeClients {
    $graph = [pscustomobject]@{ kind = 'fake'; name = 'Graph' }
    $graph | Add-Member ScriptMethod GetOrganization { (Read-FakeState).organization }
    $graph | Add-Member ScriptMethod GetSecurityDefaults { (Read-FakeState).security_defaults }
    $graph | Add-Member ScriptMethod ListStampObjects { @((Read-FakeState).stamp_objects) }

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
    $storage | Add-Member ScriptMethod ProbeBlob { param($account, $from)
        $s = Read-FakeState; $acct = $s.storage[$account]
        $allowed = $acct.public_network_access -eq 'Enabled' -and @($acct.rules | Where-Object { $_.value -eq $from }).Count -gt 0
        @{ status = $(if ($allowed) { 200 } else { 403 }) } }

    $network = [pscustomobject]@{ kind = 'fake'; name = 'Network' }
    $network | Add-Member ScriptMethod GetEgressAddress { (Read-FakeState).egress }

    $terraform = [pscustomobject]@{ kind = 'fake'; name = 'Terraform' }
    $terraform | Add-Member ScriptMethod Plan { param($values) $s = Read-FakeState; $s.calls += @("plan:$($values.mode)"); Save-FakeState $s; @{ resources_planned = 7 } }
    $terraform | Add-Member ScriptMethod Apply { param($planId)
        $s = Read-FakeState
        $delay = [int] $s.apply_delay_seconds
        if ($delay -gt 0) { Start-Sleep -Seconds $delay }
        $s = Read-FakeState; $s.calls += @("apply:$planId")
        if ($s.egress_after_body) { $s.egress = $s.egress_after_body }
        Save-FakeState $s; @{ resources_changed = 7 } }
    $terraform | Add-Member ScriptMethod Destroy { $s = Read-FakeState; $s.calls += @('destroy'); Save-FakeState $s; @{ resources_changed = 7 } }

    return @{ graph = $graph; storage = $storage; network = $network; terraform = $terraform }
}
