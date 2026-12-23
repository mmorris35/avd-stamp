# J4 checks 11 and 12: stamp breakglass against the fake Graph (end-to-end as a process, and in-process for the
# password-leak twin under -Verbose and Start-Transcript). No tenant call.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Rules = Get-StampData 'breakglass'
    $script:MemberA = '66666666-6666-6666-6666-666666666661'
    $script:MemberB = '66666666-6666-6666-6666-666666666662'
    function Add-FakeEmergencyGroup {
        # The Graph rows the operator would see: a group named as data says, with the given members as users.
        param([string[]] $Members, [string[]] $Methods = @('#microsoft.graph.passwordAuthenticationMethod'), [ValidateSet('permanent', 'activated', 'timebound', 'eligible-only', 'none')][string] $Ga = 'permanent')
        $name = [string] $Rules.group_display_name
        $memberIds = @($Members)
        $methodTypes = @($Methods)
        $gaId = [string] $Rules.global_administrator.role_definition_id
        $gaMode = $Ga
        Edit-FakeState {
            param($s)
            $kind = @{ permanent = @('Assigned', $null); activated = @('Activated', '2026-12-21T12:00:00Z'); timebound = @('Assigned', '2027-01-01T00:00:00Z') }
            # The seeded tenant (New-TestWorld) already gives two members permanent GA: this helper defines the whole emergency
            # world, so every role row except the operator's is replaced.
            $s.role_assignments = @($s.role_assignments | Where-Object { $_.principalId -eq $s.operator_object_id })
            $s.role_eligibility = @()
            if ($kind.ContainsKey($gaMode)) { $s.role_assignments = @($s.role_assignments) + @($memberIds | ForEach-Object { @{ principalId = $_; roleDefinitionId = $gaId; directoryScopeId = '/'; assignmentType = $kind[$gaMode][0]; endDateTime = $kind[$gaMode][1] } }) }
            if ($gaMode -eq 'eligible-only') { $s.role_eligibility = @($memberIds | ForEach-Object { @{ principalId = $_; roleDefinitionId = $gaId } }) }
            $s.groups = @(@{ id = '12121212-1212-1212-1212-121212121212'; displayName = $name; mailNickname = 'emergencyaccess'; securityEnabled = $true; members = $memberIds })
            $s.users = @($memberIds | ForEach-Object { @{ id = $_; displayName = 'Emergency Access x'; mailNickname = "ea-$_"; userPrincipalName = "ea-$_@example.onmicrosoft.com"; methods = $methodTypes } })
        }
    }
}

Describe 'stamp breakglass discovers and reports (end-to-end)' {
    BeforeEach { $script:w = New-TestWorld }
    It 'with the group and two members: exit 0, counts only in the read-back, nothing created' {
        Add-FakeEmergencyGroup -Members @($MemberA, $MemberB) -Methods @('#microsoft.graph.passwordAuthenticationMethod', '#microsoft.graph.hardwareOathAuthenticationMethod')
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 0
        $r.output | Should -Match 'members 2, minimum 2'
        $r.output | Should -Match 'MFA method registered: hardwareOath'
        $rb = Get-LatestReadback $w
        $rb.result | Should -Be 'ok'
        $rb.counts.breakglass_members | Should -Be 2
        $rb.counts.breakglass_accounts_created | Should -Be 0
        @($rb.objects | Where-Object { $_.type -eq 'breakglass-account' -and $_.state -eq 'mfa-registered' }).Count | Should -Be 2
        @((Read-FakeState).calls | Where-Object { $_ -like 'POST*' }).Count | Should -Be 0
        ($rb | ConvertTo-Json -Depth 8) | Should -Not -Match '@'
    }
    It 'with no group: refuses by name (exit 2) and creates nothing without -Create' {
        $script:w = New-TestWorld -Bare
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match "no group named '$($Rules.group_display_name)'"
        @((Read-FakeState).calls | Where-Object { $_ -like 'POST*' }).Count | Should -Be 0
    }
    It 'reports "MFA method registered: none" for an account with only a password' {
        Add-FakeEmergencyGroup -Members @($MemberA, $MemberB)
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 0
        @([regex]::Matches($r.output, 'MFA method registered: none')).Count | Should -Be 2
        @((Get-LatestReadback $w).objects | Where-Object { $_.state -eq 'mfa-none' }).Count | Should -Be 2
    }
    It 'twin (N2): without UserAuthenticationMethod.Read.All the method check prints NOT READ (scope) and exits non-zero' {
        Add-FakeEmergencyGroup -Members @($MemberA, $MemberB)
        Edit-FakeState { param($s) $s.signin_consent_denied = @('UserAuthenticationMethod.Read.All') }
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'method check: NOT READ \(scope UserAuthenticationMethod\.Read\.All\)'
        @((Get-LatestReadback $w).objects | Where-Object { $_.state -eq 'not-read' }).Count | Should -Be 2
    }
    It 'the delegated scopes in data name UserAuthenticationMethod.Read.All with its Learn page, and the product profile does not hold it' {
        @($Rules.delegated_scopes.method_read | ForEach-Object { $_.scope }) | Should -Be @('UserAuthenticationMethod.Read.All')
        $Rules.delegated_scopes.method_read[0].learn | Should -Match 'learn\.microsoft\.com/en-us/graph/api/authentication-list-methods'
        $perms = Get-StampData 'identity-permissions'
        @($perms.profiles.product.graph) | Should -Not -Contain 'UserAuthenticationMethod.Read.All'
        @($perms.graph_application_permissions | ForEach-Object { $_.name }) | Should -Not -Contain 'UserAuthenticationMethod.Read.All'
    }
}

