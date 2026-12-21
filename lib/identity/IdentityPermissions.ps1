# Identity permissions as data (design v1k section 14): loads data/identity-permissions.json and refuses what
# the stamp identity may never hold. The two always-refused permissions live here, in code, on purpose [J3-1]:
# the allow list in the data file cannot add them.
Set-StrictMode -Version Latest

$script:IdentityAlwaysRefused = @('Directory.ReadWrite.All', 'RoleManagement.ReadWrite.Directory')
# B2: the plan grants by app-role id, so the refusal keys on the id as well as the name. Application-permission ids
# from https://learn.microsoft.com/en-us/graph/permissions-reference (checked 2026-12-19):
#   Directory.ReadWrite.All            19dbc75e-c2e2-444c-a770-ec69d8559fc7
#   RoleManagement.ReadWrite.Directory 9e3f62cf-ca93-4989-b6ce-bf83c28f9fe8
$script:IdentityAlwaysRefusedIds = @('19dbc75e-c2e2-444c-a770-ec69d8559fc7', '9e3f62cf-ca93-4989-b6ce-bf83c28f9fe8')
$script:IdentityScopes = @('tenant', 'resource-group')
# Fleet identity design v2 section 2: these hold for the profile named fleet-test whatever the data file says. In
# code on purpose, like the always-refused list: a data edit cannot widen the read-only test identity.
$script:FleetTestProfileName = 'fleet-test'
$script:FleetTestGraphRefusedPattern = '*ReadWrite*'
$script:FleetTestAzureRolesAllowed = @('Contributor')
# A custom role is created at subscription scope and may only read (design v2 section 2, S1).
$script:CustomRoleScope = 'subscription'
$script:CustomRoleActionSuffix = '/read'
$script:GuidPattern = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

function Get-IdentityPermissionsPath {
    (Resolve-Path (Join-Path $PSScriptRoot '..' '..' 'data' 'identity-permissions.json')).Path
}

function Test-IdentityCitation {
    param([string] $Url)
    return ($Url -is [string]) -and ($Url -match '^https://learn\.microsoft\.com/[^\s]+$')
}

function Assert-IdentityRow {
    param([Parameter(Mandatory)] $Row, [Parameter(Mandatory)][string] $Kind, [string[]] $AllowList)
    foreach ($field in 'name', 'id', 'learn') {
        if (-not $Row.PSObject.Properties[$field] -or [string]::IsNullOrWhiteSpace([string] $Row.$field)) {
            throw "refused: identity-row-incomplete: $Kind row '$($Row | ConvertTo-Json -Compress)' lacks '$field'"
        }
    }
    $name = [string] $Row.name
    if (-not (Test-IdentityCitation $Row.learn)) {
        throw "refused: identity-row-uncited: $Kind '$name' has no learn.microsoft.com citation"
    }
    if ([string] $Row.id -notmatch $script:GuidPattern) {
        throw "refused: identity-row-id: $Kind '$name' id '$($Row.id)' is not a lowercase GUID"
    }
    if ($Kind -eq 'graph-application-permission') {
        # Case-insensitive on purpose (B2): a lowercase spelling is the same permission.
        if ($script:IdentityAlwaysRefused -contains $name) {
            throw "refused: identity-permission-always-refused: '$name' can never be held by the stamp identity [J3-1]"
        }
        if ($script:IdentityAlwaysRefusedIds -contains ([string] $Row.id)) {
            throw "refused: identity-permission-always-refused: row '$name' carries id $($Row.id), an always-refused permission [J3-1, B2]"
        }
        if ($name -like '*.ReadWrite.All' -and $AllowList -notcontains $name) {
            throw "refused: identity-readwrite-all-not-allowed: '$name' is a *.ReadWrite.All permission not on readwrite_all_allow_list"
        }
        if ([string] $Row.scope -ne 'tenant') {
            throw "refused: identity-row-scope: Graph application permission '$name' has scope '$($Row.scope)'; Graph permissions are tenant-wide and must say so"
        }
    }
    elseif ($Kind -eq 'azure-role') {
        if ([string] $Row.scope -ne 'resource-group') {
            throw "refused: identity-row-scope: Azure role '$name' has scope '$($Row.scope)'; the stamp identity holds roles on its resource group only"
        }
    }
    elseif ($Kind -eq 'custom-role') {
        # Fleet identity design v2 section 2 (S1): created at subscription scope, read-only actions, never a wildcard read.
        if ([string] $Row.scope -cne $script:CustomRoleScope) {
            throw "refused: identity-custom-role-scope: custom role '$name' has scope '$($Row.scope)'; a custom role is assignable at subscription scope only"
        }
        $actions = @(if ($Row.PSObject.Properties['actions']) { @($Row.actions) | Where-Object { $null -ne $_ } | ForEach-Object { [string] $_ } })
        if ($actions.Count -lt 1) { throw "refused: identity-custom-role-actions-empty: custom role '$name' lists no actions" }
        foreach ($a in $actions) {
            if (-not $a.EndsWith($script:CustomRoleActionSuffix, [System.StringComparison]::Ordinal)) {
                throw "refused: identity-custom-role-action-not-read: custom role '$name' action '$a' does not end with '$($script:CustomRoleActionSuffix)'"
            }
            if ($a.Contains('*')) {
                throw "refused: identity-custom-role-action-wildcard: custom role '$name' action '$a' carries a wildcard"
            }
        }
    }
}

