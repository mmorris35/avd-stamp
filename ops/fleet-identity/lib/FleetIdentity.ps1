# Fleet-test identity tools (fleet identity design v2, sections 2, 4 and 5). Dot-sourced by
# Invoke-FleetIdentityBootstrap.ps1, Remove-FleetIdentity.ps1 and the tests. Every Graph and ARM call goes through a
# client object with Invoke(method, url, bodyJson) and AccountShow(): lib/identity/AzRestClient.ps1 live (az rest under
# the operator's own sign-in; this code never signs in and never sees a token), tests/pester/fakes/FleetIdentityAzure.ps1
# in tests. Rules are data/fleet-identity.json, data/identity-permissions.json and data/avd.json "rehearsal"; tenant
# values are the operator's private values file (outside the repo).
#
# Endpoints (Learn):
#   subscribedSkus           https://learn.microsoft.com/en-us/graph/api/subscribedsku-list
#   applications list        https://learn.microsoft.com/en-us/graph/api/application-list
#   servicePrincipals list   https://learn.microsoft.com/en-us/graph/api/serviceprincipal-list
#   appRoleAssignments       https://learn.microsoft.com/en-us/graph/api/serviceprincipal-list-approleassignments
#   namedLocations           https://learn.microsoft.com/en-us/graph/api/conditionalaccessroot-post-namedlocations
#                            https://learn.microsoft.com/en-us/graph/api/conditionalaccessroot-list-namedlocations
#   conditionalAccessPolicy  https://learn.microsoft.com/en-us/graph/api/conditionalaccessroot-post-policies
#                            https://learn.microsoft.com/en-us/graph/api/conditionalaccesspolicy-update
#                            https://learn.microsoft.com/en-us/graph/api/conditionalaccesspolicy-delete
#     clientApplications.includeServicePrincipals (workload identities):
#                            https://learn.microsoft.com/en-us/graph/api/resources/conditionalaccessclientapplications
#                            https://learn.microsoft.com/en-us/entra/identity/conditional-access/workload-identity
#   deletedItems             https://learn.microsoft.com/en-us/graph/api/directory-deleteditems-list
#                            https://learn.microsoft.com/en-us/graph/api/directory-deleteditems-delete
#   organization             https://learn.microsoft.com/en-us/graph/api/organization-list
#   resource groups          https://learn.microsoft.com/en-us/rest/api/resources/resource-groups
#   resources in a group     https://learn.microsoft.com/en-us/rest/api/resources/resources/list-by-resource-group
#   roleDefinitions          https://learn.microsoft.com/en-us/rest/api/authorization/role-definitions
#   roleAssignments          https://learn.microsoft.com/en-us/rest/api/authorization/role-assignments/list-for-subscription
#                            https://learn.microsoft.com/en-us/rest/api/authorization/role-assignments/delete-by-id
Set-StrictMode -Version Latest

$script:FleetRepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
. (Join-Path $script:FleetRepoRoot 'lib' 'Common.ps1')
. (Join-Path $script:FleetRepoRoot 'lib' 'Confirm.ps1')
. (Join-Path $script:FleetRepoRoot 'lib' 'identity' 'BootstrapPlan.ps1')
. (Join-Path $script:FleetRepoRoot 'lib' 'identity' 'AzRestClient.ps1')

$script:FleetGraph = 'https://graph.microsoft.com/v1.0'
$script:FleetArm = 'https://management.azure.com'
$script:FleetGuid = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

function Get-FleetIdentityRules {
    $rules = Read-JsonFile (Join-Path $script:FleetRepoRoot 'data' 'fleet-identity.json')
    $avd = Read-JsonFile (Join-Path $script:FleetRepoRoot 'data' 'avd.json')
    $rules['tag_key'] = [string] $avd.rehearsal.tag_key
    $rules['resource_group_prefix'] = [string] $avd.rehearsal.resource_group_prefix
    $rules['regions_allowed'] = @($avd.regions.allowed)
    return $rules
}

function Write-FleetSignInNotice {
    # S2 (design v2 section 4 step 0): the first thing either tool says. The operator has already signed in with the
    # device code; the page must have shown this app and no other.
    param([Parameter(Mandatory)] $Rules)
    Write-StampLog "S2: the device-code sign-in page must have shown the app '$($Rules.expected_device_code_app)'. Any other app name is not legitimate: stop now, sign out (az logout) and tell the owner."
}

