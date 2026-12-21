# Break-glass discovery and creation (design v1k section 3.1, NEXT-BATCH NB5, J4 checks 11 and 12). Everything here
# runs under the OPERATOR's delegated sign-in ($Clients.operator), never the stamp identity. The emergency group and
# its accounts live OUTSIDE Terraform state; nothing here deletes anything, and undo never touches them.
#
# What this file reads, and who can edit it (rule 7):
#   data/breakglass.json          reviewed pull request only
#   the operator's token scopes   the operator's own sign-in (Graph)
#   Graph groups, members, users, authentication methods   the tenant, read through the operator's delegated token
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
        $need = $minimum - $members.Count
        if ($group -and $need -le 0) {
            Write-StampLog 'break-glass: nothing to create (the group exists with enough members)'
        } else {
            $missing = @(Get-MissingDelegatedScopes -Operator $Operator -Required @($rules.delegated_scopes.create | ForEach-Object { $_.scope }))
            if ($missing.Count -gt 0) { throw (New-Refusal 'scope-missing' "refused: -Create needs delegated scope(s) $($missing -join ', ') (data/breakglass.json delegated_scopes.create)") }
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
                $Operator.AssignDirectoryRole([string] $user.id, [string] $rules.global_administrator.role_definition_id, [string] $rules.global_administrator.directory_scope_id)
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
    # Review B1: every member must hold an ACTIVE Global Administrator assignment at directory scope. Eligible-only (PIM)
    # is named and fails, because activating it needs MFA and passes through Conditional Access.
    $roleScopes = @($rules.delegated_scopes.role_read | ForEach-Object { $_.scope })
    $missing = @(Get-MissingDelegatedScopes -Operator $Operator -Required $roleScopes)
    if ($missing.Count -gt 0) {
        Write-StampLog "role check: NOT READ (scope $($missing -join ', '))"
        throw (New-Refusal 'role-not-read' "role check: NOT READ (scope $($missing -join ', ')): the operator token lacks the delegated scope named in data/breakglass.json")
    }
    $ga = [string] $rules.global_administrator.role_definition_id
    $gaScope = [string] $rules.global_administrator.directory_scope_id
    $withoutActive = 0
    foreach ($m in $members) {
        $active = @($Operator.ListActiveRoleAssignments([string] $m.id) | Where-Object { [string] $_.roleDefinitionId -eq $ga -and [string] $_.directoryScopeId -eq $gaScope })
        $eligible = @($Operator.ListRoleEligibility([string] $m.id) | Where-Object { [string] $_.roleDefinitionId -eq $ga })
        $gaState = if ($active.Count -gt 0) { 'active' } elseif ($eligible.Count -gt 0) { 'eligible-only' } else { 'none' }
        if ($gaState -ne 'active') { $withoutActive++ }
        Write-StampLog "break-glass account $($m.id): Global Administrator: $gaState"
        $Readback.objects += , ([ordered]@{ id = [string] $m.id; type = 'breakglass-role'; state = $gaState })
    }
    if (-not $group) { throw (New-Refusal 'breakglass-missing' "refused: no group named '$($rules.group_display_name)' exists; run stamp breakglass -Create under the operator's sign-in") }
    if ($withoutActive -gt 0) { throw (New-Refusal 'breakglass-no-active-ga' "refused: $withoutActive break-glass account(s) hold no ACTIVE Global Administrator assignment (eligible-only does not count)") }
    if ($members.Count -lt $minimum) { throw (New-Refusal 'breakglass-short' "refused: the break-glass group has $($members.Count) member(s), minimum $minimum") }
}
