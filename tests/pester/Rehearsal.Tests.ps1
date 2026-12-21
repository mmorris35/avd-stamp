# Job J5 checks 4 and 5: the rehearsal root's structure, and the Start-/Stop-Rehearsal twins against fake az, terraform
# and clock (tests/pester/fakes/RehearsalClients.ps1). No Azure, Graph or tenant call; no terraform run.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    . (Join-Path $RepoRoot 'rehearsal' 'avd-only' 'lib' 'Rehearsal.ps1')
    . (Join-Path $PSScriptRoot 'fakes' 'RehearsalClients.ps1')
    $script:Rehearsal = Join-Path $RepoRoot 'rehearsal' 'avd-only'
    $script:Rules = Get-RehearsalRules

    function New-PrivateTestDirectory {
        # A directory only the current user can reach: mode 0700 on POSIX; on Windows a protected ACL with one rule, the
        # current user's SID with FullControl (the shape Test-PrivateDirectory accepts).
        param([Parameter(Mandatory)][string] $Path)
        if ($IsWindows) {
            $sec = [System.Security.AccessControl.DirectorySecurity]::new()
            $sec.SetAccessRuleProtection($true, $false)
            $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            $sec.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($me, [System.Security.AccessControl.FileSystemRights]::FullControl, 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
            [System.IO.FileSystemAclExtensions]::CreateDirectory($sec, $Path) | Out-Null
        } else {
            New-Item -ItemType Directory -Path $Path | Out-Null
            [System.IO.File]::SetUnixFileMode($Path, [System.IO.UnixFileMode] 'UserRead, UserWrite, UserExecute')
        }
        return $Path
    }
    function New-RehearsalWorld {
        # A temp dir OUTSIDE the repo: a private state dir, the fake scenario dir and a values file naming the fake's subscription.
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-rehearsal-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $root | Out-Null
        $stateDir = New-PrivateTestDirectory -Path (Join-Path $root 'state')
        $fakeDir = Join-Path $root 'fake'
        $env:STAMP_REHEARSAL_FAKE_DIR = $fakeDir
        $scenario = New-RehearsalFakeScenario -Dir $fakeDir
        $values = [ordered]@{
            subscription_id     = $scenario.account.id
            resource_group_name = 'stamp-rehearsal-test'
            location            = 'eastus'
            vm_size             = 'Standard_D4as_v5'
            state_dir           = $stateDir
        }
        $valuesPath = Join-Path $root 'values.json'
        $values | ConvertTo-Json | Set-Content -LiteralPath $valuesPath -Encoding utf8
        $env:STAMP_REHEARSAL_FAKES = Join-Path $PSScriptRoot 'fakes' 'RehearsalClients.ps1'
        return [ordered]@{ root = $root; state = $stateDir; fake = $fakeDir; values = $valuesPath; valuesObject = $values; scenario = $scenario }
    }
    function Set-RehearsalValues {
        param([Parameter(Mandatory)] $World, [Parameter(Mandatory)][hashtable] $Changes)
        $v = Get-Content -LiteralPath $World.values -Raw | ConvertFrom-Json -AsHashtable
        foreach ($k in $Changes.Keys) { $v[$k] = $Changes[$k] }
        $v | ConvertTo-Json | Set-Content -LiteralPath $World.values -Encoding utf8
    }
    function Edit-RehearsalScenario {
        param([Parameter(Mandatory)][scriptblock] $Edit)
        $s = Read-RehearsalFakeScenario
        & $Edit $s
        Save-RehearsalFakeScenario $s
    }
    function Invoke-Rehearsal {
        # Runs Start- or Stop-Rehearsal.ps1 as its own process, the way the operator does, with optional typed lines on stdin.
        param([Parameter(Mandatory)][ValidateSet('Start', 'Stop')][string] $Verb, [Parameter(Mandatory)][string] $Values, [string[]] $Typed = @())
        $pwsh = (Get-Process -Id $PID).Path
        $scriptPath = Join-Path $script:Rehearsal "$Verb-Rehearsal.ps1"
        $stdin = ($Typed -join "`n") + "`n"
        $out = $stdin | & $pwsh -NoProfile -NonInteractive -File $scriptPath -Values $Values 2>&1 | ForEach-Object { "$_" -replace '\x1b\[[0-9;]*m', '' }
        return [ordered]@{ exit = $LASTEXITCODE; output = ($out -join "`n"); lines = @($out) }
    }
    function Get-TerraformCalls { return @(Get-RehearsalFakeCalls | Where-Object { $_.client -eq 'terraform' }) }
}