function Read-FleetIdentityValues {
    # The operator's private values file: exactly data values_keys, every one present; GUIDs lowercase; the group
    # carries the rehearsal prefix; the region is on the AVD list; the egress range is one IPv4 address (/32).
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)] $Rules)
    $v = Read-JsonFile $Path
    $keys = @($Rules.values_keys)
    foreach ($k in @($v.Keys)) { if ($keys -cnotcontains $k) { throw (New-Refusal 'fleet-values-key-unknown' "values file key '$k' is not one of: $($keys -join ', ')") } }
    foreach ($k in $keys) {
        if (-not $v.ContainsKey($k) -or [string]::IsNullOrWhiteSpace([string] $v[$k])) { throw (New-Refusal 'fleet-values-key-missing' "values file lacks '$k'") }
    }
    foreach ($k in 'tenant_id', 'subscription_id') {
        if ([string] $v[$k] -cnotmatch $script:FleetGuid) { throw (New-Refusal 'fleet-values-guid' "$k must be a lowercase GUID") }
    }
    $rg = [string] $v.resource_group_name
    $prefix = [string] $Rules.resource_group_prefix
    if (-not $rg.StartsWith($prefix, [System.StringComparison]::Ordinal) -or $rg.Length -le $prefix.Length -or $rg -notmatch '^[-\w\.\(\)]{1,90}$') {
        throw (New-Refusal 'fleet-values-group' "resource_group_name '$rg' must start with the rehearsal prefix '$prefix' plus a suffix")
    }
    if (@($Rules.regions_allowed) -cnotcontains [string] $v.location) { throw (New-Refusal 'fleet-values-location' "location '$($v.location)' is not on data/avd.json regions.allowed") }
    foreach ($k in 'display_name', 'named_location_name', 'ca_policy_display_name') {
        if ([string] $v[$k] -cnotmatch [string] $Rules.name_pattern) { throw (New-Refusal 'fleet-values-name' "$k '$($v[$k])' does not match $($Rules.name_pattern)") }
    }
    $cidr = [string] $v.egress_cidr
    $m = [regex]::Match($cidr, '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})/(\d{1,2})$')
    $octetsOk = $m.Success -and (@(1..4 | Where-Object { [int] $m.Groups[$_].Value -le 255 }).Count -eq 4)
    if (-not $octetsOk -or [int] $m.Groups[5].Value -ne [int] $Rules.egress_prefix_length) {
        throw (New-Refusal 'fleet-values-egress' "egress_cidr '$cidr' must be one IPv4 address with prefix length /$($Rules.egress_prefix_length)")
    }
    return $v
}

function Get-FleetProperty {
    # StrictMode-safe property read for pscustomobjects from ConvertFrom-Json.
    param([AllowNull()] $Object, [Parameter(Mandatory)][string] $Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name)) { return $Object[$Name] }; return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Assert-FleetAccount {
    # Before ANY request: the operator's az sign-in must be the values file's tenant and subscription (az account show
    # fields tenantId and id). Refuses by name otherwise; no Graph or ARM call has been made at that point.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Values)
    $acct = $Client.AccountShow()
    $tenant = ([string] (Get-FleetProperty $acct 'tenantId')).ToLowerInvariant()
    $sub = ([string] (Get-FleetProperty $acct 'id')).ToLowerInvariant()
    if ($tenant -cne [string] $Values.tenant_id) { throw (New-Refusal 'fleet-tenant-mismatch' "the az sign-in is tenant '$tenant', not the values file's tenant; nothing was called") }
    if ($sub -cne [string] $Values.subscription_id) { throw (New-Refusal 'fleet-subscription-mismatch' "the az sign-in is subscription '$sub', not the values file's subscription; nothing was called (az account set)") }
    $user = Get-FleetProperty (Get-FleetProperty $acct 'user') 'name'
    Write-StampLog "signed in: tenant $tenant, subscription $(Get-FleetProperty $acct 'name') ($sub), account $user"
    return $true
}

function Get-FleetList {
    # A Graph or ARM list, following @odata.nextLink (Graph) and nextLink (ARM). Callers wrap the result in @().
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Url)
    $items = [System.Collections.Generic.List[object]]::new()
    $next = $Url
    $pages = 0
    while ($next) {
        $pages++
        if ($pages -gt 100) { throw (New-Refusal 'fleet-list-too-long' "more than 100 pages from $(($Url -split '\?')[0])") }
        $r = $Client.Invoke('GET', $next, $null)
        foreach ($item in @(Get-FleetProperty $r 'value')) { if ($null -ne $item) { $items.Add($item) } }
        $next = [string] (Get-FleetProperty $r '@odata.nextLink')
        if (-not $next) { $next = [string] (Get-FleetProperty $r 'nextLink') }
    }
    return $items.ToArray()
}

function Get-FleetUrls {
    # Every URL the tools use, built in one place from the values and data.
    param([Parameter(Mandatory)] $Values, [Parameter(Mandatory)] $Rules)
    $sub = [string] $Values.subscription_id
    $rg = [string] $Values.resource_group_name
    $api = $Rules.arm_api_versions
    $name = [string] $Values.display_name
    return [ordered]@{
        subscribedSkus   = "$script:FleetGraph/subscribedSkus"
        organization     = "$script:FleetGraph/organization?`$select=id,verifiedDomains"
        appsByName       = "$script:FleetGraph/applications?`$filter=displayName eq '$name'&`$select=id,appId,displayName"
        spsByName        = "$script:FleetGraph/servicePrincipals?`$filter=displayName eq '$name'&`$select=id,appId,displayName"
        namedLocations   = "$script:FleetGraph/identity/conditionalAccess/namedLocations"
        policies         = "$script:FleetGraph/identity/conditionalAccess/policies"
        deletedApps      = "$script:FleetGraph/directory/deletedItems/microsoft.graph.application?`$filter=displayName eq '$name'"
        deletedSps       = "$script:FleetGraph/directory/deletedItems/microsoft.graph.servicePrincipal?`$filter=displayName eq '$name'"
        deletedItem      = "$script:FleetGraph/directory/deletedItems"
        groups           = "$script:FleetArm/subscriptions/$sub/resourcegroups?api-version=$($api.resource_groups)"
        group            = "$script:FleetArm/subscriptions/$sub/resourcegroups/$rg`?api-version=$($api.resource_groups)"
        groupResources   = "$script:FleetArm/subscriptions/$sub/resourceGroups/$rg/resources?api-version=$($api.resources)"
        roleDefinitions  = "$script:FleetArm/subscriptions/$sub/providers/Microsoft.Authorization/roleDefinitions"
        roleDefApi       = [string] $api.role_definitions
        roleAssignApi    = [string] $api.role_assignments
        subScope         = "/subscriptions/$sub"
        groupScope       = "/subscriptions/$sub/resourceGroups/$rg"
    }
}