function Assert-IdentityProfiles {
    # Fleet identity design v2 section 1: every profile name resolves to a row of its kind; fleet-test is read-only
    # (section 2), enforced here in code.
    param([Parameter(Mandatory)] $Data)
    $graphNames = @($Data.graph_application_permissions | ForEach-Object { [string] $_.name })
    $roleNames = @($Data.azure_roles | ForEach-Object { [string] $_.name })
    $customNames = @($Data.custom_roles | ForEach-Object { [string] $_.name })
    foreach ($p in @($Data.profiles.PSObject.Properties)) {
        $profileName = [string] $p.Name
        foreach ($key in 'graph', 'azure_roles', 'custom_roles') {
            if (-not $p.Value.PSObject.Properties[$key]) { throw "refused: identity-profile-incomplete: profile '$profileName' lacks '$key'" }
        }
        $kinds = @(
            @{ key = 'graph'; known = $graphNames; kind = 'Graph application permission' }
            @{ key = 'azure_roles'; known = $roleNames; kind = 'Azure role' }
            @{ key = 'custom_roles'; known = $customNames; kind = 'custom role' }
        )
        foreach ($k in $kinds) {
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($n in @($p.Value.($k.key) | Where-Object { $null -ne $_ } | ForEach-Object { [string] $_ })) {
                if ($k.known -cnotcontains $n) { throw "refused: identity-profile-unknown-row: profile '$profileName' names $($k.kind) '$n', which has no row of that kind" }
                if (-not $seen.Add($n)) { throw "refused: identity-profile-duplicate: profile '$profileName' names '$n' twice" }
            }
        }
        if ($profileName -ieq $script:FleetTestProfileName) {   # any spelling of the name gets the read-only rule
            foreach ($n in @($p.Value.graph | ForEach-Object { [string] $_ })) {
                if ($n -like $script:FleetTestGraphRefusedPattern) {
                    throw "refused: identity-fleet-test-readwrite: profile '$profileName' names '$n'; the fleet-test identity is read-only on Graph (design v2 section 2)"
                }
            }
            foreach ($n in @($p.Value.azure_roles | ForEach-Object { [string] $_ })) {
                if ($script:FleetTestAzureRolesAllowed -cnotcontains $n) {
                    throw "refused: identity-fleet-test-role: profile '$profileName' names Azure role '$n'; the fleet-test identity holds Contributor on its group only (design v2 section 2)"
                }
            }
        }
    }
}

