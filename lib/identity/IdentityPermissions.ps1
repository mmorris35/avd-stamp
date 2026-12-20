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
}

function Get-IdentityPermissions {
    <#
      .SYNOPSIS
      Loads and validates the identity permissions data file. Throws 'refused: ...' naming the first bad row.
    #>
    param([string] $Path)
    if (-not $Path) { $Path = Get-IdentityPermissionsPath }
    $data = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    foreach ($key in 'graph_resource_app_id', 'readwrite_all_allow_list', 'graph_application_permissions', 'azure_roles', 'constrained_roles', 'rbac_condition') {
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
