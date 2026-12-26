# J4 check 12: the read-back of stamped Conditional Access policies and the custom strength against the fake Graph.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Emergency = '12121212-1212-1212-1212-121212121212'
    $script:ReportOnly = (Get-StampData 'ca-templates').state.report_only
    $script:StrengthName = (Get-StampData 'auth-strength').display_name
    function Set-FakeCaWorld {
        param([string] $SecondState = 'enabledForReportingButNotEnforced', [string[]] $SecondExcludes = @('12121212-1212-1212-1212-121212121212'), [string[]] $Combinations = @((Get-StampData 'auth-strength').combinations))
        $em = $script:Emergency; $name = (Get-StampData 'breakglass').group_display_name; $sn = $script:StrengthName; $ro = $script:ReportOnly
        $secondState = $SecondState; $secondExcludes = @($SecondExcludes); $combos = @($Combinations)
        Edit-FakeState {
            param($s)
            $s.groups = @(@{ id = $em; displayName = $name; mailNickname = 'emergencyaccess'; securityEnabled = $true; members = @('a', 'b') })
            $s.ca_policies = @(
                @{ id = 'aaaaaaaa-0000-0000-0000-000000000001'; displayName = 'stamp: MFA for all users (custom strength)'; state = $ro; conditions = @{ users = @{ excludeGroups = @($em) } } },
                @{ id = 'aaaaaaaa-0000-0000-0000-000000000002'; displayName = 'stamp: Block legacy authentication'; state = $secondState; conditions = @{ users = @{ excludeGroups = $secondExcludes } } },
                @{ id = 'aaaaaaaa-0000-0000-0000-000000000003'; displayName = 'Someone else: not the stamp'; state = 'enabled'; conditions = @{ users = @{ excludeGroups = @() } } }
            )
            $s.auth_strengths = @(@{ id = 'bbbbbbbb-0000-0000-0000-000000000001'; displayName = $sn; allowedCombinations = $combos })
        }
    }
}

Describe 'stamp readback: Conditional Access and the strength (end-to-end on the fake Graph)' {
    BeforeEach { $script:w = New-TestWorld }
    It 'every stamped policy report-only with the emergency group excluded, and the strength equal to data: OK, exit 0' {
        Set-FakeCaWorld
        $r = Invoke-Stamp -Verb 'readback' -Values $w.values
        $r.exit | Should -Be 0
        $rb = Get-LatestReadback $w
        $rb.counts.ca_policies_report_only | Should -Be 2
        $rb.counts.ca_policies_not_report_only | Should -Be 0
        $rb.counts.ca_policies_without_emergency_exclusion | Should -Be 0
        @($rb.objects | Where-Object { $_.type -eq 'ca-policy' }).Count | Should -Be 2   # the foreign policy is not the stamp's
        @($rb.objects | Where-Object { $_.type -eq 'auth-strength' -and $_.state -eq 'OK' }).Count | Should -Be 1
    }
    It 'twin: a stamped policy that is enabled shows MISSING and the read-back refuses (exit 2)' {
        Set-FakeCaWorld -SecondState 'enabled'
        $r = Invoke-Stamp -Verb 'readback' -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'state enabled'
        $rb = Get-LatestReadback $w
        $rb.counts.ca_policies_not_report_only | Should -Be 1
        @($rb.objects | Where-Object { $_.id -eq 'aaaaaaaa-0000-0000-0000-000000000002' -and $_.state -eq 'MISSING' }).Count | Should -Be 1
    }
    It 'twin: a stamped policy without the emergency group shows MISSING and the read-back refuses' {
        Set-FakeCaWorld -SecondExcludes @('33333333-3333-3333-3333-333333333333')
        $r = Invoke-Stamp -Verb 'readback' -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'emergency exclusion ABSENT'
        (Get-LatestReadback $w).counts.ca_policies_without_emergency_exclusion | Should -Be 1
    }
    It 'the compliant-device rule leaves out phones and Macs while it only reports, and nothing once it is enforced: <what>' -ForEach @(
        @{ what = 'as in data'; platforms = @{ includePlatforms = @('all'); excludePlatforms = @('macOS', 'android', 'iOS') }; reporting = $true; enforced = $false },
        @{ what = 'no platform condition'; platforms = $null; reporting = $false; enforced = $true },
        @{ what = 'one platform missing'; platforms = @{ includePlatforms = @('all'); excludePlatforms = @('android', 'iOS') }; reporting = $false; enforced = $false }
    ) {
        $policy = @{ id = 'x'; displayName = "stamp: $((Get-StampData 'ca-templates').templates.'compliant-device'.display_name)"; state = $ReportOnly; conditions = @{ users = @{ excludeGroups = @($Emergency) }; platforms = $platforms } }
        Test-CaPolicyPlatforms -Policy $policy -Enforced $false | Should -Be $reporting
        Test-CaPolicyPlatforms -Policy $policy -Enforced $true | Should -Be $enforced
        Set-FakeCaWorld
        Edit-FakeState { param($s) $policy.id = 'aaaaaaaa-0000-0000-0000-000000000004'; $s.ca_policies = @($s.ca_policies) + @($policy) }
        $r = Invoke-Stamp -Verb 'readback' -Values $w.values
        $r.exit | Should -Be $(if ($reporting) { 0 } else { 2 }) -Because $r.output
        @((Get-LatestReadback $w).objects | Where-Object { $_.id -eq 'aaaaaaaa-0000-0000-0000-000000000004' })[0].state | Should -Be $(if ($reporting) { 'OK' } else { 'MISSING' })
    }
    It 'twin: a strength whose allowedCombinations differ from data shows MISSING and refuses' {
        Set-FakeCaWorld -Combinations @('password,microsoftAuthenticatorPush', 'password,sms')
        $r = Invoke-Stamp -Verb 'readback' -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'DIFFER from data'
    }
    It 'the expected combinations follow the deviceBasedPush value (off by default, on through the values file)' {
        @(Get-ExpectedStrengthCombinations).Count | Should -Be 6
        @(Get-ExpectedStrengthCombinations -AllowDeviceBasedPush $true) | Should -Contain 'deviceBasedPush'
        Set-FakeCaWorld -Combinations (@((Get-StampData 'auth-strength').combinations) + @('deviceBasedPush'))
        Set-TestValues -World $w -Changes @{ allow_device_based_push = $true }
        (Invoke-Stamp -Verb 'readback' -Values $w.values).exit | Should -Be 0
    }
}