function Get-FleetRoleAssignments {
    # Role Assignments - List For Subscription with principalId: every assignment of the principal at, above or below
    # the subscription.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Urls, [Parameter(Mandatory)][string] $PrincipalId)
    return @(Get-FleetList -Client $Client -Url "$script:FleetArm$($Urls.subScope)/providers/Microsoft.Authorization/roleAssignments?api-version=$($Urls.roleAssignApi)&`$filter=principalId eq '$PrincipalId'")
}

function Read-FleetPublicCertificate {
    # Design v2 section 3: only the public certificate leaves the key host. A .cer that parses, holds no private key and
    # has not expired; anything else is refused by name.
    param([Parameter(Mandatory)][string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw (New-Refusal 'fleet-certificate-missing' "certificate file not found: $Path") }
    if ([System.IO.Path]::GetExtension($Path) -ine '.cer') { throw (New-Refusal 'fleet-certificate-not-cer' 'the certificate must be the public .cer file only') }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ([System.Text.Encoding]::ASCII.GetString($bytes) -match 'PRIVATE KEY') { throw (New-Refusal 'fleet-certificate-has-key' 'the .cer file carries a private key block: refused, only the public certificate may cross') }
    try { $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($bytes) } catch { throw (New-Refusal 'fleet-certificate-invalid' "not a certificate: $Path") }
    if ($cert.HasPrivateKey) { throw (New-Refusal 'fleet-certificate-has-key' 'the certificate file carries a private key: refused, only the public certificate may cross') }
    if ($cert.NotAfter.ToUniversalTime() -le (Get-Date).ToUniversalTime()) { throw (New-Refusal 'fleet-certificate-expired' "the certificate expired $($cert.NotAfter.ToUniversalTime().ToString('o'))") }
    return $cert
}

function Test-FleetPreChecks {
    # Design v2 section 4 step 1, read-only: the Workload ID licence is present (subscribedSkus skuPartNumber from data,
    # capabilityStatus Enabled), no app has the display name, the resource group does not exist yet.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Values, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)] $Urls)
    $lic = $Rules.workload_identity_licence
    $skus = @(Get-FleetList -Client $Client -Url $Urls.subscribedSkus)
    $wid = @($skus | Where-Object { @($lic.sku_part_numbers) -ccontains [string] (Get-FleetProperty $_ 'skuPartNumber') -and [string] (Get-FleetProperty $_ 'capabilityStatus') -ceq [string] $lic.capability_status })
    if ($wid.Count -lt 1) { throw (New-Refusal 'fleet-licence-missing' "no subscribedSku with skuPartNumber $(@($lic.sku_part_numbers) -join ' or ') and capabilityStatus $($lic.capability_status): Conditional Access for workload identities needs it") }
    Write-StampLog "pre-check: Workload ID licence present ($((Get-FleetProperty $wid[0] 'skuPartNumber')), $($lic.capability_status))"
    $apps = @(Get-FleetList -Client $Client -Url $Urls.appsByName)
    if ($apps.Count -gt 0) { throw (New-Refusal 'fleet-app-exists' "$($apps.Count) application(s) named '$($Values.display_name)' already exist: run Remove-FleetIdentity.ps1 first") }
    Write-StampLog "pre-check: no application named '$($Values.display_name)'"
    $groups = @(Get-FleetList -Client $Client -Url $Urls.groups | Where-Object { [string] (Get-FleetProperty $_ 'name') -ieq [string] $Values.resource_group_name })
    if ($groups.Count -gt 0) { throw (New-Refusal 'fleet-group-exists' "resource group '$($Values.resource_group_name)' already exists: run Remove-FleetIdentity.ps1 first") }
    Write-StampLog "pre-check: resource group '$($Values.resource_group_name)' does not exist yet"
    return $true
}

function New-FleetPolicyBody {
    # The workload-identity location lock (design v2 section 4 step 6), shaped as Learn's Graph sample for a
    # location-based policy on a service principal: all resources, the one service principal, every location except
    # the named one, block. Created report-only (data conditional_access.initial_state).
    param([Parameter(Mandatory)][string] $DisplayName, [Parameter(Mandatory)][string] $ServicePrincipalId, [Parameter(Mandatory)][string] $NamedLocationId, [Parameter(Mandatory)][string] $State)
    return [ordered]@{
        displayName   = $DisplayName
        state         = $State
        conditions    = [ordered]@{
            applications       = [ordered]@{ includeApplications = @('All') }
            clientApplications = [ordered]@{ includeServicePrincipals = @($ServicePrincipalId) }
            locations          = [ordered]@{ includeLocations = @('All'); excludeLocations = @($NamedLocationId) }
        }
        grantControls = [ordered]@{ operator = 'OR'; builtInControls = @('block') }
    }
}

function Assert-FleetIdentityReadback {
    <#
      .SYNOPSIS
      Design v2 section 2, the refusal read-back after the bootstrap. Refuses: any Graph app role that is not a known
      row, any *ReadWrite* Graph permission, a Graph set not equal to the profile's; a password credential or other than
      one certificate; any Azure role assignment other than the profile's Azure roles on the group and its custom roles
      on the subscription; a custom role whose actions are not, as a set, the data file's (or that carries notActions or
      data actions), or that is assignable anywhere but the subscription. Returns counts.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Values, [Parameter(Mandatory)] $Rules,
        [Parameter(Mandatory)][string] $ServicePrincipalId, [Parameter(Mandatory)][string] $ApplicationObjectId, [Parameter(Mandatory)][string] $GraphServicePrincipalId)
    $urls = Get-FleetUrls -Values $Values -Rules $Rules
    $prof = Get-IdentityProfile -Name ([string] $Rules.permission_profile)
    $allGraph = @($prof.Data.graph_application_permissions)

    $grants = @(Get-FleetList -Client $Client -Url "$script:FleetGraph/servicePrincipals/$ServicePrincipalId/appRoleAssignments")
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($g in $grants) {
        $rid = [string] (Get-FleetProperty $g 'resourceId')
        $aid = [string] (Get-FleetProperty $g 'appRoleId')
        if ($rid -cne $GraphServicePrincipalId) { throw (New-Refusal 'readback-graph-resource' "app role $aid is granted on resource $rid, not Microsoft Graph") }
        $row = @($allGraph | Where-Object { [string] $_.id -ceq $aid })
        if ($row.Count -ne 1) { throw (New-Refusal 'readback-graph-unknown' "app role $aid is not a row of data/identity-permissions.json") }
        if ([string] $row[0].name -like '*ReadWrite*') { throw (New-Refusal 'readback-graph-readwrite' "the identity holds '$($row[0].name)'; the fleet-test identity must hold no ReadWrite permission") }
        $names.Add([string] $row[0].name)
    }
    $want = @($prof.Graph | ForEach-Object { [string] $_.name } | Sort-Object)
    $got = @($names | Sort-Object)
    if (($want -join "`n") -cne ($got -join "`n")) { throw (New-Refusal 'readback-graph-set' "Graph roles held ($($got -join ', ')) are not the profile's ($($want -join ', '))") }

    $app = $Client.Invoke('GET', "$script:FleetGraph/applications/$ApplicationObjectId`?`$select=id,appId,passwordCredentials,keyCredentials", $null)
    $secrets = @(Get-FleetProperty $app 'passwordCredentials' | Where-Object { $null -ne $_ })
    $keys = @(Get-FleetProperty $app 'keyCredentials' | Where-Object { $null -ne $_ })
    if ($secrets.Count -ne 0) { throw (New-Refusal 'readback-password-credential' "the application holds $($secrets.Count) password credential(s); it must hold none") }
    if ($keys.Count -ne 1) { throw (New-Refusal 'readback-key-credentials' "the application holds $($keys.Count) key credential(s); it must hold exactly one certificate") }

    $allowed = @(
        foreach ($r in @($prof.AzureRoles)) { [pscustomobject]@{ id = [string] $r.id; scope = $urls.groupScope; name = [string] $r.name } }
        foreach ($c in @($prof.CustomRoles)) { [pscustomobject]@{ id = [string] $c.id; scope = $urls.subScope; name = [string] $c.name } }
    )
    $assignments = @(Get-FleetRoleAssignments -Client $Client -Urls $urls -PrincipalId $ServicePrincipalId)
    $matched = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($a in $assignments) {
        $p = Get-FleetProperty $a 'properties'
        $defId = ([string] (Get-FleetProperty $p 'roleDefinitionId') -split '/')[-1].ToLowerInvariant()
        $scope = ([string] (Get-FleetProperty $p 'scope')).TrimEnd('/')
        $hit = @($allowed | Where-Object { $_.id -ceq $defId -and $_.scope -ieq $scope })
        if ($hit.Count -ne 1) { throw (New-Refusal 'readback-azure-role' "role definition $defId at scope $scope is not one the fleet-test identity may hold") }
        if (-not $matched.Add("$defId|$($hit[0].scope)")) { throw (New-Refusal 'readback-azure-role' "role definition $defId is assigned twice at $scope") }
    }
    if ($matched.Count -ne $allowed.Count) { throw (New-Refusal 'readback-azure-role-missing' "$($matched.Count) of $($allowed.Count) expected Azure role assignments found") }

    foreach ($c in @($prof.CustomRoles)) {
        $def = $Client.Invoke('GET', "$($urls.roleDefinitions)/$($c.id)?api-version=$($urls.roleDefApi)", $null)
        $props = Get-FleetProperty $def 'properties'
        $actions = [System.Collections.Generic.List[string]]::new()
        $extra = 0
        foreach ($perm in @(Get-FleetProperty $props 'permissions' | Where-Object { $null -ne $_ })) {
            foreach ($act in @(Get-FleetProperty $perm 'actions' | Where-Object { $null -ne $_ })) { $actions.Add([string] $act) }
            foreach ($k in 'notActions', 'dataActions', 'notDataActions') { $extra += @(Get-FleetProperty $perm $k | Where-Object { $null -ne $_ }).Count }
        }
        $wantActions = @($c.actions | ForEach-Object { [string] $_ } | Sort-Object -Unique)
        $gotActions = @($actions | Sort-Object -Unique)
        if ($extra -ne 0 -or ($wantActions -join "`n") -cne ($gotActions -join "`n") -or $gotActions.Count -ne $actions.Count) {
            throw (New-Refusal 'readback-custom-role-actions' "custom role '$($c.name)' actions ($($gotActions -join ', '); $extra other entries) are not exactly the data file's ($($wantActions -join ', '))")
        }
        $scopes = @(Get-FleetProperty $props 'assignableScopes' | Where-Object { $null -ne $_ } | ForEach-Object { ([string] $_).TrimEnd('/') })
        if ($scopes.Count -ne 1 -or $scopes[0] -ine $urls.subScope) { throw (New-Refusal 'readback-custom-role-scope' "custom role '$($c.name)' is assignable at $($scopes -join ', '), not the subscription only") }
    }
    return [ordered]@{ graph_roles = $got.Count; azure_assignments = $assignments.Count; secrets = $secrets.Count; certificates = $keys.Count; custom_role_actions = $wantActions.Count }
}