Describe 'rehearsal root structure (check 4)' {
    BeforeAll { $script:tf = (Get-ChildItem -LiteralPath $Rehearsal -Filter '*.tf' | Get-Content -Raw) -join "`n" }
    It 'uses only azurerm, azapi and random: no azuread or msgraph provider block or requirement' {
        $tf | Should -Not -Match '(?m)^\s*provider\s+"(azuread|msgraph)"'
        $tf | Should -Not -Match '(?m)^\s*(azuread|msgraph)\s*=\s*\{'
        $tf | Should -Not -Match 'hashicorp/azuread|microsoft/msgraph'
    }
    It 'authenticates with the operator CLI sign-in (use_cli = true) while the product root keeps OIDC only' {
        ([regex]::Matches($tf, '(?m)^\s*use_cli\s*=\s*true')).Count | Should -Be 2
        $tf | Should -Not -Match 'use_oidc|oidc_request'
        $product = Get-Content (Join-Path $RepoRoot 'providers.tf') -Raw
        ([regex]::Matches($product, '(?m)^\s*use_cli\s*=\s*false')).Count | Should -Be 4
        $product | Should -Not -Match 'use_cli\s*=\s*true'
    }
    It '[R3] declares no variable named like entra_join and passes the literal false to the module' {
        $tf | Should -Not -Match '(?i)variable\s+"[^"]*entra[_-]?join'
        $tf | Should -Match '(?m)^\s*entra_join\s*=\s*false\s*$'
        $tf | Should -Not -Match 'entra_join\s*=\s*var\.'
    }
    It 'plans no role assignment and no user assignment to the application group' {
        $tf | Should -Not -Match 'azurerm_role_assignment|azapi_resource"\s+"[^"]*role|Microsoft\.Authorization'
    }
    It 'resource group prefix comes from data, and the variable validation uses it' {
        $Rules.resource_group_prefix | Should -Be 'stamp-rehearsal-'
        $tf | Should -Match 'startswith\(var\.resource_group_name,\s*local\.avd\.rehearsal\.resource_group_prefix\)'
    }
    It '[R1] the backend is local with no path in the repo: partial configuration, filled from the state_dir value' {
        $tf | Should -Match '(?m)^\s*backend\s+"local"\s*\{\s*\}'
        $tf | Should -Not -Match '(?m)^\s*path\s*='
    }
    It 'README says it is a pre-S1 test harness, cites the price and says Stop deletes the whole group' {
        $readme = Get-Content (Join-Path $Rehearsal 'README.md') -Raw
        $readme | Should -Match 'pre-S1'
        $readme | Should -Match 'Stop-Rehearsal deletes the whole group'
        $readme | Should -Match 'Standard_D4as_v5'
        $readme | Should -Match 'prices\.azure\.com|azure\.microsoft\.com/pricing'
    }
}

