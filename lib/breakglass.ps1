# Break-glass discovery and creation (design v1k section 3.1, NEXT-BATCH NB5, J4 checks 11 and 12). Everything here
# runs under the OPERATOR's delegated sign-in ($Clients.operator), never the stamp identity. The emergency group and
# its accounts live OUTSIDE Terraform state; nothing here deletes anything, and undo never touches them.
#
# What this file reads, and who can edit it (rule 7):
#   data/breakglass.json          reviewed pull request only
#   the operator's token scopes   the operator's own sign-in (Graph)
#   Graph groups, members, users, authentication methods, role assignment schedule instances, role eligibility
#                                 schedules   the tenant, read through the operator's delegated token
Set-StrictMode -Version Latest

# The one-time password display. Tests inject a writer; a live run opens the terminal device directly, because a
# PowerShell transcript records everything the host prints (Write-Host included; measured 2026-12-21) but not a write
# to the device. Nothing else ever receives the password: not the log, not the information or verbose streams, not
# the read-back, not the fake.
$script:BreakGlassSecretWriter = $null

function Get-BreakGlassRules { return (Get-StampData 'breakglass') }

function Open-OneTimeSecretWriter {
    if ($null -ne $script:BreakGlassSecretWriter) { return $script:BreakGlassSecretWriter }
    $device = if ($IsWindows) { 'CONOUT$' } else { '/dev/tty' }
    try {
        $stream = [System.IO.FileStream]::new($device, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write)
        $writer = [System.IO.StreamWriter]::new($stream)
        $writer.AutoFlush = $true
        return $writer
    } catch {
        throw (New-Refusal 'no-console' "refused: no terminal to show the one-time passwords on ($device): $($_.Exception.Message). Nothing was created.")
    }
}

function New-BreakGlassPassword {
    # Cryptographically random, at least one of each class. Returned to the caller only; never logged.
    param([Parameter(Mandatory)][int] $Length)
    if ($Length -lt 16) { throw (New-Refusal 'password-length' "refused: data/breakglass.json password_length $Length is below 16") }
    $classes = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!#$%&*+-=?^_~')
    $all = -join $classes
    $bytes = [byte[]]::new($Length * 2)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    $chars = [char[]]::new($Length)
    for ($i = 0; $i -lt $Length; $i++) {
        $pool = if ($i -lt $classes.Count) { $classes[$i] } else { $all }
        $chars[$i] = $pool[[int] (([uint16] $bytes[2 * $i] + 256 * [uint16] $bytes[2 * $i + 1]) % $pool.Length)]
    }
    # Shuffle so the class-guaranteed characters are not always first.
    for ($i = $Length - 1; $i -gt 0; $i--) {
        $j = [int] ([System.Security.Cryptography.RandomNumberGenerator]::GetInt32($i + 1))
        $t = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $t
    }
    return -join $chars
}