function Get-FleetPolicy {
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Values, [Parameter(Mandatory)] $Urls)
    return @(Get-FleetList -Client $Client -Url $Urls.policies | Where-Object { [string] (Get-FleetProperty $_ 'displayName') -ceq [string] $Values.ca_policy_display_name })
}

function New-FleetOrganizationReader {
    # Adapter so the typed confirmation is lib/Confirm.ps1's Confirm-TypedTenant, unchanged: GetOrganization() from
    # Graph GET /organization (id, verifiedDomains[].isDefault).
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Urls)
    $o = [pscustomobject]@{ Client = $Client; Url = $Urls.organization }
    $o | Add-Member -MemberType ScriptMethod -Name GetOrganization -Value {
        $org = @(Get-FleetList -Client $this.Client -Url $this.Url)
        if ($org.Count -ne 1) { return [ordered]@{ tenant_id = ''; default_domain = '' } }
        $default = @(Get-FleetProperty $org[0] 'verifiedDomains' | Where-Object { $null -ne $_ -and (Get-FleetProperty $_ 'isDefault') -eq $true })
        $domain = if ($default.Count -eq 1) { [string] (Get-FleetProperty $default[0] 'name') } else { '' }
        return [ordered]@{ tenant_id = [string] (Get-FleetProperty $org[0] 'id'); default_domain = $domain }
    }
    return $o
}