function Get-IdentityPermissions {
    <#
      .SYNOPSIS
      Loads and validates the identity permissions data file. Throws 'refused: ...' naming the first bad row.
    #>
    param([string] $Path)
    if (-not $Path) { $Path = Get-IdentityPermissionsPath }
    $data = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    foreach ($key in 'graph_resource_app_id', 'readwrite_all_allow_list', 'graph_application_permissions', 'azure_roles', 'constrained_roles', 'custom_roles', 'profiles', 'rbac_condition') {
        if (-not $data.PSObject.Properties[$key]) { throw "refused: identity-data-incomplete: $Path lacks '$key'" }
    }
    $allow = @($data.readwrite_all_allow_list | ForEach-Object { [string] $_ })
    foreach ($entry in $allow) {
        if ($script:IdentityAlwaysRefused -contains $entry) {
            throw "refused: identity-permission-always-refused: '$entry' can never be allowed, not even by readwrite_all_allow_list [J3-1]"
        }
        if ($entry -notlike '*.ReadWrite.All') {
            throw "refused: identity-allow-list-shape: '$entry' on readwrite_all_allow_list is not a *.ReadWrite.All permission"
        }
    }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($row in @($data.graph_application_permissions)) {
        Assert-IdentityRow -Row $row -Kind 'graph-application-permission' -AllowList $allow
        if (-not $seen.Add([string] $row.name)) { throw "refused: identity-row-duplicate: '$($row.name)' listed twice" }
    }
    foreach ($row in @($data.azure_roles)) {
        Assert-IdentityRow -Row $row -Kind 'azure-role' -AllowList $allow
        if (-not $seen.Add([string] $row.name)) { throw "refused: identity-row-duplicate: '$($row.name)' listed twice" }
    }
    $constrainedIds = @($data.constrained_roles | ForEach-Object { [string] $_.id })
    foreach ($row in @($data.constrained_roles)) { Assert-IdentityRow -Row $row -Kind 'constrained-role' }
    foreach ($row in @($data.azure_roles)) {
        if ($row.PSObject.Properties['constrained_role_ids']) {
            foreach ($id in @($row.constrained_role_ids)) {
                if ($constrainedIds -cnotcontains [string] $id) {
                    throw "refused: identity-constraint-uncited: role '$($row.name)' is constrained to '$id', which has no constrained_roles row"
                }
            }
        }
    }
    $customSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($row in @($data.custom_roles)) {
        Assert-IdentityRow -Row $row -Kind 'custom-role'
        if (-not $customSeen.Add([string] $row.name)) { throw "refused: identity-row-duplicate: '$($row.name)' listed twice" }
    }
    Assert-IdentityProfiles -Data $data
    foreach ($key in 'version', 'template', 'learn') {
        if (-not $data.rbac_condition.PSObject.Properties[$key]) { throw "refused: identity-data-incomplete: rbac_condition lacks '$key'" }
    }
    if (-not (Test-IdentityCitation $data.rbac_condition.learn)) { throw "refused: identity-row-uncited: rbac_condition has no learn.microsoft.com citation" }
    return $data
}

function Get-IdentityAlwaysRefused {
    # Exposed for tests: the list is code, not data [J3-1].
    return @($script:IdentityAlwaysRefused)
}

function Get-IdentityProfile {
    <#
      .SYNOPSIS
      Fleet identity design v2 section 1: the rows a named profile uses, resolved from the validated data file, in the
      profile's own order. Refuses an unknown profile by name.
    #>
    param([Parameter(Mandatory)][string] $Name, [string] $Path, $Data)
    if ($null -eq $Data) { $Data = Get-IdentityPermissions -Path $Path }
    $prop = $Data.profiles.PSObject.Properties[$Name]
    if ($null -eq $prop -or $prop.Name -cne $Name) {
        $known = @($Data.profiles.PSObject.Properties | ForEach-Object Name) -join ', '
        throw "refused: identity-profile-unknown: no permission profile named '$Name' (known: $known)"
    }
    $p = $prop.Value
    $pick = {
        param($rows, $names)
        foreach ($n in @($names | Where-Object { $null -ne $_ })) { @($rows | Where-Object { [string] $_.name -ceq [string] $n })[0] }
    }
    [pscustomobject]@{
        Name         = $Name
        Graph        = @(& $pick $Data.graph_application_permissions $p.graph)
        AzureRoles   = @(& $pick $Data.azure_roles $p.azure_roles)
        CustomRoles  = @(& $pick $Data.custom_roles $p.custom_roles)
        Data         = $Data
    }
}