Describe 'stamp breakglass -Create (end-to-end, the display on standard output through STAMP_FAKE_CONSOLE)' {
    BeforeEach { $script:w = New-TestWorld; $env:STAMP_FAKE_CONSOLE = '1' }
    AfterEach { Remove-Item Env:STAMP_FAKE_CONSOLE -ErrorAction SilentlyContinue }
    It 'twin: an existing group with 2 members creates nothing' {
        Add-FakeEmergencyGroup -Members @($MemberA, $MemberB)
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 0
        $r2 = Invoke-Stamp -Verb 'breakglass' -Values $w.values   # discovery again, still nothing
        $r2.exit | Should -Be 0
        $rc = Invoke-Stamp -Verb 'breakglass' -Values $w.values -ExtraArgs @('-Create')
        $rc.exit | Should -Be 0
        $rc.output | Should -Match 'nothing to create'
        @((Read-FakeState).users).Count | Should -Be 2
        @((Read-FakeState).calls | Where-Object { $_ -like 'POST*' }).Count | Should -Be 0
    }
    It 'twin: with 1 member, -Create adds exactly one account, shows its password once, and the read-back holds counts only' {
        Add-FakeEmergencyGroup -Members @($MemberA)
        $rc = Invoke-Stamp -Verb 'breakglass' -Values $w.values -ExtraArgs @('-Create')
        $rc.exit | Should -Be 0
        $out = $rc.output
        $s = Read-FakeState
        @($s.users).Count | Should -Be 2
        @($s.groups[0].members).Count | Should -Be 2
        @($s.calls | Where-Object { $_ -like 'POST users*' }).Count | Should -Be 1
        @($s.calls | Where-Object { $_ -like 'POST groups/*members*' }).Count | Should -Be 1
        @($s.calls | Where-Object { $_ -like 'POST groups *' }).Count | Should -Be 0   # the group existed
        $shown = @([regex]::Matches($out, 'break-glass account 1: sign-in \S+ password (\S+) \(shown once'))
        $shown.Count | Should -Be 1
        $password = $shown[0].Groups[1].Value
        $password.Length | Should -Be ([int] $Rules.password_length)
        @($s.users | Where-Object { $_.ContainsKey('password_length') } | ForEach-Object { $_.password_length }) | Should -Be @([int] $Rules.password_length)
        # Never on disk: not in the fake state, not in the read-back.
        (Get-Content (Get-FakeStatePath) -Raw) | Should -Not -Match ([regex]::Escape($password))
        $rbText = Get-Content (Join-Path $w.state 'readback' 'readback-latest.json') -Raw
        $rbText | Should -Not -Match ([regex]::Escape($password))
        $rbText | Should -Not -Match '@'
        $rb = $rbText | ConvertFrom-Json -AsHashtable
        $rb.counts.breakglass_accounts_created | Should -Be 1
        $rb.counts.breakglass_members | Should -Be 2
    }
    It 'with no group at all, -Create makes the group and two accounts' {
        $script:w = New-TestWorld -Bare
        $rc = Invoke-Stamp -Verb 'breakglass' -Values $w.values -ExtraArgs @('-Create')
        $rc.exit | Should -Be 0
        $out = $rc.output
        $s = Read-FakeState
        @($s.groups).Count | Should -Be 1
        @($s.groups[0].members).Count | Should -Be 2
        @([regex]::Matches($out, 'shown once')).Count | Should -Be 2
    }
}