function Enable-FleetLocationPolicy {
    # Design v2 section 4 step 6, last bullet: report-only -> on, ONLY after the step 7 proof, as its own run
    # (-EnableLocationPolicy), after the operator types the tenant's default domain and id (lib/Confirm.ps1). Refuses
    # unless exactly one policy has the name, it is still report-only, and it targets exactly the identity's own
    # service principal.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Values, [Parameter(Mandatory)] $Rules, [scriptblock] $Reader)
    $urls = Get-FleetUrls -Values $Values -Rules $Rules
    $ca = $Rules.conditional_access
    $pol = @(Get-FleetPolicy -Client $Client -Values $Values -Urls $urls)
    if ($pol.Count -ne 1) { throw (New-Refusal 'fleet-policy-not-found' "$($pol.Count) policies named '$($Values.ca_policy_display_name)'; expected exactly one") }
    $state = [string] (Get-FleetProperty $pol[0] 'state')
    if ($state -cne [string] $ca.initial_state) { throw (New-Refusal 'fleet-policy-state' "the policy is '$state', not '$($ca.initial_state)'") }
    $sps = @(Get-FleetList -Client $Client -Url $urls.spsByName)
    if ($sps.Count -ne 1) { throw (New-Refusal 'fleet-policy-scope' "$($sps.Count) service principals named '$($Values.display_name)'; expected exactly one") }
    $targets = @(Get-FleetProperty (Get-FleetProperty (Get-FleetProperty $pol[0] 'conditions') 'clientApplications') 'includeServicePrincipals' | Where-Object { $null -ne $_ })
    if ($targets.Count -ne 1 -or [string] $targets[0] -cne [string] (Get-FleetProperty $sps[0] 'id')) {
        throw (New-Refusal 'fleet-policy-scope' "the policy targets $($targets.Count) service principal(s), not exactly the fleet-test identity")
    }
    $org = New-FleetOrganizationReader -Client $Client -Urls $urls
    $confirmed = Confirm-TypedTenant -Graph $org -Reader $Reader
    if ([string] $confirmed.tenant_id -cne [string] $Values.tenant_id) { throw (New-Refusal 'fleet-tenant-mismatch' 'Graph /organization is not the values file tenant') }
    $id = [string] (Get-FleetProperty $pol[0] 'id')
    $null = $Client.Invoke('PATCH', "$($urls.policies)/$id", ([ordered]@{ state = [string] $ca.enabled_state } | ConvertTo-Json -Compress))
    $after = [string] (Get-FleetProperty ($Client.Invoke('GET', "$($urls.policies)/$id", $null)) 'state')
    if ($after -cne [string] $ca.enabled_state) { throw (New-Refusal 'fleet-policy-not-enabled' "the policy reads back '$after' after the switch") }
    Write-StampLog "location policy: $after"
    return [ordered]@{ policy_state = $after }
}