function Get-MissingDelegatedScopes {
    # Callers wrap the result in @().
    param([Parameter(Mandatory)] $Operator, [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Required)
    $have = @($Operator.GetScopes())
    return @($Required | Where-Object { $_ -notin $have })
}

function Find-BreakGlassGroup {
    # Exactly one group may carry the data display name; two is a refusal, none is $null.
    param([Parameter(Mandatory)] $Operator, [Parameter(Mandatory)] $Rules)
    $groups = @($Operator.FindGroupByDisplayName([string] $Rules.group_display_name))
    if ($groups.Count -gt 1) { throw (New-Refusal 'group-ambiguous' "refused: $($groups.Count) groups are named '$($Rules.group_display_name)'; the break-glass group must be unique") }
    if ($groups.Count -eq 1) { return $groups[0] }
    return $null
}

function Get-BreakGlassGaState {
    # permanent | active-temporary | eligible-only | none, from roleAssignmentScheduleInstances (direct and PIM alike:
    # assignmentType Assigned or Activated, endDateTime) and roleEligibilitySchedules. Learn pages in data.
    param([Parameter(Mandatory)] $Operator, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $PrincipalId)
    $ga = [string] $Rules.global_administrator.role_definition_id
    $scope = [string] $Rules.global_administrator.directory_scope_id
    $instances = @($Operator.ListRoleAssignmentScheduleInstances($PrincipalId) | Where-Object { [string] $_.roleDefinitionId -eq $ga -and [string] $_.directoryScopeId -eq $scope })
    if (@($instances | Where-Object { [string] $_.assignmentType -ceq 'Assigned' -and [string]::IsNullOrEmpty([string] $_.endDateTime) }).Count -gt 0) { return 'permanent' }
    if ($instances.Count -gt 0) { return 'active-temporary' }
    if (@($Operator.ListRoleEligibility($PrincipalId) | Where-Object { [string] $_.roleDefinitionId -eq $ga }).Count -gt 0) { return 'eligible-only' }
    return 'none'
}

function Set-BreakGlassPermanentGa {
    # POST /roleManagement/directory/roleAssignments (a direct assignment has no end date: permanent). A failure stops the
    # run naming the account and the portal fix; the account is never deleted (review N1).
    param([Parameter(Mandatory)] $Operator, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $PrincipalId)
    try { $null = $Operator.AssignDirectoryRole($PrincipalId, [string] $Rules.global_administrator.role_definition_id, [string] $Rules.global_administrator.directory_scope_id) }
    catch { throw (New-Refusal 'ga-assign-failed' "refused: Global Administrator could not be assigned to break-glass account $PrincipalId ($($_.Exception.Message)). The account exists; re-run stamp breakglass -Create to repair, or $($Rules.portal_fix)") }
}

function Invoke-BreakGlass {
    # Discover (always), create what is missing (-Create), then the per-account MFA method read-back.
    param([Parameter(Mandatory)] $Operator, [Parameter(Mandatory)] $Readback, [switch] $Create)
    $rules = Get-BreakGlassRules
    $minimum = [int] $rules.minimum_members

    $missing = @(Get-MissingDelegatedScopes -Operator $Operator -Required @($rules.delegated_scopes.discover | ForEach-Object { $_.scope }))
    if ($missing.Count -gt 0) { throw (New-Refusal 'scope-missing' "refused: the operator token lacks delegated scope(s) $($missing -join ', ') (data/breakglass.json delegated_scopes.discover)") }

    $group = Find-BreakGlassGroup -Operator $Operator -Rules $rules
    $members = @(if ($group) { $Operator.ListGroupMembers([string] $group.id) })   # an empty result from an if-expression is $null without @()
    Write-StampLog "break-glass group '$($rules.group_display_name)': $(if ($group) { 'found' } else { 'missing' }); members $($members.Count), minimum $minimum"

    $created = 0
    if ($Create) {
        # Every -Create path (create and the N1 repair) reads and may write role assignments, so both scope sets are
        # checked before any of it.
        $missing = @(Get-MissingDelegatedScopes -Operator $Operator -Required @(@($rules.delegated_scopes.create) + @($rules.delegated_scopes.role_read) | ForEach-Object { $_.scope }))
        if ($missing.Count -gt 0) { throw (New-Refusal 'scope-missing' "refused: -Create needs delegated scope(s) $($missing -join ', ') (data/breakglass.json delegated_scopes.create and role_read)") }
        # Review N1 and NB12: repair an existing member that lacks a PERMANENT Global Administrator assignment (a half-done
        # earlier -Create whose role POST failed) in BOTH branches, BEFORE anything is created, so a re-run that still has
        # accounts to add repairs account 1 and then creates account 2.
        foreach ($m in $members) {
            if ((Get-BreakGlassGaState -Operator $Operator -Rules $rules -PrincipalId ([string] $m.id)) -ne 'permanent') {
                Set-BreakGlassPermanentGa -Operator $Operator -Rules $rules -PrincipalId ([string] $m.id)
                Write-StampLog "break-glass account $($m.id): permanent Global Administrator assigned (repair)"
            }
        }
        $need = $minimum - $members.Count
        if ($group -and $need -le 0) {
            Write-StampLog 'break-glass: nothing to create (the group exists with enough members)'
        } else {
            # Review N2: the operator must ACTIVELY hold a role that may assign Global Administrator, or the role POST would
            # fail after the account and its password already exist. Checked before anything is written.
            $mine = @($Operator.ListRoleAssignmentScheduleInstances([string] $Operator.GetMyObjectId()))
            $allowed = @($rules.operator_may_assign.role_definition_ids.Keys)
            if (@($mine | Where-Object { [string] $_.roleDefinitionId -in $allowed -and [string] $_.directoryScopeId -eq '/' }).Count -eq 0) {
                throw (New-Refusal 'operator-cannot-assign-ga' "refused: the operator holds neither Global Administrator nor Privileged Role Administrator (active), so Global Administrator could not be assigned. Nothing was created.")
            }
            # The display channel is opened BEFORE anything is created: a password that cannot be shown must not exist.
            $writer = Open-OneTimeSecretWriter
            $domain = [string] $Operator.GetDefaultDomain()
            if (-not $group) {
                $group = $Operator.CreateGroup(@{ displayName = [string] $rules.group_display_name; mailEnabled = $false; mailNickname = [string] $rules.group_mail_nickname; securityEnabled = $true; description = 'Emergency access accounts. Excluded from every Conditional Access policy. Outside the stamp state.' })
                Write-StampLog "break-glass group created: $($group.id)"
                $Readback.objects += , ([ordered]@{ id = [string] $group.id; type = 'breakglass-group'; state = 'created' })
            }
            for ($i = 0; $i -lt [math]::Max($need, 0); $i++) {
                $suffix = [guid]::NewGuid().ToString('N').Substring(0, 6)
                $nick = "$($rules.account_mail_nickname_prefix)$suffix"
                $password = New-BreakGlassPassword -Length ([int] $rules.password_length)
                $user = $Operator.CreateUser(@{
                        accountEnabled    = $true
                        displayName       = "$($rules.account_display_name_prefix)$suffix"
                        mailNickname      = $nick
                        userPrincipalName = "$nick@$domain"
                        passwordProfile   = @{ forceChangePasswordNextSignIn = $false; password = $password }
                        passwordPolicies  = 'DisablePasswordExpiration'
                    })
                $Operator.AddGroupMember([string] $group.id, [string] $user.id)
                # The ONE display: sign-in name and password, on the terminal device only.
                $writer.WriteLine("break-glass account $($i + 1): sign-in $nick@$domain password $password (shown once; store it in the safe now)")
                $password = $null
                # Review B1 (PR #11): an emergency account must hold an ACTIVE, permanent Global Administrator assignment,
                # or it cannot undo a Conditional Access lockout. POST /roleManagement/directory/roleAssignments under
                # the operator's delegated RoleManagement.ReadWrite.Directory (data/breakglass.json global_administrator).
                Set-BreakGlassPermanentGa -Operator $Operator -Rules $rules -PrincipalId ([string] $user.id)
                $created++
                Write-StampLog "break-glass account created, added to the group and assigned Global Administrator: $($user.id)"
            }
            $members = @($Operator.ListGroupMembers([string] $group.id))
            Write-StampLog "break-glass: created $created account(s); members now $($members.Count)"
        }
    }

    $Readback.counts.breakglass_members = $members.Count
    $Readback.counts.breakglass_accounts_created = $created
    if ($group) {
        $Readback.objects += , ([ordered]@{ id = [string] $group.id; type = 'breakglass-group'; state = $(if ($members.Count -ge $minimum) { 'OK' } else { 'MISSING' }) })
    }

    # Check 12: "MFA method registered: <type> / none" per account, never a secret, under the delegated method-read scope.
    $methodScopes = @($rules.delegated_scopes.method_read | ForEach-Object { $_.scope })
    $missing = @(Get-MissingDelegatedScopes -Operator $Operator -Required $methodScopes)
    if ($missing.Count -gt 0) {
        Write-StampLog "method check: NOT READ (scope $($missing -join ', '))"
        foreach ($m in $members) { $Readback.objects += , ([ordered]@{ id = [string] $m.id; type = 'breakglass-account'; state = 'not-read' }) }
        throw (New-Refusal 'method-not-read' "method check: NOT READ (scope $($missing -join ', ')): the operator token lacks the delegated scope named in data/breakglass.json")
    }
    $mfaTypes = $rules.method_types.mfa
    foreach ($m in $members) {
        $methods = @($Operator.ListUserAuthenticationMethods([string] $m.id))
        $registered = @($methods | ForEach-Object { [string] $_.'@odata.type' } | Where-Object { $mfaTypes.ContainsKey($_) } | ForEach-Object { [string] $mfaTypes[$_] })
        $shown = if ($registered.Count -gt 0) { $registered[0] } else { 'none' }
        Write-StampLog "break-glass account $($m.id): MFA method registered: $shown"
        $Readback.objects += , ([ordered]@{ id = [string] $m.id; type = 'breakglass-account'; state = $(if ($registered.Count -gt 0) { 'mfa-registered' } else { 'mfa-none' }); method = $shown })
    }
    # Review B1 (PR #11, two rounds): every member must hold a PERMANENT Global Administrator assignment (data
    # global_administrator.permanent_rule). An activation or a time-bound assignment lapses; eligible-only needs PIM
    # activation, which needs MFA and passes through Conditional Access.
    $roleScopes = @($rules.delegated_scopes.role_read | ForEach-Object { $_.scope })
    $missing = @(Get-MissingDelegatedScopes -Operator $Operator -Required $roleScopes)
    if ($missing.Count -gt 0) {
        Write-StampLog "role check: NOT READ (scope $($missing -join ', '))"
        throw (New-Refusal 'role-not-read' "role check: NOT READ (scope $($missing -join ', ')): the operator token lacks the delegated scope named in data/breakglass.json")
    }
    $withoutPermanent = 0
    foreach ($m in $members) {
        $gaState = Get-BreakGlassGaState -Operator $Operator -Rules $rules -PrincipalId ([string] $m.id)
        if ($gaState -ne 'permanent') { $withoutPermanent++ }
        Write-StampLog "break-glass account $($m.id): Global Administrator: $gaState"
        $Readback.objects += , ([ordered]@{ id = [string] $m.id; type = 'breakglass-role'; state = $gaState })
    }
    if (-not $group) { throw (New-Refusal 'breakglass-missing' "refused: no group named '$($rules.group_display_name)' exists; run stamp breakglass -Create under the operator's sign-in") }
    if ($withoutPermanent -gt 0) { throw (New-Refusal 'breakglass-no-permanent-ga' "refused: $withoutPermanent break-glass account(s) hold no PERMANENT Global Administrator assignment (assigned, at '/', no end date; an activation, a time-bound assignment or eligible-only does not count). Fix: stamp breakglass -Create (repairs it), or $($rules.portal_fix)") }
    if ($members.Count -lt $minimum) { throw (New-Refusal 'breakglass-short' "refused: the break-glass group has $($members.Count) member(s), minimum $minimum") }
}