Describe 'the password never reaches a log, the verbose stream or a transcript (in-process twin, N3)' {
    It 'runs -Create with -Verbose under Start-Transcript: the password is only in the injected display writer' {
        $w = New-TestWorld
        Add-FakeEmergencyGroup -Members @($MemberA)
        $c = New-FakeClients
        $c.signin.Request('stamp breakglass', @(Get-OperatorSignInScopes -Verb 'breakglass' -Create))   # J12: what stamp.ps1 declares before the verb runs
        $rb = New-Readback -Verb breakglass -RunId 'abcdef012345' -Clients fake
        $display = [System.IO.StringWriter]::new()
        $script:BreakGlassSecretWriter = $display
        $transcript = Join-Path $w.root 'transcript.txt'
        Start-StampLogCapture
        $streams = $null
        try {
            Start-Transcript -Path $transcript | Out-Null
            $streams = @(Invoke-BreakGlass -Operator $c.operator -Readback $rb -Create -Verbose 4>&1 5>&1 6>&1 | ForEach-Object { "$_" })
        } finally {
            Stop-Transcript | Out-Null
            $script:BreakGlassSecretWriter = $null
        }
        $shown = @([regex]::Matches($display.ToString(), 'password (\S+) \(shown once'))
        $shown.Count | Should -Be 1
        $password = $shown[0].Groups[1].Value
        $password.Length | Should -Be ([int] $Rules.password_length)
        $escaped = [regex]::Escape($password)
        (@(Get-StampLogLines) -join "`n") | Should -Not -Match $escaped
        ($streams -join "`n") | Should -Not -Match $escaped
        (Get-Content $transcript -Raw) | Should -Not -Match $escaped
        (Get-Content (Get-FakeStatePath) -Raw) | Should -Not -Match $escaped
        ($rb | ConvertTo-Json -Depth 8) | Should -Not -Match $escaped
        $rb.counts.breakglass_accounts_created | Should -Be 1
    }
    It 'the operator client exposes no delete or remove method (the stamp never deletes break-glass objects)' {
        $c = New-FakeClients
        @($c.operator.PSObject.Methods | Where-Object { $_.Name -match '(?i)delete|remove' }).Count | Should -Be 0
        @((New-StampClientsLiveForTest).operator.PSObject.Methods | Where-Object { $_.Name -match '(?i)delete|remove' }).Count | Should -Be 0
    }
    It 'without a display channel, -Create refuses before creating anything' {
        $w = New-TestWorld
        Add-FakeEmergencyGroup -Members @($MemberA)
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values   # no -Create: fine without a terminal
        $r.exit | Should -Be 2   # one member: short
        $saved = $env:STAMP_FAKE_CONSOLE
        Remove-Item Env:STAMP_FAKE_CONSOLE -ErrorAction SilentlyContinue
        try {
            $rc = Invoke-Stamp -Verb 'breakglass' -Values $w.values -ExtraArgs @('-Create')
            $out = $rc.output
            $code = $rc.exit
        } finally { if ($saved) { $env:STAMP_FAKE_CONSOLE = $saved } }
        if ($code -eq 0) {
            # A terminal was available to the child (a developer's shell): the display went there. Only the no-terminal
            # branch is asserted here; CI runners have none.
            Set-ItResult -Skipped -Because 'a terminal device is attached, so the display channel opened'
        } else {
            $code | Should -Be 2
            $out | Should -Match 'no terminal to show the one-time passwords'
            @((Read-FakeState).users).Count | Should -Be 1
        }
    }
}

