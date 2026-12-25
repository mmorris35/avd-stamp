# Job J5 checks 1 to 3 and 8, the parts a static read of modules/avd and data/avd.json can prove. The plan-level
# checks (preconditions, no public IP, NSG, Trusted Launch, sensitivity) are tests/avd.tftest.hcl.
# Decided at discovery so -Skip can read it: the Terraform step runs wherever terraform is on PATH (build host, CI).
$HasTerraform = [bool] (Get-Command terraform -ErrorAction SilentlyContinue)

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Module = Join-Path $RepoRoot 'modules' 'avd'
    function Get-TfCode { param([string[]] $Paths) return (($Paths | ForEach-Object { Get-Content -LiteralPath $_ }) | Where-Object { $_ -notmatch '^\s*#' }) -join "`n" }   # code lines only, comments dropped
    $script:Tf = Get-TfCode -Paths @(Get-ChildItem -LiteralPath $Module -Filter '*.tf' | ForEach-Object FullName)
    $script:Outputs = Get-TfCode -Paths @(Join-Path $Module 'outputs.tf')
    $script:Variables = Get-TfCode -Paths @(Join-Path $Module 'variables.tf')
    $script:Data = Get-Content (Join-Path $RepoRoot 'data' 'avd.json') -Raw | ConvertFrom-Json -AsHashtable
}

Describe 'outputs carry nothing secret (check 3)' {
    It 'no output references the registration token, the registration info resource, the password or any sensitive attribute' {
        $Outputs | Should -Not -Match 'registration_info|\.token|random_password|admin_password|\.result\b'
        $Outputs | Should -Not -Match 'sensitive\s*=\s*true'
    }
    It 'the desktop object id and the host pool id are outputs' {
        $Outputs | Should -Match '(?m)^output "desktop_object_id"'
        $Outputs | Should -Match '(?m)^output "host_pool_id"'
    }
}

Describe 'module shape (check 1)' {
    It 'creates no public IP and no NSG inbound allow rule' {
        $Tf | Should -Not -Match 'azurerm_public_ip|public_ip_address_id'
        $Tf | Should -Match '(?m)^\s*security_rule\s*=\s*local\.built\.network\.inbound_rules'
        @($Data.built.network.inbound_rules).Count | Should -Be 0
    }
    It 'the session host is Trusted Launch with no inbound ports, and its password comes from random_password [R2]' {
        $Tf | Should -Match '(?m)^\s*secure_boot_enabled\s*=\s*local\.built\.vm\.secure_boot'
        $Tf | Should -Match '(?m)^\s*vtpm_enabled\s*=\s*local\.built\.vm\.vtpm'
        $Data.built.vm.secure_boot | Should -BeTrue
        $Data.built.vm.vtpm | Should -BeTrue
        $Tf | Should -Match '(?m)^\s*admin_password\s*=\s*random_password\.admin\.result'
        ([regex]::Matches($Tf, 'random_password\.admin\.result')).Count | Should -Be 1   # exactly one consumer: the VM
    }
    It 'the host pool is Personal, Direct, Start VM on Connect, RDP properties from data' {
        $Tf | Should -Match '(?m)^\s*type\s*=\s*local\.built\.host_pool\.type'
        $Tf | Should -Match '(?m)^\s*personal_desktop_assignment_type\s*=\s*local\.built\.host_pool\.assignment_type'
        $Tf | Should -Match '(?m)^\s*start_vm_on_connect\s*=\s*local\.built\.host_pool\.start_vm_on_connect'
        $Data.built.host_pool.type | Should -Be 'Personal'
        $Data.built.host_pool.assignment_type | Should -Be 'Direct'
        $Data.built.host_pool.start_vm_on_connect | Should -BeTrue
        $Tf | Should -Match 'local\.avd\.rdp_properties\.values'
        $Tf | Should -Match 'local\.avd\.rdp_properties\.device_redirection'
        $Tf | Should -Not -Match 'enablerdsaadauth|redirectclipboard|drivestoredirect|redirectprinters'   # the strings live in data only
    }
    It 'the registration token travels only as a protected run-command parameter' {
        $Tf | Should -Match '(?s)protected_parameter\s*\{\s*name\s*=\s*"RegistrationToken"\s*value\s*=\s*try\(azurerm_virtual_desktop_host_pool_registration_info\.this\[0\]\.token, "none"\)'
        ([regex]::Matches($Tf, 'registration_info\.this\[0\]\.token')).Count | Should -Be 1
    }
    It 'Entra join and Intune enrolment sit behind entra_join, default true, extension details from data' {
        $Variables | Should -Match '(?s)variable "entra_join"\s*\{.*?type\s*=\s*bool.*?default\s*=\s*true'
        $Tf | Should -Match '(?m)^\s*count\s*=\s*var\.entra_join \? 1 : 0'
        $Tf | Should -Not -Match 'AADLoginForWindows|Microsoft\.Azure\.ActiveDirectory|0000000a-0000-0000-c000-000000000000'
        $Data.entra_join.type | Should -Be 'AADLoginForWindows'
    }
    It 'the registration script holds no URL and no token: both arrive as run-command parameters from data' {
        $script = Get-Content (Join-Path $Module 'scripts' 'Register-SessionHost.ps1') -Raw
        $script | Should -Not -Match 'https?://'
        $script | Should -Match 'REGISTRATIONTOKEN=\$RegistrationToken'
        $script | Should -Not -Match 'Write-(Output|Host|Verbose|Information)[^\n]*RegistrationToken'
        $Tf | Should -Match 'local\.avd\.agent\.agent_url'
        $Tf | Should -Match 'local\.avd\.agent\.bootloader_url'
        $Data.agent.agent_url | Should -Match '^https://go\.microsoft\.com/fwlink/\?linkid=\d+$'
    }
}

