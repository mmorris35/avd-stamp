# J7 check 1: the plan-time preconditions, each a named refusal with a twin, end-to-end through stamp plan on the fakes.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Gates = Get-StampData 'gates'
}

Describe 'stamp plan gates (end-to-end, named refusals)' {
    BeforeEach { $script:w = New-TestWorld }
    It 'a tenant that passes every gate plans (exit 0) and the read-back counts 7 gates passed (J10b adds the state-group gate, J11 the fail-closed gate)' {
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        (Get-LatestReadback $w).counts.gates_passed | Should -Be 7
        $r.output | Should -Match 'tenant id and subscription id both equal'
    }
    It 'twin (J-carry, design 18.1 D1): a signed-in tenant that differs from the values file refuses naming both ids, before any plan' {
        Edit-FakeState { param($s) $s.account.tenantId = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'wrong-tenant'
        $r.output | Should -Match 'tenant DIFFERS'
        $r.output | Should -Match 'subscription equal'
        @((Read-FakeState).calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 0
    }
    It 'twin: a subscription in the right tenant but not the values file one refuses too' {
        Edit-FakeState { param($s) $s.account.id = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'subscription DIFFERS'
    }
    It 'twin: a values file without tenant_id refuses by name' {
        Set-TestValues -World $w -Changes @{ tenant_id = '' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'values-missing-key'
    }
    It 'twin: a missing licence plan refuses naming the plan (data names, no literal)' {
        Edit-FakeState { param($s) $s.subscribed_skus[0].servicePlans = @($s.subscribed_skus[0].servicePlans | Where-Object { $_.servicePlanName -ne 'INTUNE_A' }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'licence-missing'
        $r.output | Should -Match 'INTUNE_A \(Microsoft Intune Plan 1\)'
    }
    It 'twin: a suspended SKU does not count, even with the plans on it' {
        Edit-FakeState { param($s) $s.subscribed_skus[0].capabilityStatus = 'Suspended' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'licence-missing'
    }
    It 'twin (NB13): P1 only, with neither Entra ID P2 nor ID Governance, refuses by name' {
        Edit-FakeState { param($s) $s.subscribed_skus[0].servicePlans = @($s.subscribed_skus[0].servicePlans | Where-Object { $_.servicePlanName -notin @('AAD_PREMIUM_P2', 'Entra_Identity_Governance') }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'licence-p2-missing'
        $r.output | Should -Match 'PIM'
    }
    It 'ID Governance alone satisfies NB13 (no P2)' {
        Edit-FakeState { param($s) $s.subscribed_skus[0].servicePlans = @($s.subscribed_skus[0].servicePlans | Where-Object { $_.servicePlanName -ne 'AAD_PREMIUM_P2' }) }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
    }
    It 'twin: no SKU at all refuses by name' {
        Edit-FakeState { param($s) $s.subscribed_skus = @() }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'licence-none'
    }
    It 'twin: no emergency group refuses by name' {
        Edit-FakeState { param($s) $s.groups = @($s.groups | Where-Object { $_.displayName -ne 'Emergency Access' }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'emergency-group-missing'
    }
    It 'twin (J9, J8b review point 2): a values emergency_group_id that is not the id of the group found by name refuses naming both ids, before any plan' {
        Set-TestValues -World $w -Changes @{ emergency_group_id = '34343434-3434-3434-3434-343434343434' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'emergency-group-id-mismatch'
        $r.output | Should -Match '12121212-1212-1212-1212-121212121212'
        $r.output | Should -Match '34343434-3434-3434-3434-343434343434'
        @((Read-FakeState).calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 0
    }
    It 'twin (J9): a values file without emergency_group_id refuses by name' {
        Set-TestValues -World $w -Changes @{ emergency_group_id = '' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'values-missing-key'
        $r.output | Should -Match "'emergency_group_id'"
    }
    It 'a values emergency_group_id equal to the group found by name passes (the id is named in the log)' {
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'id 12121212-1212-1212-1212-121212121212 equals the values file'
    }
    It 'twin: an emergency group with one member (below the data minimum) refuses naming the counts' {
        Edit-FakeState { param($s) foreach ($g in $s.groups) { if ($g.displayName -eq 'Emergency Access') { $g.members = @($g.members[0]) } } }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'emergency-group-short'
        $r.output | Should -Match 'has 1 member\(s\), minimum 2'
    }
    It 'twin: the operator outside the stamp-admin group refuses by name' {
        Edit-FakeState { param($s) foreach ($g in $s.groups) { if ($g.id -eq '22222222-2222-2222-2222-222222222222') { $g.members = @() } } }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'operator-not-stamp-admin'
    }
    It 'twin: a stamp-admin group id that does not exist refuses by name (a 404 is not an empty group)' {
        Set-TestValues -World $w -Changes @{ stamp_admin_group_id = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'stamp-admin-group-missing'
    }
    It 'twin: an existing policy carrying a stamp display name, with nothing stamped, refuses naming it' {
        $name = "stamp: $((Get-StampData 'ca-templates').templates['mfa-all-users'].display_name)"
        Edit-FakeState { param($s) $s.ca_policies = @(@{ id = 'ffffffff-0000-0000-0000-000000000001'; displayName = $name; state = 'enabled'; conditions = @{ users = @{ excludeGroups = @() } } }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'name-conflict'
        $r.output | Should -Match "conditional-access-policy 'stamp: "
    }
    It 'an existing Intune policy with a stamp name is a conflict too' {
        $name = "stamp: $((Get-StampData 'intune').compliance.display_name)"
        Edit-FakeState { param($s) $s.compliance_policies = @(@{ id = 'ffffffff-0000-0000-0000-000000000002'; displayName = $name; assignments = @() }) }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'intune-compliance'
    }
    It 'after apply, a re-plan sees the stamp''s own objects and does not call them conflicts' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'check skipped'
    }
    It 'apply and undo run the account guard before the typed confirmation' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.account.tenantId = '99999999-9999-9999-9999-999999999999' }
        $r = Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'wrong-tenant'
    }
}

Describe 'gate data (unit)' {
    It 'every required service plan and any-of plan in data names a Learn page and a service plan id' {
        $lic = $Gates.licences
        $lic.learn | Should -Match 'learn.microsoft.com'
        foreach ($k in $lic.required_service_plans.Keys) { $lic.required_service_plans[$k].service_plan_id | Should -Match '^[0-9a-f-]{36}$' }
        foreach ($k in $lic.any_of_service_plans.plans.Keys) { $lic.any_of_service_plans.plans[$k].service_plan_id | Should -Match '^[0-9a-f-]{36}$' }
        $lic.any_of_service_plans.learn | Should -Match 'licensing-fundamentals'
        @($lic.any_of_service_plans.plans.Keys) | Should -Contain 'AAD_PREMIUM_P2'
    }
    It 'the stamp names the gate compares come from the same data the modules render' {
        $names = @(Get-StampDisplayNames)
        $names.Count | Should -BeGreaterThan 4
        @($names | Where-Object { $_.kind -eq 'authentication-strength' }).Count | Should -Be 1
    }
}

Describe 'J11 check 4: fail-closed gates while anything is unbuilt (end-to-end on the fakes, named refusals)' {
    # The fake world: personal-research by default, the Workload ID Premium SKU seeded, no fence until bootstrap makes one.
    BeforeAll { $script:FailClosed = (Get-StampData 'gates').fail_closed }
    BeforeEach { $script:w = New-TestWorld }
    It 'the rule is data: relaxed_profile is personal-research and the TPM signer is on the known-unbuilt list today' {
        $FailClosed.relaxed_profile | Should -BeExactly 'personal-research'
        @((Get-StampData 'live-seam').known_unbuilt | Where-Object { $_.path -eq 'signers/tpm.ps1' }).Count | Should -Be 1
        @(Get-AllowedSignerNames -ProfileName 'customer-enclave') | Should -Be @('tpm')
    }
    It 'personal-research passes with the gaps printed as EXCEPTIONS (fence missing) and recorded in the read-back' {
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        @($rb.exceptions) | Should -Contain 'fence-missing'
        @($rb.exceptions) | Should -Not -Contain 'signer-unbuilt'
        $r.output | Should -Match 'EXCEPTIONS \(1\): fence-missing'
        $r.output | Should -Match 'relaxed profile'
    }
    It 'twin (a): customer-enclave, whose only allowed signer (tpm) is listed unbuilt, refuses by name (fail-closed) naming signer-unbuilt' {
        Set-TestValues $w @{ profile = 'customer-enclave' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        $rb = Get-LatestReadback $w
        $rb.refusal | Should -Be 'fail-closed'
        @($rb.exceptions) | Should -Contain 'signer-unbuilt'
        $r.output | Should -Match 'signer-unbuilt'
        @((Read-FakeState).calls | Where-Object { $_ -like 'plan:*' }).Count | Should -Be 0 -Because 'the refusal comes before any terraform plan'
    }
    It 'twin (b): with the fence report-only (as bootstrap creates it) customer-enclave refuses naming fence-report-only; once the policy reads enabled that gap is gone' {
        (Invoke-Stamp -Verb bootstrap -Values $w.values).exit | Should -Be 0
        Set-TestValues $w @{ profile = 'customer-enclave' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        $rb = Get-LatestReadback $w
        $rb.refusal | Should -Be 'fail-closed'
        @($rb.exceptions) | Should -Contain 'fence-report-only'
        $rb.counts.fence_status_on | Should -Be 0
        $fenceName = (Get-StampData 'identity-fence').policy_display_name
        Edit-FakeState { param($s) foreach ($p in $s.ca_policies) { if ($p.displayName -eq $fenceName) { $p.state = 'enabled' } } }
        $r2 = Invoke-Stamp -Verb plan -Values $w.values
        $r2.exit | Should -Be 2 -Because 'the signer is still unbuilt'
        $rb2 = Get-LatestReadback $w
        @($rb2.exceptions) | Should -Not -Contain 'fence-report-only'
        @($rb2.exceptions) | Should -Be @('signer-unbuilt')
        $rb2.counts.fence_status_on | Should -Be 1
    }
    It 'twin (b, B1): no fence and no Workload ID Premium licence: customer-enclave refuses naming the licence exception (no typed exception exists: deferred by name)' {
        $wid = (Get-StampData 'fleet-identity').workload_identity_licence
        Edit-FakeState { param($s) $s.subscribed_skus = @($s.subscribed_skus | Where-Object { $_.skuPartNumber -notin @($wid.sku_part_numbers) }) }
        Set-TestValues $w @{ profile = 'customer-enclave' }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        $rb = Get-LatestReadback $w
        $rb.refusal | Should -Be 'fail-closed'
        @($rb.exceptions) | Should -Contain (Get-StampData 'identity-fence').licence.exception
        @((Get-StampData 'live-seam').deferred | Where-Object { $_.name -eq 'fence-typed-exception' }).Count | Should -Be 1 -Because 'the typed phrase is deferred by name, so the gate stays closed'
    }
    It 'twin (b, N1): a fence that targets another service principal refuses by name for EVERY profile (fence-target-differs), never corrected' {
        (Invoke-Stamp -Verb bootstrap -Values $w.values).exit | Should -Be 0
        $fenceName = (Get-StampData 'identity-fence').policy_display_name
        Edit-FakeState { param($s) foreach ($p in $s.ca_policies) { if ($p.displayName -eq $fenceName) { $p.conditions.clientApplications.includeServicePrincipals = @('0f0f0f0f-0000-4000-8000-00000000000f') } } }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fence-target-differs'
        $r.output | Should -Match 'never corrected'
    }
    It 'twin (b, N1): a named location whose ranges differ from allowed_ip_ranges refuses by name (fence-ranges-differ)' {
        (Invoke-Stamp -Verb bootstrap -Values $w.values).exit | Should -Be 0
        Set-TestValues $w @{ allowed_ip_ranges = @('198.51.100.0/24') }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fence-ranges-differ'
    }
    It 'twin (b, N2): a failed fence read (403 on the named locations) refuses by name (fence-unreadable), never read as no fence, for the relaxed profile too' {
        Edit-FakeState { param($s) $s.list_named_locations_throws = $true }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fence-unreadable'
        $r.output | Should -Match 'never taken as'
    }
    It 'twin (c, B2): an extra certificate credential on the app refuses customer-enclave by name (identity-extra-credential); personal-research proceeds with the exception' {
        Edit-FakeState { param($s) foreach ($a in $s.apps) { $a.keyCredentials = @($a.keyCredentials) + @([ordered]@{ customKeyIdentifier = '52ED9B5038A47B9E2E2190715CC238359D4F8F73'; keyId = [guid]::NewGuid().ToString(); type = 'AsymmetricX509Cert'; usage = 'Verify'; displayName = 'leftover software certificate'; key = $null }) } }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        $rb = Get-LatestReadback $w
        @($rb.exceptions) | Should -Contain 'identity-extra-credential'
        $rb.counts.identity_extra_credentials | Should -Be 1
        Set-TestValues $w @{ profile = 'customer-enclave' }
        $r2 = Invoke-Stamp -Verb plan -Values $w.values
        $r2.exit | Should -Be 2
        $rb2 = Get-LatestReadback $w
        $rb2.refusal | Should -Be 'fail-closed'
        @($rb2.exceptions) | Should -Contain 'identity-extra-credential'
    }
    It 'twin (c, B2): <name> is an extra credential: personal-research records it, customer-enclave is refused naming it' -ForEach @(
        @{ name = 'a certificate with no readable identifier'; edit = { param($s) $s.apps[0].keyCredentials = @($s.apps[0].keyCredentials) + @([ordered]@{ customKeyIdentifier = $null; type = 'AsymmetricX509Cert'; usage = 'Verify' }) } },
        @{ name = 'a client secret on the app'; edit = { param($s) $s.apps[0].passwordCredentials = @([ordered]@{ keyId = 'x' }) } },
        @{ name = 'a federated credential on the app'; edit = { param($s) $s.federated_credentials = @([ordered]@{ app = $s.apps[0].id; id = 'f'; name = 'x' }) } },
        @{ name = 'a certificate on the service principal'; edit = { param($s) $s.sps[0]['keyCredentials'] = @([ordered]@{ type = 'AsymmetricX509Cert' }) } },
        @{ name = 'a secret on the service principal'; edit = { param($s) $s.sps[0]['passwordCredentials'] = @([ordered]@{ keyId = 'x' }) } }
    ) {
        Edit-FakeState $edit
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        @((Get-LatestReadback $w).exceptions) | Should -Contain 'identity-extra-credential'
        (Get-LatestReadback $w).counts.identity_extra_credentials | Should -Be 1
        Set-TestValues $w @{ profile = 'customer-enclave' }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 2
        @((Get-LatestReadback $w).exceptions) | Should -Contain 'identity-extra-credential'
    }
    It 'twin: a values file without allowed_ip_ranges: the relaxed profile proceeds with fence-ranges-empty as an exception; customer-enclave refuses' {
        Set-TestValues $w @{ allowed_ip_ranges = @() }
        $r = Invoke-Stamp -Verb plan -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        @((Get-LatestReadback $w).exceptions) | Should -Contain 'fence-ranges-empty'
        Set-TestValues $w @{ profile = 'customer-enclave' }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'fail-closed'
    }
    It 'lib/gates/Gates.ps1 names no profile literal and does not read the signer list itself (the rule is data; signers/Signer.ps1 is the one reader)' {
        $src = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'gates' 'Gates.ps1') -Raw
        foreach ($p in @((Get-StampData 'profiles').profiles.Keys)) { $src | Should -Not -Match ([regex]::Escape("'$p'")) }
        $src | Should -Match 'Get-AllowedSignerNames'
    }
}
