# Shared test setup. Dot-sourced from each *.Tests.ps1 BeforeAll.
Set-StrictMode -Version Latest

$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
$script:StampScript = Join-Path $script:RepoRoot 'stamp.ps1'
$script:FakeClients = Join-Path $PSScriptRoot 'fakes' 'Clients.ps1'

foreach ($libFile in 'Common', 'Values', 'Confirm', 'Freshness', 'PriorRecords', 'StateFirewall', 'Readback', 'Clients', 'TerraformArgs', 'CaReadback', 'Singletons', 'EncryptionAtHost', 'AgentRegistration', 'Connect', 'DesktopUser', 'App', 'breakglass', 'gates/Gates', 'gates/Enforce', 'readback/Assemble', 'undo/Undo', 'identity/Bootstrap') {
    $libPath = Join-Path $script:RepoRoot 'lib'
    foreach ($part in ($libFile -split '/')) { $libPath = Join-Path $libPath $part }
    . "$libPath.ps1"
}
. $script:FakeClients

function New-TestWorld {
    # A temp dir OUTSIDE the repo holding: fake state, prior records, state dir and a values file.
    # The fake tenant passes every J7 gate (Add-FakeStampTenant) unless -Bare asks for the empty tenant.
    param([string] $ProfileName = 'personal-research', [string] $Mode = 'CMMC', [switch] $Bare)
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $root | Out-Null
    $fakeDir = Join-Path $root 'fake'
    $env:STAMP_FAKE_STATE_DIR = $fakeDir
    $env:STAMP_FAKE_CLIENTS = $script:FakeClients
    New-FakeState -Dir $fakeDir | Out-Null
    if (-not $Bare) { Add-FakeStampTenant }
    $values = [ordered]@{
        profile               = $ProfileName
        mode                  = $Mode
        prior_records_dir     = (Join-Path $root 'prior')
        state_dir             = (Join-Path $root 'state')
        state_storage_account = 'ststampexample'
        # J7 gate inputs (data/gates.json values_keys): equal to the fake account and the seeded groups.
        tenant_id             = '11111111-2222-3333-4444-555555555555'
        subscription_id       = '44444444-4444-4444-4444-444444444444'
        emergency_group_id    = '12121212-1212-1212-1212-121212121212'
        stamp_admin_group_id  = '22222222-2222-2222-2222-222222222222'
        operator_user_object_id = '77777777-7777-7777-7777-777777777777'
        device_group_id       = '33333333-3333-3333-3333-333333333333'
        resource_group_name   = 'rg-stamp-example'
        # J10b: the state account's own resource group (never resource_group_name) and the region bootstrap creates it in.
        state_resource_group_name = 'rg-stamp-state-example'
        location              = 'eastus'
        # J9: the Entra device id the fake apply registers for the stamp VM (tests/pester/fakes/Clients.ps1); enforce compares it.
        vm_device_ids         = @('55555555-5555-5555-5555-555555555555')
        # J10: the stamp identity the fake tenant holds (Add-FakeStampIdentity) and the signer name the profile allows.
        client_id             = (Get-FakeStampClientId)
        signer                = 'software'
    }
    # The key bootstrap recorded; a bare tenant has none, because its bootstrap has not run. The same goes for the three
    # connect keys bootstrap finds (the desktop's user and the Azure Virtual Desktop service principal).
    if (-not $Bare) {
        $values['signer_thumbprint'] = [string] (Get-FakeSignerPair).Info.Thumbprint
        $values['desktop_user_object_id'] = '77777777-7777-7777-7777-777777777777'
        $values['desktop_user_upn'] = 'operator@example.onmicrosoft.com'
        $values['avd_service_principal_object_id'] = '99999999-0000-4000-8000-000000000009'
    }
    $valuesPath = Join-Path $root 'values.json'
    $values | ConvertTo-Json | Set-Content -LiteralPath $valuesPath -Encoding utf8
    return [ordered]@{ root = $root; fake = $fakeDir; values = $valuesPath; valuesObject = $values; prior = $values.prior_records_dir; state = $values.state_dir }
}