Describe 'finite values are data (check 2, rule 8)' {
    It 'region, size and image validations read data/avd.json and the .tf files hold no list literal' {
        $Tf | Should -Match 'jsondecode\(file\("\$\{path\.module\}/\.\./\.\./data/avd\.json"\)\)'
        $Variables | Should -Match 'contains\(local\.avd\.regions\.allowed,\s*var\.location\)'
        $Variables | Should -Match 'contains\(local\.avd\.vm_sizes\.allowed,\s*coalesce\(var\.vm_size, local\.built\.vm\.size\)\)'
        $Variables | Should -Match 'local\.avd\.images\.allowed'
        $Variables | Should -Not -Match '"eastus"|"westus|"brazilsouth"'
        ([regex]::Matches($Variables, 'Standard_[A-Za-z0-9_]+')).Count | Should -Be 0   # the default size is data too
    }
    It 'the size and the image that stand in data are checked too, not only what a caller names' -Skip:(-not $HasTerraform) {
        $work = Join-Path $TestDrive 'tf'
        foreach ($d in 'modules', 'data', 'tests') { New-Item -ItemType Directory -Force -Path (Join-Path $work $d) | Out-Null }
        Copy-Item (Join-Path $RepoRoot '*.tf') $work
        Copy-Item (Join-Path $RepoRoot '.terraform.lock.hcl') $work
        Copy-Item (Join-Path $RepoRoot 'modules' '*') (Join-Path $work 'modules') -Recurse
        Copy-Item (Join-Path $RepoRoot 'data' '*') (Join-Path $work 'data') -Recurse
        # The offline plan with nothing named by the caller, with its mocks, and none of the other runs.
        $all = Get-Content -LiteralPath (Join-Path $RepoRoot 'tests' 'avd.tftest.hcl') -Raw
        $all.Substring(0, $all.IndexOf('run "avd_entra_join_false')) | Set-Content -LiteralPath (Join-Path $work 'tests' 'avd.tftest.hcl')
        $env:CHECKPOINT_DISABLE = '1'
        $init = & terraform -chdir="$work" init -backend=false -lockfile=readonly -no-color 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $init
        $good = & terraform -chdir="$work" test -no-color 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $good
        foreach ($c in @(
                @{ was = '"size": "Standard_D4as_v5"'; bad = '"size": "Standard_B2s"'; says = "vm_size 'Standard_B2s' is not on the" }
                @{ was = '"image": { "publisher": "MicrosoftWindowsDesktop"'; bad = '"image": { "publisher": "SomebodyElse"'; says = "image 'SomebodyElse:" })) {
            $text = Get-Content -LiteralPath (Join-Path $RepoRoot 'data' 'avd.json') -Raw
            $text.Contains($c.was) | Should -BeTrue
            Set-Content -LiteralPath (Join-Path $work 'data' 'avd.json') -Value $text.Replace($c.was, $c.bad)
            $out = & terraform -chdir="$work" test -no-color 2>&1 | Out-String
            $LASTEXITCODE | Should -Not -Be 0
            $out -replace '\s+', ' ' | Should -Match ([regex]::Escape($c.says))
        }
    }
    It 'the data lists are non-empty, cited, and the module defaults are on them' {
        @($Data.regions.allowed).Count | Should -BeGreaterThan 10
        @($Data.vm_sizes.allowed) | Should -Contain $Data.built.vm.size
        @($Data.images.allowed | Where-Object { $_.publisher -eq $Data.built.vm.image.publisher -and $_.offer -eq $Data.built.vm.image.offer -and $_.sku -eq $Data.built.vm.image.sku }).Count | Should -Be 1
        foreach ($k in 'regions', 'vm_sizes', 'images', 'rdp_properties', 'agent', 'entra_join', 'desktop') { $Data[$k].source | Should -Match 'learn\.microsoft\.com|github\.com/Azure' }
        @($Data.regions.allowed) | Should -Contain 'eastus'
        @($Data.regions.allowed) | Should -Not -Contain 'brazilsouth'
        # Workstation B1: the three redirections that were in values are now entries of device_redirection, with every other
        # property of Learn's list; the string the module sends still holds all four, with the same values.
        @($Data.rdp_properties.values) | Should -Be @('enablerdsaadauth:i:1')
        $sent = @($Data.rdp_properties.values) + @($Data.rdp_properties.device_redirection | Where-Object { $_.send } | ForEach-Object { "$($_.name):$($_.type):$($_.value)" })
        foreach ($p in 'enablerdsaadauth:i:1', 'drivestoredirect:s:', 'redirectclipboard:i:0', 'redirectprinters:i:0') { $sent | Should -Contain $p }
    }
    It 'the rehearsal rules are data: prefix, tag key, session host pass rule, wait cap, network watcher names' {
        $r = $Data.rehearsal
        $r.resource_group_prefix | Should -Be 'stamp-rehearsal-'
        @($r.session_host_pass.accepted_statuses) | Should -Be @('Available', 'Unavailable', 'NotJoinedToDomain')
        @($r.session_host_pass.expected_failures) | Should -Be @('DomainJoinedCheck', 'DomainTrustCheck')
        @($r.session_host_pass.required_succeeded) | Should -Be @('SxSStackListenerCheck')
        $r.session_host_pass.succeeded_result | Should -Be 'HealthCheckSucceeded'
        $r.session_host_pass.source | Should -Match 'learn\.microsoft\.com/rest/api/desktopvirtualization/session-hosts'
        $r.default_location | Should -BeIn @($Data.regions.allowed)
        [int] $r.session_host_wait_minutes | Should -Be 15
        $r.network_watcher_resource_group | Should -Be 'NetworkWatcherRG'
        $lib = Get-Content (Join-Path $RepoRoot 'rehearsal' 'avd-only' 'lib' 'Rehearsal.ps1') -Raw
        $lib | Should -Not -Match "'stamp-rehearsal-'|'Available'|'NetworkWatcher_|DomainJoinedCheck|DomainTrustCheck|SxSStackListenerCheck|HealthCheckSucceeded|'eastus'"
    }
}