Describe 'rehearsal group name (both scripts refuse without the prefix)' {
    It 'accepts the prefix plus a suffix and refuses the rest by name' {
        Test-RehearsalGroupName -Name 'stamp-rehearsal-01' -Rules $Rules | Should -BeTrue
        { Test-RehearsalGroupName -Name 'rg-production' -Rules $Rules } | Should -Throw -ExpectedMessage "*'rg-production'*rehearsal prefix*"
        { Test-RehearsalGroupName -Name 'stamp-rehearsal-' -Rules $Rules } | Should -Throw -ExpectedMessage '*rehearsal prefix*'
        { Test-RehearsalGroupName -Name 'Stamp-Rehearsal-01' -Rules $Rules } | Should -Throw -ExpectedMessage '*rehearsal prefix*'
        { Test-RehearsalGroupName -Name ' stamp-rehearsal-01' -Rules $Rules } | Should -Throw -ExpectedMessage '*rehearsal prefix*'
    }
    It 'property: 300 generated names classify exactly as "starts with the prefix and has a suffix" (ordinal)' {
        $rng = [System.Random]::new(20261220)
        $prefix = [string] $Rules.resource_group_prefix
        $pieces = @('stamp', 'rehearsal', 'Stamp', 'REHEARSAL', 'rg', 'prod', '01', 'x', '-', '_', '', ' ', 'stamp-rehearsal', 'stamp-rehearsal-', 'tamp-rehearsal-')
        $accepted = 0; $refused = 0
        for ($i = 0; $i -lt 300; $i++) {
            $n = $rng.Next(1, 5)
            $name = -join (1..$n | ForEach-Object { $pieces[$rng.Next(0, $pieces.Count)] })
            if ($rng.Next(0, 3) -eq 0) { $name = $prefix + $name }
            $expected = $name.StartsWith($prefix, [System.StringComparison]::Ordinal) -and $name.Length -gt $prefix.Length
            $got = $true
            try { Test-RehearsalGroupName -Name $name -Rules $Rules | Out-Null } catch { $got = $false }
            $got | Should -Be $expected -Because "'$name'"
            if ($got) { $accepted++ } else { $refused++ }
        }
        $accepted | Should -BeGreaterThan 20
        $refused | Should -BeGreaterThan 20
    }
}