function Invoke-FleetIdentityBootstrap {
    <#
      .SYNOPSIS
      Design v2 section 4, steps 1 to 6 and 8, under the operator's existing az sign-in. Steps: S2 notice; account
      check (before any request); read-only pre-checks; the resource group with the rehearsal tag; the J3 plan with
      -Profile fleet-test and the public certificate (app, principal, 4 grants, Contributor on the group, the custom
      role defined and assigned on the subscription); the named location and the report-only location policy; the
      section 2 read-back; counts. -EnableLocationPolicy is a separate run (Enable-FleetLocationPolicy).
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $ValuesPath, [string] $CertificatePath, [switch] $EnableLocationPolicy, [scriptblock] $Reader)
    $rules = Get-FleetIdentityRules
    Write-FleetSignInNotice -Rules $rules
    $v = Read-FleetIdentityValues -Path $ValuesPath -Rules $rules
    Assert-FleetAccount -Client $Client -Values $v | Out-Null
    if ($EnableLocationPolicy) { return (Enable-FleetLocationPolicy -Client $Client -Values $v -Rules $rules -Reader $Reader) }
    if ([string]::IsNullOrWhiteSpace($CertificatePath)) { throw (New-Refusal 'fleet-certificate-missing' 'pass -Certificate <path to the public .cer>') }
    $cert = Read-FleetPublicCertificate -Path $CertificatePath
    $urls = Get-FleetUrls -Values $v -Rules $rules

    Test-FleetPreChecks -Client $Client -Values $v -Rules $rules -Urls $urls | Out-Null

    $rgBody = [ordered]@{ location = [string] $v.location; tags = [ordered]@{ ([string] $rules.tag_key) = [string] $v.resource_group_name } }
    $null = $Client.Invoke('PUT', $urls.group, ($rgBody | ConvertTo-Json -Compress -Depth 5))
    Write-StampLog "created resource group $($v.resource_group_name) ($($v.location)), tagged $($rules.tag_key)=$($v.resource_group_name)"

    $plan = New-IdentityBootstrapPlan -DisplayName ([string] $v.display_name) -Certificate $cert -SubscriptionId ([string] $v.subscription_id) -ResourceGroupName ([string] $v.resource_group_name) -Profile ([string] $rules.permission_profile)
    $run = Invoke-IdentityBootstrapPlan -Plan $plan -Client $Client
    $app = $run.Results['application']
    $sp = $run.Results['servicePrincipal']
    $spId = [string] (Get-FleetProperty $sp 'id')
    Write-StampLog "bootstrap plan ($($rules.permission_profile)): $(@($run.Sent).Count) requests sent"

    $locBody = [ordered]@{
        '@odata.type' = '#microsoft.graph.ipNamedLocation'
        displayName   = [string] $v.named_location_name
        isTrusted     = $false
        ipRanges      = @([ordered]@{ '@odata.type' = '#microsoft.graph.iPv4CidrRange'; cidrAddress = [string] $v.egress_cidr })
    }
    $loc = $Client.Invoke('POST', $urls.namedLocations, ($locBody | ConvertTo-Json -Compress -Depth 5))
    $polBody = New-FleetPolicyBody -DisplayName ([string] $v.ca_policy_display_name) -ServicePrincipalId $spId -NamedLocationId ([string] (Get-FleetProperty $loc 'id')) -State ([string] $rules.conditional_access.initial_state)
    $pol = $Client.Invoke('POST', $urls.policies, ($polBody | ConvertTo-Json -Compress -Depth 6))

    $rb = Assert-FleetIdentityReadback -Client $Client -Values $v -Rules $rules -ServicePrincipalId $spId -ApplicationObjectId ([string] (Get-FleetProperty $app 'id')) -GraphServicePrincipalId ([string] (Get-FleetProperty $run.Results['graphServicePrincipal'] 'id'))
    $summary = [ordered]@{
        app_id            = [string] (Get-FleetProperty $app 'appId')
        sp_id             = $spId
        graph_roles       = $rb.graph_roles
        azure_assignments = $rb.azure_assignments
        secrets           = $rb.secrets
        certificates      = $rb.certificates
        certificate_expiry = $cert.NotAfter.ToUniversalTime().ToString('yyyy-MM-dd')
        policy_state      = [string] (Get-FleetProperty $pol 'state')
    }
    Write-StampLog "read-back: app id $($summary.app_id), sp id $spId, $($summary.graph_roles) Graph roles, $($summary.azure_assignments) Azure role assignments, $($summary.secrets) secrets, $($summary.certificates) certificate (expires $($summary.certificate_expiry)), location policy $($summary.policy_state)"
    Write-StampLog 'next: the section 7 proof as the identity through the wrapper, then this script again with -EnableLocationPolicy'
    return $summary
}