Describe 'agent MSIs are signature-checked before the token is used (review 3855cbfa W1)' {
    It 'the script checks Get-AuthenticodeSignature Valid and the signer organisation for both MSIs before any msiexec, and the module passes the organisation from data' {
        $script = Get-Content (Join-Path $Module 'scripts' 'Register-SessionHost.ps1') -Raw
        $script | Should -Match '\[Parameter\(Mandatory\)\]\[string\] \$SignerOrganization'
        $check = $script.IndexOf('Get-AuthenticodeSignature')
        $check | Should -BeGreaterThan 0
        $check | Should -BeLessThan $script.IndexOf('msiexec.exe')
        $script | Should -Match "foreach \(\`$msi in @\(\`$agentMsi, \`$bootloaderMsi\)\)"
        $script | Should -Match "\`$sig.Status -ne 'Valid'"
        $script | Should -Match '\$org -cne \$SignerOrganization'
        $script | Should -Not -Match 'Microsoft Corporation'
        $main = Get-Content (Join-Path $Module 'main.tf') -Raw
        $main | Should -Match '(?s)name\s*=\s*"SignerOrganization"\s*value\s*=\s*local\.avd\.agent\.signer_organization'
        $Data.agent.signer_organization | Should -Be 'Microsoft Corporation'
    }
}

Describe 'pins unchanged, random added once (check 8)' {
    It 'root and module pin azurerm 5.16.0, azapi 2.14.0 and random 3.9.1; the lock files agree for three platforms' {
        foreach ($f in (Join-Path $RepoRoot 'versions.tf'), (Join-Path $Module 'versions.tf'), (Join-Path $RepoRoot 'rehearsal' 'avd-only' 'versions.tf')) {
            $v = Get-Content $f -Raw
            $v | Should -Match '"= 5\.16\.0"'
            $v | Should -Match '"= 2\.14\.0"'
            $v | Should -Match '"= 3\.9\.1"'
            $v | Should -Match '~> 1\.15\.0'
        }
        foreach ($lock in (Join-Path $RepoRoot '.terraform.lock.hcl'), (Join-Path $Module '.terraform.lock.hcl'), (Join-Path $RepoRoot 'rehearsal' 'avd-only' '.terraform.lock.hcl')) {
            $l = Get-Content $lock -Raw
            $block = [regex]::Match($l, '(?s)provider "registry\.terraform\.io/hashicorp/random" \{.*?\}').Value
            $block | Should -Match 'version\s*=\s*"3\.9\.1"'
            ([regex]::Matches($block, '"h1:')).Count | Should -Be 3
        }
    }
}