Describe 'break-glass accounts hold a PERMANENT Global Administrator assignment (review B1, two rounds)' {
    BeforeEach { $script:w = New-TestWorld; $env:STAMP_FAKE_CONSOLE = '1' }   # -Create refuses without a display channel
    AfterEach { Remove-Item Env:STAMP_FAKE_CONSOLE -ErrorAction SilentlyContinue }
    It 'reads "Global Administrator: permanent" for each member and exits 0' {
        Add-FakeEmergencyGroup -Members @($MemberA, $MemberB) -Methods @('#microsoft.graph.softwareOathAuthenticationMethod')
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 0 -Because $r.output
        ([regex]::Matches($r.output, 'Global Administrator: permanent')).Count | Should -Be 2
    }
    It 'twin: an Activated (PIM) assignment is active-temporary and fails' {
        Add-FakeEmergencyGroup -Members @($MemberA, $MemberB) -Methods @('#microsoft.graph.softwareOathAuthenticationMethod') -Ga 'activated'
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 2
        ([regex]::Matches($r.output, 'Global Administrator: active-temporary')).Count | Should -Be 2
        $r.output | Should -Match 'hold no PERMANENT Global Administrator assignment'
    }
    It 'twin: Assigned with an endDateTime is active-temporary and fails' {
        Add-FakeEmergencyGroup -Members @($MemberA, $MemberB) -Methods @('#microsoft.graph.softwareOathAuthenticationMethod') -Ga 'timebound'
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'Global Administrator: active-temporary'
    }
    It 'twin: eligible-only and none fail' {
        Add-FakeEmergencyGroup -Members @($MemberA, $MemberB) -Methods @('#microsoft.graph.softwareOathAuthenticationMethod') -Ga 'eligible-only'
        (Invoke-Stamp -Verb 'breakglass' -Values $w.values).output | Should -Match 'Global Administrator: eligible-only'
        $w2 = New-TestWorld
        Add-FakeEmergencyGroup -Members @($MemberA, $MemberB) -Methods @('#microsoft.graph.softwareOathAuthenticationMethod') -Ga 'none'
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w2.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'Global Administrator: none'
    }
    It '-Create assigns each new account Global Administrator (Assigned, at /, no end date)' {
        Add-FakeEmergencyGroup -Members @($MemberA) -Methods @('#microsoft.graph.softwareOathAuthenticationMethod')
        $null = Invoke-Stamp -Verb 'breakglass' -Values $w.values -ExtraArgs @('-Create')
        @((Read-FakeState).calls | Where-Object { $_ -like 'POST roleManagement/directory/roleAssignments*' }).Count | Should -Be 1
        @((Read-FakeState).role_assignments | Where-Object { $_.principalId -ne '77777777-7777-7777-7777-777777777777' -and $_.assignmentType -eq 'Assigned' -and $null -eq $_.endDateTime }).Count | Should -Be 2
    }
    It 'N1: a failed role assignment stops naming the account and the portal fix; a re-run with -Create repairs it' {
        Add-FakeEmergencyGroup -Members @($MemberA) -Methods @('#microsoft.graph.softwareOathAuthenticationMethod')
        Edit-FakeState { param($s) $s.assign_role_throws = $true }
        $r1 = Invoke-Stamp -Verb 'breakglass' -Values $w.values -ExtraArgs @('-Create')
        $r1.exit | Should -Not -Be 0
        $r1.output | Should -Match 'Global Administrator could not be assigned to break-glass account [0-9a-f-]{36}'
        $r1.output | Should -Match 'Roles & admins'
        Edit-FakeState { param($s) $s.assign_role_throws = $false }
        $r2 = Invoke-Stamp -Verb 'breakglass' -Values $w.values -ExtraArgs @('-Create')
        $r2.exit | Should -Be 0 -Because $r2.output
        $r2.output | Should -Match 'permanent Global Administrator assigned \(repair\)'
        ([regex]::Matches($r2.output, 'Global Administrator: permanent')).Count | Should -Be 2
    }
    It 'NB12 twin: the role POST fails on account 1; the re-run repairs account 1 AND creates account 2 with permanent GA' {
        $script:w = New-TestWorld -Bare
        Edit-FakeState { param($s) $s.assign_role_throws = $true }
        $r1 = Invoke-Stamp -Verb 'breakglass' -Values $w.values -ExtraArgs @('-Create')
        $r1.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'ga-assign-failed'
        $s1 = Read-FakeState
        @($s1.groups).Count | Should -Be 1
        @($s1.groups[0].members).Count | Should -Be 1   # account 1 exists, without the role
        Edit-FakeState { param($s) $s.assign_role_throws = $false }
        $r2 = Invoke-Stamp -Verb 'breakglass' -Values $w.values -ExtraArgs @('-Create')
        $r2.exit | Should -Be 0 -Because $r2.output
        $r2.output | Should -Match 'permanent Global Administrator assigned \(repair\)'
        $s2 = Read-FakeState
        @($s2.groups[0].members).Count | Should -Be 2
        @($s2.role_assignments | Where-Object { $_.principalId -in @($s2.groups[0].members) -and $_.assignmentType -eq 'Assigned' -and $null -eq $_.endDateTime }).Count | Should -Be 2
        $rb = Get-LatestReadback $w
        $rb.counts.breakglass_accounts_created | Should -Be 1
        $rb.counts.breakglass_members | Should -Be 2
        @($rb.objects | Where-Object { $_.type -eq 'breakglass-role' -and $_.state -eq 'permanent' }).Count | Should -Be 2
    }
    It 'N2: an operator without an active GA or Privileged Role Administrator role is refused before anything is created' {
        Add-FakeEmergencyGroup -Members @($MemberA) -Methods @('#microsoft.graph.softwareOathAuthenticationMethod')
        Edit-FakeState { param($s) $s.role_assignments = @($s.role_assignments | Where-Object { $_.principalId -ne $s.operator_object_id }) }
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values -ExtraArgs @('-Create')
        $r.exit | Should -Be 2
        $r.output | Should -Match 'operator holds neither Global Administrator nor Privileged Role Administrator'
        @((Read-FakeState).calls | Where-Object { $_ -like 'POST*' }).Count | Should -Be 0
    }
    It 'twin: without RoleAssignmentSchedule.Read.Directory the role check prints NOT READ (scope) and exits non-zero' {
        Add-FakeEmergencyGroup -Members @($MemberA, $MemberB) -Methods @('#microsoft.graph.softwareOathAuthenticationMethod')
        Edit-FakeState { param($s) $s.signin_consent_denied = @('RoleAssignmentSchedule.Read.Directory') }
        $r = Invoke-Stamp -Verb 'breakglass' -Values $w.values
        $r.exit | Should -Be 2
        $r.output | Should -Match 'role check: NOT READ \(scope RoleAssignmentSchedule.Read.Directory\)'
    }
    It 'the GA role id, the permanent rule and the delegated scopes are data with Learn pages; the product profile holds none of them' {
        $Rules.global_administrator.role_definition_id | Should -Be '62e90394-69f5-4237-9190-012177145e10'
        $Rules.global_administrator.permanent_rule | Should -Match "assignmentType 'Assigned' and endDateTime null"
        @($Rules.delegated_scopes.create | ForEach-Object { $_.scope }) | Should -Contain 'RoleManagement.ReadWrite.Directory'
        @($Rules.delegated_scopes.role_read | ForEach-Object { $_.scope }) | Should -Contain 'RoleAssignmentSchedule.Read.Directory'
        $productProfile = (Get-StampData 'identity-permissions').graph_application_permissions | ForEach-Object { $_.name }
        foreach ($sc in 'RoleManagement.ReadWrite.Directory', 'RoleAssignmentSchedule.Read.Directory', 'RoleEligibilitySchedule.Read.Directory') { $productProfile | Should -Not -Contain $sc }
    }
}