function New-FleetClock {
    $clock = [pscustomobject]@{}
    $clock | Add-Member -MemberType ScriptMethod -Name Now -Value { return (Get-Date).ToUniversalTime() }
    $clock | Add-Member -MemberType ScriptMethod -Name Sleep -Value { param([int] $Seconds) Start-Sleep -Seconds $Seconds }
    return $clock
}

function Wait-FleetCondition {
    # Polls $Test until it returns true or the cap passes; then refuses by name.
    param([Parameter(Mandatory)] $Clock, [Parameter(Mandatory)][scriptblock] $Test, [Parameter(Mandatory)][double] $Minutes, [Parameter(Mandatory)][int] $PollSeconds, [Parameter(Mandatory)][string] $Reason, [Parameter(Mandatory)][string] $What)
    $start = [datetime] $Clock.Now()
    while ($true) {
        if (& $Test) { return $true }
        if ((([datetime] $Clock.Now()) - $start).TotalMinutes -ge $Minutes) { throw (New-Refusal $Reason "$What after $Minutes minutes; run Remove-FleetIdentity.ps1 again") }
        $Clock.Sleep($PollSeconds)
    }
}

function Get-FleetInventory {
    # What exists now, by the values file's names (counts are the verify).
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Values, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)] $Urls)
    $apps = @(Get-FleetList -Client $Client -Url $Urls.appsByName)
    $sps = @(Get-FleetList -Client $Client -Url $Urls.spsByName)
    $customIds = @($Rules.custom_role_ids)
    $defs = @(foreach ($id in $customIds) {
            Get-FleetList -Client $Client -Url "$($Urls.roleDefinitions)?api-version=$($Urls.roleDefApi)&`$filter=type eq 'CustomRole'" | Where-Object { [string] (Get-FleetProperty $_ 'name') -ceq [string] $id }
        })
    $assign = @(foreach ($s in $sps) { Get-FleetRoleAssignments -Client $Client -Urls $Urls -PrincipalId ([string] (Get-FleetProperty $s 'id')) })
    return [ordered]@{
        apps        = $apps
        sps         = $sps
        policies    = @(Get-FleetPolicy -Client $Client -Values $Values -Urls $Urls)
        locations   = @(Get-FleetList -Client $Client -Url $Urls.namedLocations | Where-Object { [string] (Get-FleetProperty $_ 'displayName') -ceq [string] $Values.named_location_name })
        assignments = $assign
        roleDefs    = $defs
        groups      = @(Get-FleetList -Client $Client -Url $Urls.groups | Where-Object { [string] (Get-FleetProperty $_ 'name') -ieq [string] $Values.resource_group_name })
        deletedApps = @(Get-FleetList -Client $Client -Url $Urls.deletedApps)
        deletedSps  = @(Get-FleetList -Client $Client -Url $Urls.deletedSps)
    }
}

function Assert-FleetGroupOurs {
    # Design v2 section 5: the group is deleted only when it carries the rehearsal tag and holds no resource without
    # it (key data/avd.json rehearsal.tag_key, value the group's name). Refuses by name, before any delete.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Group, [Parameter(Mandatory)] $Values, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)] $Urls)
    $key = [string] $Rules.tag_key
    $rg = [string] $Values.resource_group_name
    if ([string] (Get-FleetProperty (Get-FleetProperty $Group 'tags') $key) -cne $rg) { throw (New-Refusal 'fleet-group-not-ours' "resource group '$rg' does not carry the tag $key=$rg; nothing was deleted") }
    $resources = @(Get-FleetList -Client $Client -Url $Urls.groupResources)
    $untagged = @($resources | Where-Object { [string] (Get-FleetProperty (Get-FleetProperty $_ 'tags') $key) -cne $rg })
    if ($untagged.Count -gt 0) {
        foreach ($u in $untagged) { Write-StampLog "  untagged: $(Get-FleetProperty $u 'type')" }
        throw (New-Refusal 'fleet-group-untagged-resources' "resource group '$rg' holds $($untagged.Count) resource(s) not tagged $key=$rg; nothing was deleted (run Stop-Rehearsal, or remove them yourself)")
    }
    return $resources.Count
}