Describe 'state directory [R1]' {
    BeforeEach { $script:w = New-RehearsalWorld }
    It 'accepts a 0700 directory outside the repo' {
        Resolve-RehearsalStateDir -Path $w.state | Should -Be ((Resolve-Path $w.state).Path.TrimEnd([System.IO.Path]::DirectorySeparatorChar))
    }
    It 'refuses a missing directory by name' {
        { Resolve-RehearsalStateDir -Path (Join-Path $w.root 'nope') } | Should -Throw -ExpectedMessage '*not an existing directory*'
    }
    It 'refuses a directory inside the repository working tree, the repo root itself, and a sibling with the repo as prefix is fine' {
        $inside = Join-Path $RepoRoot 'tools' 'state-twin'
        New-Item -ItemType Directory -Path $inside -Force | Out-Null
        if (-not $IsWindows) { [System.IO.File]::SetUnixFileMode($inside, [System.IO.UnixFileMode] 'UserRead, UserWrite, UserExecute') }
        try {
            { Resolve-RehearsalStateDir -Path $inside } | Should -Throw -ExpectedMessage '*inside the repository working tree*'
            { Resolve-RehearsalStateDir -Path $RepoRoot } | Should -Throw -ExpectedMessage '*inside the repository working tree*'
        } finally { Remove-Item -LiteralPath $inside -Recurse -Force }
        $repoTwin = Join-Path $w.root 'repo'; $sibling = Join-Path $w.root 'repo-2'   # 'repo' is a string prefix of 'repo-2', not its parent
        New-Item -ItemType Directory -Path $repoTwin | Out-Null
        New-PrivateTestDirectory -Path $sibling | Out-Null
        { Resolve-RehearsalStateDir -Path $sibling -RepoRoot $repoTwin } | Should -Not -Throw
    }
    It 'refuses a directory whose mode is not 0700 (POSIX)' -Skip:$IsWindows {
        foreach ($mode in 'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute', 'UserRead, UserWrite, UserExecute, OtherRead', 'UserRead, UserWrite, UserExecute, GroupRead, GroupWrite, GroupExecute, OtherRead, OtherWrite, OtherExecute') {
            [System.IO.File]::SetUnixFileMode($w.state, [System.IO.UnixFileMode] $mode)
            { Resolve-RehearsalStateDir -Path $w.state } | Should -Throw -ExpectedMessage '*must be mode 0700*' -Because $mode
        }
        [System.IO.File]::SetUnixFileMode($w.state, [System.IO.UnixFileMode] 'UserRead, UserWrite, UserExecute')
        { Resolve-RehearsalStateDir -Path $w.state } | Should -Not -Throw
    }
    It 'refuses a directory whose Windows ACL names anyone but the current user' -Skip:(-not $IsWindows) {
        $dir = Join-Path $w.root 'acl-twin'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $info = [System.IO.DirectoryInfo]::new($dir)
        $acl = [System.IO.FileSystemAclExtensions]::GetAccessControl($info)
        $acl.SetAccessRuleProtection($true, $false)
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $everyone = [System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::WorldSid, $null)
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($me, [System.Security.AccessControl.FileSystemRights]::FullControl, 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($everyone, [System.Security.AccessControl.FileSystemRights]::Read, 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
        [System.IO.FileSystemAclExtensions]::SetAccessControl($info, $acl)
        Test-PrivateDirectory -Path $dir | Should -BeFalse
        $acl.RemoveAccessRuleAll([System.Security.AccessControl.FileSystemAccessRule]::new($everyone, [System.Security.AccessControl.FileSystemRights]::Read, 'Allow'))
        [System.IO.FileSystemAclExtensions]::SetAccessControl($info, $acl)
        Test-PrivateDirectory -Path $dir | Should -BeTrue
    }
    It 'Start refuses a state dir inside the repo before any az or terraform call' {
        $inside = Join-Path $RepoRoot 'tools' 'state-twin2'
        New-Item -ItemType Directory -Path $inside -Force | Out-Null
        try {
            Set-RehearsalValues -World $w -Changes @{ state_dir = $inside }
            $r = Invoke-Rehearsal -Verb Start -Values $w.values
            $r.exit | Should -Be 2
            $r.output | Should -Match 'REFUSED: state-dir-in-repo'
            @(Get-RehearsalFakeCalls).Count | Should -Be 0
        } finally { Remove-Item -LiteralPath $inside -Recurse -Force }
    }
}

Describe 'values file' {
    BeforeEach { $script:w = New-RehearsalWorld }
    It 'reads exactly the data keys and refuses an unknown key, a missing key and a bad subscription id' {
        $v = Read-RehearsalValues -Path $w.values -Rules $Rules
        $v.resource_group_name | Should -Be 'stamp-rehearsal-test'
        Set-RehearsalValues -World $w -Changes @{ entra_join = $false }
        { Read-RehearsalValues -Path $w.values -Rules $Rules } | Should -Throw -ExpectedMessage "*key 'entra_join' is not one of*"
        $w2 = New-RehearsalWorld
        Set-RehearsalValues -World $w2 -Changes @{ subscription_id = 'NOT-A-GUID' }
        { Read-RehearsalValues -Path $w2.values -Rules $Rules } | Should -Throw -ExpectedMessage '*lowercase GUID*'
        $w3 = New-RehearsalWorld
        $raw = Get-Content -LiteralPath $w3.values -Raw | ConvertFrom-Json -AsHashtable
        $raw.Remove('state_dir'); $raw | ConvertTo-Json | Set-Content -LiteralPath $w3.values
        { Read-RehearsalValues -Path $w3.values -Rules $Rules } | Should -Throw -ExpectedMessage "*lacks 'state_dir'*"
    }
    It 'the default location comes from data, and a location off regions.allowed is refused by name' {
        $raw = Get-Content -LiteralPath $w.values -Raw | ConvertFrom-Json -AsHashtable
        $raw.Remove('location'); $raw | ConvertTo-Json | Set-Content -LiteralPath $w.values
        (Read-RehearsalValues -Path $w.values -Rules $Rules).location | Should -Be $Rules.default_location
        $w2 = New-RehearsalWorld
        Set-RehearsalValues -World $w2 -Changes @{ location = 'brazilsouth' }
        { Read-RehearsalValues -Path $w2.values -Rules $Rules } | Should -Throw -ExpectedMessage "*location 'brazilsouth' is not on data/avd.json regions.allowed*"
    }
    It 'the var file it writes has no entra_join key' {
        $v = Read-RehearsalValues -Path $w.values -Rules $Rules
        $p = Write-RehearsalVarFile -Values $v -Path (Join-Path $w.state 'rehearsal.tfvars.json')
        $json = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json -AsHashtable
        @($json.Keys | Sort-Object) | Should -Be @('location', 'resource_group_name', 'subscription_id', 'vm_size')
    }
}

Describe 'Start-Rehearsal (check 5, S1, S3, R2)' {
    BeforeEach { $script:w = New-RehearsalWorld }
    It 'prints the subscription name and id, plans, takes the typed id, applies, then reads the session host healthy except the expected unjoined checks' {
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.output | Should -Match 'clients = fake'
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match "subscription: Example Subscription \($($w.valuesObject.subscription_id)\)"
        $calls = Get-TerraformCalls
        @($calls | ForEach-Object { $_.args[0] }) | Should -Be @('init', 'plan', 'apply', 'output', 'output')
        $init = $calls[0].args
        @($init | Where-Object { $_ -like '-backend-config=path=*' }).Count | Should -Be 1
        ($init | Where-Object { $_ -like '-backend-config=path=*' }) | Should -Be "-backend-config=path=$(Join-Path $w.state 'terraform.tfstate')"
        $init | Should -Contain '-lockfile=readonly'
        $calls[2].args | Should -Contain '-auto-approve'
        # order: subscription line, then plan, then the apply
        $subLine = [array]::IndexOf($r.lines, ($r.lines | Where-Object { $_ -match '^\[stamp .*subscription: ' } | Select-Object -First 1))
        $planLine = [array]::IndexOf($r.lines, ($r.lines | Where-Object { $_ -match 'Plan: 17 to add' } | Select-Object -First 1))
        $applyLine = [array]::IndexOf($r.lines, ($r.lines | Where-Object { $_ -match 'Apply complete' } | Select-Object -First 1))
        $subLine | Should -BeLessThan $planLine
        $planLine | Should -BeLessThan $applyLine
        # [S1] registered, healthy except the expected unjoined checks, counts only, after the second poll
        $r.output | Should -Match 'session hosts registered: 1; healthy except the expected unjoined checks: DomainJoinedCheck, DomainTrustCheck; status: Unavailable \(after 2 poll\(s\)\)'
        $r.output | Should -Match 'not yet: SxSStackListenerCheck not reported yet'
        $r.output | Should -Not -Match 'stamp-sh-0'
        # the ARM GET shape
        $rest = @(Get-RehearsalFakeCalls | Where-Object { $_.client -eq 'az' -and $_.args[0] -eq 'rest' })
        $rest.Count | Should -Be 2
        $rest[0].args[2] | Should -Be "https://management.azure.com/subscriptions/$($w.valuesObject.subscription_id)/resourceGroups/stamp-rehearsal-test/providers/Microsoft.DesktopVirtualization/hostPools/stamp-hp/sessionHosts?api-version=$($Rules.session_hosts_api_version)"
        # the var file lives in the state dir, with no entra_join key
        $varFile = Get-Content -LiteralPath (Join-Path $w.state 'rehearsal.tfvars.json') -Raw | ConvertFrom-Json -AsHashtable
        $varFile.ContainsKey('entra_join') | Should -BeFalse
        $varFile.resource_group_name | Should -Be 'stamp-rehearsal-test'
        # the (fake) state exists where the backend was pointed, outside the repo
        Test-Path (Join-Path $w.state 'terraform.tfstate') | Should -BeTrue
    }
    It '[R2] the run log has no line containing the admin password or the registration token, and never asks for output -json or show' {
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 0 -Because $r.output
        $state = Get-Content -LiteralPath (Join-Path $w.state 'terraform.tfstate') -Raw
        $state | Should -Match 'SENTINEL-PASSWORD'    # the state really holds them (that is why it lives outside the repo)
        $state | Should -Match 'SENTINEL-TOKEN'
        foreach ($line in $r.lines) {
            $line | Should -Not -Match 'SENTINEL-PASSWORD'
            $line | Should -Not -Match 'SENTINEL-TOKEN'
        }
        $outputs = @(Get-TerraformCalls | Where-Object { $_.args[0] -eq 'output' })
        foreach ($o in $outputs) { $o.args | Should -Not -Contain '-json'; $o.args[-1] | Should -BeIn @('host_pool_name', 'entra_join_extension_count') }
        @(Get-TerraformCalls | Where-Object { $_.args[0] -eq 'show' }).Count | Should -Be 0
        { Get-RehearsalOutput -Tf (New-RehearsalClients -WorkingDirectory $Rehearsal).terraform -Name 'admin_password' } | Should -Throw -ExpectedMessage "*'admin_password' is not one the rehearsal reads back*"
        { Invoke-RehearsalTerraform -Tf (New-RehearsalClients -WorkingDirectory $Rehearsal).terraform -Arguments @('output', '-json') } | Should -Throw -ExpectedMessage '*output -json would print sensitive outputs*'
    }
    It 'refuses a wrong or empty typed subscription id and never applies' {
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @('0a0a0a0a-0000-4000-8000-000000000002')
        $r.exit | Should -Be 2
        $r.output | Should -Match 'REFUSED: confirm-subscription-mismatch'
        @(Get-TerraformCalls | ForEach-Object { $_.args[0] }) | Should -Be @('init', 'plan')
        $w2 = New-RehearsalWorld
        $r2 = Invoke-Rehearsal -Verb Start -Values $w2.values -Typed @('')
        $r2.exit | Should -Be 2
        $r2.output | Should -Match 'REFUSED: confirm-subscription-empty'
    }
    It 'refuses when the signed-in subscription is not the one in the values file, before plan' {
        Edit-RehearsalScenario { param($s) $s.account.id = '0a0a0a0a-0000-4000-8000-000000000009' }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'REFUSED: subscription-mismatch'
        @(Get-TerraformCalls).Count | Should -Be 0
    }
    It 'refuses a resource group without the rehearsal prefix before any call' {
        Set-RehearsalValues -World $w -Changes @{ resource_group_name = 'rg-production' }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'REFUSED: rehearsal-group-prefix'
        @(Get-RehearsalFakeCalls).Count | Should -Be 0
    }
    It 'refuses when the DesktopVirtualization provider is not registered' {
        Edit-RehearsalScenario { param($s) $s.provider_state = 'NotRegistered' }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 2
        $r.output | Should -Match "REFUSED: provider-not-registered.*'NotRegistered'"
        @(Get-TerraformCalls).Count | Should -Be 0
    }
    It '[S1] a failed check outside the expected unjoined ones is a named failure after the 15-minute cap, with the state kept for Stop' {
        Edit-RehearsalScenario { param($s) ($s.session_host_checks | Where-Object { $_.healthCheckName -eq 'SxSStackListenerCheck' }).healthCheckResult = 'HealthCheckFailed' }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'REFUSED: session-host-not-healthy: failed: after 15 minutes the session host is not healthy: SxSStackListenerCheck HealthCheckFailed; run Stop-Rehearsal'
        $sleeps = @(Get-RehearsalFakeCalls | Where-Object { $_.client -eq 'clock' })
        ($sleeps | ForEach-Object { [int] $_.args[1] } | Measure-Object -Sum).Sum | Should -Be (15 * 60)
        $sleeps.Count | Should -Be 30
        Test-Path (Join-Path $w.state 'terraform.tfstate') | Should -BeTrue
        $stop = Invoke-Rehearsal -Verb Stop -Values $w.values
        $stop.exit | Should -Be 0 -Because $stop.output
    }
    It '[S1] a non-domain check that fails (MonitoringAgentCheck) is named too: only the two domain checks are expected' {
        Edit-RehearsalScenario { param($s) ($s.session_host_checks | Where-Object { $_.healthCheckName -eq 'MonitoringAgentCheck' }).healthCheckResult = 'HealthCheckFailed' }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'session-host-not-healthy: .*MonitoringAgentCheck HealthCheckFailed'
    }
    It '[S1] a stale heartbeat never passes, even with every check right' {
        Edit-RehearsalScenario { param($s) $s.heartbeat_offset_seconds = -3600 }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'session-host-not-healthy: .*no heartbeat since the apply began'
    }
    It '[S1] the registration heartbeat, written during the apply and before the wait began, passes (an unjoined host never heartbeats again)' {
        # The apply takes 300 s of fake time; the host's lastHeartBeat is FIXED at second 100: after the apply began (0), before the
        # wait began (300), and it never advances, as on a real unjoined host.
        Edit-RehearsalScenario { param($s) $s.apply_clock_seconds = 300; $s.heartbeat_at_seconds = 100 }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'rehearsal up: 1 session host\(s\), status Unavailable'
    }
    It '[S1] a heartbeat from before the apply began is stale: a host left from an earlier registration never passes' {
        # A heartbeat FIXED 100 s before the apply began (second -100 vs 0): never fresh, so the wait runs to its cap and fails by name.
        Edit-RehearsalScenario { param($s) $s.apply_clock_seconds = 300; $s.heartbeat_at_seconds = -100 }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'session-host-not-healthy: .*no heartbeat since the apply began'
        @(Get-RehearsalFakeCalls | Where-Object { $_.client -eq 'clock' }).Count | Should -Be 30
    }
    It '[S1] a status outside the accepted list (UpgradeFailed) is named' {
        Edit-RehearsalScenario { param($s) $s.session_host_statuses = @('UpgradeFailed') }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 2
        $r.output | Should -Match "session-host-not-healthy: .*status 'UpgradeFailed' is not one of: Available, Unavailable, NotJoinedToDomain"
    }
    It '[S1] a joined, fully healthy host (status Available, every check succeeded) also passes' {
        Edit-RehearsalScenario { param($s) $s.session_host_statuses = @('Available'); foreach ($c in $s.session_host_checks) { $c.healthCheckResult = 'HealthCheckSucceeded' } }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'healthy except the expected unjoined checks: none; status: Available'
    }
    It '[S1] no registered session host at all is its own named failure' {
        Edit-RehearsalScenario { param($s) $s.session_host_count = 0 }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'REFUSED: session-host-not-registered'
    }
    It 'a failed apply is named and leaves Stop able to run' {
        Edit-RehearsalScenario { param($s) $s.apply_exit = 1 }
        $r = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        $r.exit | Should -Be 2
        $r.output | Should -Match 'REFUSED: terraform-apply-failed'
    }
}

Describe 'Stop-Rehearsal (check 5, S2, review appendix)' {
    BeforeEach {
        $script:w = New-RehearsalWorld
        $script:up = Invoke-Rehearsal -Verb Start -Values $w.values -Typed @($w.valuesObject.subscription_id)
        if (Test-Path -LiteralPath (Join-Path $w.fake 'calls.jsonl')) { Remove-Item -LiteralPath (Join-Path $w.fake 'calls.jsonl') }
    }
    It 'destroys, verifies the group is gone and nothing carries the tag, names NetworkWatcherRG as Azure''s own, then deletes state AND .backup' {
        $up.exit | Should -Be 0 -Because $up.output
        $r = Invoke-Rehearsal -Verb Stop -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        @(Get-TerraformCalls | ForEach-Object { $_.args[0] }) | Should -Be @('init', 'destroy')
        $az = @(Get-RehearsalFakeCalls | Where-Object { $_.client -eq 'az' } | ForEach-Object { ($_.args -join ' ') })
        $az | Should -Contain 'group exists stamp-rehearsal-test'
        $az | Should -Contain 'resource list --tag stamp-rehearsal=stamp-rehearsal-test'
        $az | Should -Contain 'group exists NetworkWatcherRG'
        $az | Should -Contain 'network watcher list'
        # destroy happened BEFORE the verify reads
        $destroyIdx = [array]::IndexOf(@(Get-RehearsalFakeCalls | ForEach-Object { $_.args[0] }), 'destroy')
        $existsIdx = [array]::IndexOf(@(Get-RehearsalFakeCalls | ForEach-Object { ($_.args -join ' ') }), 'group exists stamp-rehearsal-test')
        $destroyIdx | Should -BeLessThan $existsIdx
        $r.output | Should -Match "verify: resource group 'stamp-rehearsal-test' exists: false"
        $r.output | Should -Match 'verify: resources tagged stamp-rehearsal=stamp-rehearsal-test : 0 \(poll 1\)'
        $r.output | Should -Match 'NetworkWatcherRG present with 1 NetworkWatcher_eastus : created by Azure automatically, not by the rehearsal; left in place'
        $r.output | Should -Match 'state files removed 3'
        Test-Path (Join-Path $w.state 'terraform.tfstate') | Should -BeFalse
        Test-Path (Join-Path $w.state 'terraform.tfstate.backup') | Should -BeFalse
        Test-Path (Join-Path $w.state 'rehearsal.tfvars.json') | Should -BeFalse
    }
    It 'refuses when the group still exists after destroy and keeps the state (and its .backup)' {
        Edit-RehearsalScenario { param($s) $s.destroy_leaves_group = $true }
        $r = Invoke-Rehearsal -Verb Stop -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'REFUSED: rehearsal-group-still-exists'
        Test-Path (Join-Path $w.state 'terraform.tfstate') | Should -BeTrue
        Test-Path (Join-Path $w.state 'terraform.tfstate.backup') | Should -BeTrue
    }
    It 'refuses when resources still carry the rehearsal tag, naming the count, and keeps the state' {
        Edit-RehearsalScenario { param($s) $s.leftovers = @(@{ id = '/subscriptions/x/resourceGroups/other/providers/Microsoft.Network/networkSecurityGroups/stamp-hp-nsg'; name = 'stamp-hp-nsg'; type = 'Microsoft.Network/networkSecurityGroups'; resourceGroup = 'other' }, @{ id = '/subscriptions/x/resourceGroups/other/providers/Microsoft.Compute/disks/d1'; name = 'd1'; type = 'Microsoft.Compute/disks'; resourceGroup = 'other' }) }
        $r = Invoke-Rehearsal -Verb Stop -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'REFUSED: rehearsal-leftovers: refused: 2 resource\(s\) still carry the rehearsal tag after 5 minutes'
        Test-Path (Join-Path $w.state 'terraform.tfstate') | Should -BeTrue
        # The listing is polled for the whole cap from data (5 minutes every 30 s): 11 listings, 10 sleeps, then the refusal.
        @(Get-RehearsalFakeCalls | Where-Object { $_.client -eq 'az' -and $_.args[0] -eq 'resource' }).Count | Should -Be 11
        $sleeps = @(Get-RehearsalFakeCalls | Where-Object { $_.client -eq 'clock' })
        ($sleeps | ForEach-Object { [int] $_.args[1] } | Measure-Object -Sum).Sum | Should -Be (5 * 60)
    }
    It 'passes when the eventually consistent listing clears within the cap, counting the polls, and still deletes the state' {
        Edit-RehearsalScenario { param($s) $s.leftovers = @(@{ id = '/subscriptions/x/resourceGroups/stamp-rehearsal-test/providers/Microsoft.Network/virtualNetworks/stamp-hp-vnet'; name = 'stamp-hp-vnet'; type = 'Microsoft.Network/virtualNetworks'; resourceGroup = 'stamp-rehearsal-test' }); $s.leftovers_clear_after_polls = 2 }
        $r = Invoke-Rehearsal -Verb Stop -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'verify: resources tagged stamp-rehearsal=stamp-rehearsal-test : 1 \(poll 1\)'
        $r.output | Should -Match 'verify: resources tagged stamp-rehearsal=stamp-rehearsal-test : 0 \(poll 3\)'
        $r.output | Should -Match 'rehearsal down: .*leftovers 0'
        @(Get-RehearsalFakeCalls | Where-Object { $_.client -eq 'az' -and $_.args[0] -eq 'resource' }).Count | Should -Be 3
        Test-Path (Join-Path $w.state 'terraform.tfstate') | Should -BeFalse
    }
    It 'says nothing about network watchers when Azure created none' {
        Edit-RehearsalScenario { param($s) $s.network_watcher_rg = $false }
        $r = Invoke-Rehearsal -Verb Stop -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Not -Match 'NetworkWatcherRG present'
        $r.output | Should -Match 'network watchers left in place 0'
    }
    It 'refuses a resource group without the rehearsal prefix before any call' {
        Set-RehearsalValues -World $w -Changes @{ resource_group_name = 'rg-production' }
        $r = Invoke-Rehearsal -Verb Stop -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'REFUSED: rehearsal-group-prefix'
        @(Get-RehearsalFakeCalls).Count | Should -Be 0
    }
    It 'refuses a state dir that is not 0700 before any call' -Skip:$IsWindows {
        [System.IO.File]::SetUnixFileMode($w.state, [System.IO.UnixFileMode] 'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute')
        $r = Invoke-Rehearsal -Verb Stop -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'REFUSED: state-dir-mode'
        @(Get-RehearsalFakeCalls).Count | Should -Be 0
    }
}

Describe 'fakes load only from the repo''s own tests/pester/fakes' {
    It 'a fake file elsewhere is refused' {
        $w = New-RehearsalWorld
        $stray = Join-Path $w.root 'RehearsalClients.ps1'
        Copy-Item -LiteralPath $env:STAMP_REHEARSAL_FAKES -Destination $stray
        $env:STAMP_REHEARSAL_FAKES = $stray
        $r = Invoke-Rehearsal -Verb Start -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'STAMP_REHEARSAL_FAKES must be a file under'
    }
}