function New-StampedTestWorld {
    # A world with the desktop planned and built. The build is made once for each test file; every later call puts the whole
    # folder back as that build left it, at the same path (the fake tenant, the state folder and the values file name it), so
    # each test starts from an untouched desktop. The folder is replaced, never written over, and what is returned is a new
    # object with the values read again from the file: nothing of an earlier test stays.
    if (-not (Get-Variable -Name StampedWorld -Scope Script -ErrorAction SilentlyContinue)) { $script:StampedWorld = $null }
    if ($null -eq $script:StampedWorld) {
        $w = New-TestWorld
        foreach ($step in @(@{ verb = 'plan'; typed = @() }, @{ verb = 'apply'; typed = @((Get-StampData 'confirmations').phrases.apply) })) {
            $r = Invoke-Stamp -Verb $step.verb -Values $w.values -Typed $step.typed
            if ($r.exit -ne 0) { throw "the test's desktop could not be built: stamp $($step.verb) exited $($r.exit): $($r.output)" }
        }
        Copy-Item -LiteralPath $w.root -Destination "$($w.root)-kept" -Recurse -Force
        $script:StampedWorld = $w
    } else {
        $w = $script:StampedWorld   # never handed out itself
        Remove-Item -LiteralPath $w.root -Recurse -Force
        Copy-Item -LiteralPath "$($w.root)-kept" -Destination $w.root -Recurse -Force
        $env:STAMP_FAKE_STATE_DIR = Join-Path $w.root 'fake'; $env:STAMP_FAKE_CLIENTS = $script:FakeClients
    }
    $mine = [ordered]@{}
    foreach ($k in $w.Keys) { $mine[$k] = $(if ($k -ceq 'valuesObject') { Get-Content -LiteralPath $w.values -Raw | ConvertFrom-Json -AsHashtable } else { $w[$k] }) }
    return $mine
}

function Set-TestValues {
    param([Parameter(Mandatory)] $World, [Parameter(Mandatory)][hashtable] $Changes)
    $v = Get-Content -LiteralPath $World.values -Raw | ConvertFrom-Json -AsHashtable
    foreach ($k in $Changes.Keys) { $v[$k] = $Changes[$k] }
    $v | ConvertTo-Json | Set-Content -LiteralPath $World.values -Encoding utf8
}

function Edit-FakeState {
    param([Parameter(Mandatory)][scriptblock] $Edit)
    $s = Read-FakeState
    & $Edit $s
    Save-FakeState $s
}

function Remove-FakeDevicesNamed {
    # Takes the devices with a name, and their group memberships, out of a fake state. Returns their object ids.
    param([Parameter(Mandatory)] $State, [Parameter(Mandatory)][string] $Name)
    $ids = @($State.devices | Where-Object { $_.displayName -eq $Name } | ForEach-Object { [string] $_.id })
    $State.devices = @($State.devices | Where-Object { [string] $_.id -notin $ids })
    foreach ($g in $State.groups) { $g.members = @($g.members | Where-Object { [string] $_ -notin $ids }) }
    return $ids
}

function Remove-FakeLeftoverDevice {
    # The operator's step between an undo and the next stamp (C2): the deleted VM's Entra device, which the fake Destroy leaves
    # as the service does, is deleted by hand. Its group memberships go with it, as in Entra. Returns how many were removed.
    $name = [string] (Get-StampData 'avd').session_host.vm_name
    $s = Read-FakeState
    $gone = @(Remove-FakeDevicesNamed -State $s -Name $name)
    Save-FakeState $s
    return $gone.Count
}

function New-StampCopy {
    # The stamp's own files, as data/folder.json lists them one by one, in a folder of the test's own: a copy of Stamp
    # without a .git, as an installed one is. Returns the folder.
    param([Parameter(Mandatory)][string] $To)
    foreach ($f in @((Get-StampData 'folder').stamp_files.files)) {
        $path = Join-Path $To $f
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot $f) -Destination $path
    }
    return $To
}

function Invoke-Stamp {
    # Runs stamp.ps1 as its own process (the way the operator does), with optional typed lines on stdin.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Verb, [string] $Values, [string[]] $Typed = @(), [string] $WorkingDirectory = $script:RepoRoot, [string[]] $ExtraArgs = @(), [string] $Script = $script:StampScript)   # -Script: the stamp.ps1 of a copy (New-StampCopy)
    $pwsh = (Get-Process -Id $PID).Path
    $argList = @('-NoProfile', '-NonInteractive', '-File', $Script, $Verb)
    if ($Values) { $argList += @('-Values', $Values) }
    $argList += $ExtraArgs
    $stdin = ($Typed -join "`n") + "`n"
    Push-Location $WorkingDirectory
    try {
        $out = $stdin | & $pwsh @argList 2>&1 | ForEach-Object { "$_" -replace '\x1b\[[0-9;]*m', '' }   # colour codes stripped
        $code = $LASTEXITCODE
    } finally { Pop-Location }
    return [ordered]@{ exit = $code; output = ($out -join "`n"); lines = @($out) }
}

function Get-LatestReadback {
    param([Parameter(Mandatory)] $World)
    $path = Join-Path $World.state 'readback' 'readback-latest.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
}

$script:Typed = @{ apply = [string] (Get-StampData 'confirmations').phrases.apply; tenant = '11111111-2222-3333-4444-555555555555' }   # tenant: the fake tenant's id; nobody types it

function New-StampClientsLiveForTest {
    # The live (not built) client set, built with the fake switch off, so tests can inspect its method surface.
    $saved = $env:STAMP_FAKE_CLIENTS
    try { $env:STAMP_FAKE_CLIENTS = $null; return New-StampClients } finally { $env:STAMP_FAKE_CLIENTS = $saved }
}