function Remove-FleetIdentity {
    <#
      .SYNOPSIS
      Design v2 section 5, one command under the operator's sign-in: checks the group FIRST (refuses untagged
      resources before anything is deleted), then deletes the location policy, the named location, the role
      assignments, the custom role, the group (waits until gone), the service principal and the application, hard-
      deletes both from deletedItems, and verifies every count is 0.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $ValuesPath, $Clock)
    if ($null -eq $Clock) { $Clock = New-FleetClock }
    $rules = Get-FleetIdentityRules
    Write-FleetSignInNotice -Rules $rules
    $v = Read-FleetIdentityValues -Path $ValuesPath -Rules $rules
    Assert-FleetAccount -Client $Client -Values $v | Out-Null
    $prof = Get-IdentityProfile -Name ([string] $rules.permission_profile)
    $rules['custom_role_ids'] = @($prof.CustomRoles | ForEach-Object { [string] $_.id })
    $urls = Get-FleetUrls -Values $v -Rules $rules
    $poll = [int] $rules.poll_seconds

    $inv = Get-FleetInventory -Client $Client -Values $v -Rules $rules -Urls $urls
    if ($inv.apps.Count -gt 1 -or $inv.sps.Count -gt 1) { throw (New-Refusal 'fleet-identity-ambiguous' "$($inv.apps.Count) applications and $($inv.sps.Count) service principals carry the name; expected at most one each, nothing was deleted") }
    if ($inv.apps.Count -eq 1 -and $inv.sps.Count -eq 1 -and [string] (Get-FleetProperty $inv.sps[0] 'appId') -cne [string] (Get-FleetProperty $inv.apps[0] 'appId')) {
        throw (New-Refusal 'fleet-identity-ambiguous' 'the service principal with the name belongs to another application; nothing was deleted')
    }
    foreach ($g in $inv.groups) { Assert-FleetGroupOurs -Client $Client -Group $g -Values $v -Rules $rules -Urls $urls | Out-Null }

    foreach ($p in $inv.policies) { $null = $Client.Invoke('DELETE', "$($urls.policies)/$(Get-FleetProperty $p 'id')", $null) }
    foreach ($l in $inv.locations) { $null = $Client.Invoke('DELETE', "$($urls.namedLocations)/$(Get-FleetProperty $l 'id')", $null) }
    foreach ($a in $inv.assignments) { $null = $Client.Invoke('DELETE', "$script:FleetArm$(Get-FleetProperty $a 'id')?api-version=$($urls.roleAssignApi)", $null) }
    foreach ($d in $inv.roleDefs) { $null = $Client.Invoke('DELETE', "$($urls.roleDefinitions)/$(Get-FleetProperty $d 'name')?api-version=$($urls.roleDefApi)", $null) }
    foreach ($g in $inv.groups) {
        Assert-FleetGroupOurs -Client $Client -Group $g -Values $v -Rules $rules -Urls $urls | Out-Null   # again, right before the delete
        $null = $Client.Invoke('DELETE', $urls.group, $null)
        # The test block runs inside Wait-FleetCondition and sees $Client, $urls and $v through PowerShell's dynamic scope.
        Wait-FleetCondition -Clock $Clock -Minutes ([double] $rules.resource_group_delete_wait_minutes) -PollSeconds $poll -Reason 'fleet-group-delete-timeout' -What "resource group '$($v.resource_group_name)' still exists" -Test {
            @(Get-FleetList -Client $Client -Url $urls.groups | Where-Object { [string] (Get-FleetProperty $_ 'name') -ieq [string] $v.resource_group_name }).Count -eq 0
        } | Out-Null
    }
    $softDeleted = [System.Collections.Generic.List[string]]::new()
    foreach ($s in $inv.sps) { $id = [string] (Get-FleetProperty $s 'id'); $null = $Client.Invoke('DELETE', "$script:FleetGraph/servicePrincipals/$id", $null); $softDeleted.Add($id) }
    foreach ($a in $inv.apps) { $id = [string] (Get-FleetProperty $a 'id'); $null = $Client.Invoke('DELETE', "$script:FleetGraph/applications/$id", $null); $softDeleted.Add($id) }
    if ($softDeleted.Count -gt 0) {
        Wait-FleetCondition -Clock $Clock -Minutes ([double] $rules.deleted_items_wait_minutes) -PollSeconds $poll -Reason 'fleet-deleted-items-timeout' -What 'the deleted application and service principal are not in deletedItems yet' -Test {
            $seen = @(@(Get-FleetList -Client $Client -Url $urls.deletedApps) + @(Get-FleetList -Client $Client -Url $urls.deletedSps) | ForEach-Object { [string] (Get-FleetProperty $_ 'id') })
            @($softDeleted | Where-Object { $seen -cnotcontains $_ }).Count -eq 0
        } | Out-Null
    }
    foreach ($item in @(@(Get-FleetList -Client $Client -Url $urls.deletedSps) + @(Get-FleetList -Client $Client -Url $urls.deletedApps))) {
        $null = $Client.Invoke('DELETE', "$($urls.deletedItem)/$(Get-FleetProperty $item 'id')", $null)
    }

    $after = Get-FleetInventory -Client $Client -Values $v -Rules $rules -Urls $urls
    $counts = [ordered]@{}
    foreach ($k in 'policies', 'locations', 'assignments', 'roleDefs', 'groups', 'sps', 'apps', 'deletedSps', 'deletedApps') { $counts[$k] = @($after[$k]).Count }
    # Role assignments of an already-deleted principal cannot be listed by principal; the verify also lists by the
    # principal ids deleted in this run.
    foreach ($id in $softDeleted) { $counts['assignments'] += @(Get-FleetRoleAssignments -Client $Client -Urls $urls -PrincipalId $id).Count }
    Write-StampLog ("verify: " + (@($counts.Keys | ForEach-Object { "$_ $($counts[$_])" }) -join ', '))
    $left = @($counts.Keys | Where-Object { $counts[$_] -ne 0 })
    if ($left.Count -gt 0) { throw (New-Refusal 'fleet-remove-incomplete' "still present: $($left -join ', '); run Remove-FleetIdentity.ps1 again") }
    Write-StampLog 'removed: location policy, named location, role assignments, custom role, resource group, service principal, application (hard-deleted). On the key host: shred the PEM and remove the sudoers line.'
    return $counts
}
