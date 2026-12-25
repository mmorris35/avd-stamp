# stamp bootstrap and the plan-time identity check (J10; design v1m section 14 "Bootstrap", 18.1 D1). The verb creates, or
# finds, the ONE single-tenant app registration the stamp runs as, under the OPERATOR's delegated Azure CLI sign-in (the
# bootstrap client of lib/identity/BootstrapClient.ps1 on the one REST transport), with the signer data/bootstrap.json
# default_signer names unless the values file says otherwise (signers/Signer.ps1 Select-Signer holds the profile's signer
# rule). Order: the account guard (D1), the tenant id against the values file, one read of what the tenant and the subscription
# hold, the signer and its key (the one the app already carries, or a new one when there is no app), the resource providers, the
# stamp's empty resource group, the J3 plan (lib/identity/BootstrapPlan.ps1) with every held object standing in for its step, then the
# read-back; then (J10b, lib/identity/BootstrapState.ps1) the state group and account and the stamp-admin and device groups,
# all outside Terraform state. A second run sends 0 writes and says so. The plan-time check (stamp plan) refuses by name unless client_id
# resolves to exactly one app registration carrying the data display name AND the stamp signer's certificate.
#
# What this file reads, and who can edit it (rule 7):
#   data/bootstrap.json, data/identity-permissions.json, data/profiles.json   reviewed pull request only
#   the operator's values file (subscription_id, resource_group_name, signer, signer_thumbprint, client_id)   the operator
#   az account show / az account get-access-token   the operator's own CLI sign-in (lib/clients/AzCli.ps1, Tokens.ps1)
#   Graph /organization, /applications, /servicePrincipals; ARM roleAssignments   the tenant, under the operator's delegated token
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'BootstrapPlan.ps1')
. (Join-Path $PSScriptRoot 'BootstrapClient.ps1')
. (Join-Path $PSScriptRoot 'BootstrapState.ps1')
. (Join-Path $PSScriptRoot '..' 'clients' 'Graph.ps1')
. (Join-Path $PSScriptRoot 'Key.ps1')   # stamp key, and the status card's row about the stamp's own sign-in

$script:BootstrapGraph = 'https://graph.microsoft.com/v1.0'
$script:BootstrapArm = 'https://management.azure.com'
$script:BootstrapRoleAssignmentsApi = '2022-04-01'

function Get-BootstrapRules {
    $rules = Get-StampData 'bootstrap'
    foreach ($key in 'display_name', 'default_signer', 'permission_profile', 'readback') {
        if (-not $rules.ContainsKey($key) -or $null -eq $rules[$key] -or ($rules[$key] -is [string] -and [string]::IsNullOrWhiteSpace([string] $rules[$key]))) {
            throw (New-Refusal 'bootstrap-data-incomplete' "refused: data/bootstrap.json lacks '$key'")
        }
    }
    return $rules
}

function Get-BootstrapRequiredValue {
    param([Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][string] $Key)
    if (-not $V.ContainsKey($Key) -or [string]::IsNullOrWhiteSpace([string] $V[$Key])) {
        throw (New-Refusal 'values-missing-key' "refused: the values file has no '$Key': stamp bootstrap cannot run without it")
    }
    return [string] $V[$Key]
}

function New-BootstrapAccountReader {
    # Adapter: Assert-SignedInAccount (lib/gates/Gates.ps1) reads GetAccount(); here that is the bootstrap client's AccountShow()
    # (az account show under the operator's own sign-in), so the D1 guard is the same function for every verb.
    param([Parameter(Mandatory)] $Client)
    $o = [pscustomobject]@{ Client = $Client }
    $o | Add-Member -MemberType ScriptMethod -Name GetAccount -Value { return $this.Client.AccountShow() }
    return $o
}

function New-BootstrapOrganizationReader {
    # Adapter: Assert-ValuesTenant (lib/Confirm.ps1) reads GetOrganization(); here GET /organization under the operator's
    # delegated token, shaped by lib/clients/Graph.ps1 Get-OrganizationShape (tenant_id, default_domain).
    param([Parameter(Mandatory)] $Client)
    $o = [pscustomobject]@{ Client = $Client; Url = "$script:BootstrapGraph/organization?`$select=id,verifiedDomains" }
    $o | Add-Member -MemberType ScriptMethod -Name GetOrganization -Value {
        return (Get-OrganizationShape -Rows @($this.Client.List($this.Url)) -What 'GET /organization (operator)')
    }
    return $o
}

function Get-KeyCredentialThumbprints {
    # The SHA-1 thumbprints (hex, upper case) of an application's keyCredentials. Graph fills customKeyIdentifier with the
    # certificate's thumbprint and writes it as the 40 hex characters themselves (Learn: applications-how-to-add-certificate,
    # the existing credential in its sample), although the property is typed Binary; base64 of the 20 bytes is read too. It never
    # returns the private key; a row with neither shape is not counted. Callers wrap the result in @().
    param([AllowNull()] $Application)
    $out = @()
    foreach ($k in @(Get-LiveField $Application 'keyCredentials' | Where-Object { $null -ne $_ })) {
        $ident = [string] (Get-LiveField $k 'customKeyIdentifier')
        if ([string]::IsNullOrWhiteSpace($ident)) { continue }
        if ($ident -match '^[0-9A-Fa-f]{40}$') { $out += $ident.ToUpperInvariant(); continue }
        try { $bytes = [Convert]::FromBase64String($ident) } catch { continue }
        if ($bytes.Length -eq 20) { $out += [Convert]::ToHexString($bytes) }
    }
    return @($out)
}

function Find-StampApplications {
    # Every app registration carrying the display name, with its credential rows (counts only are ever logged). Callers wrap in @().
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $DisplayName)
    $url = "$script:BootstrapGraph/applications?`$filter=displayName eq '$(ConvertTo-ODataLiteral $DisplayName)'&`$select=id,appId,displayName,keyCredentials,passwordCredentials"
    return @($Client.List($url) | Where-Object { $null -ne $_ })
}

function Resolve-StampApplication {
    <#
      .SYNOPSIS
      EXACTLY ONE app registration carries the data display name, and its app id is the values file's client_id. Display
      names are not unique in Entra: zero or two-plus apps with the name refuse by name, as does a name match whose app id
      is not client_id. Returns the list row (its keyCredentials carry no key: never build a PATCH from it). Used by the
      plan-time check below and by stamp key (lib/identity/Key.ps1).
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $ClientId, [Parameter(Mandatory)][string] $DisplayName)
    $apps = @(Find-StampApplications -Client $Client -DisplayName $DisplayName)
    if ($apps.Count -eq 0) { throw (New-Refusal 'identity-app-missing' "refused: no app registration carries the stamp identity's display name (data/bootstrap.json display_name); run stamp bootstrap first") }
    if ($apps.Count -gt 1) { throw (New-Refusal 'identity-app-ambiguous' "refused: $($apps.Count) app registrations carry the stamp identity's display name; display names are not unique in Entra, and the stamp runs only when exactly one does") }
    $app = $apps[0]
    if ([string] (Get-LiveField $app 'appId') -ne $ClientId) { throw (New-Refusal 'identity-client-id-mismatch' "refused: the values file's client_id is not the app id of the one app registration carrying the stamp identity's display name; copy the client_id stamp bootstrap printed") }
    return $app
}

function Resolve-StampIdentity {
    <#
      .SYNOPSIS
      J10 check 2: client_id must resolve to EXACTLY ONE app registration that carries the data display name AND the stamp
      signer's certificate. Display names are not unique in Entra: zero or two-plus apps with the name refuse by name, as does
      a name match whose app id is not client_id or whose certificates do not include the signer's. The app may carry more
      certificates than this one (one for each computer, and two while a key is being renewed): this PC's is looked for among them.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $ClientId, [Parameter(Mandatory)][string] $Thumbprint, [Parameter(Mandatory)][string] $DisplayName)
    $app = Resolve-StampApplication -Client $Client -ClientId $ClientId -DisplayName $DisplayName
    $appId = [string] (Get-LiveField $app 'appId')
    $thumbs = @(Get-KeyCredentialThumbprints -Application $app)
    if ($thumbs -cnotcontains $Thumbprint.ToUpperInvariant()) { throw (New-Refusal 'identity-certificate-missing' "refused: the stamp identity's app registration carries $($thumbs.Count) certificate credential(s) and none is this machine's signer certificate; the key here is not the one stamp bootstrap uploaded. Run stamp key to give this computer a key of its own") }
    return [ordered]@{ app_id = $appId; object_id = [string] (Get-LiveField $app 'id'); certificates = $thumbs.Count; thumbprint = $Thumbprint.ToUpperInvariant() }
}

function Assert-StampIdentityResolves {
    # stamp plan, before the J7 gates: the identity the values file names is the one bootstrap made (Resolve-StampIdentity),
    # read under the operator's delegated sign-in (design section 1: the operator's own reads). The signer is the profile's
    # (lib/clients/Tokens.ps1 Get-StampSignerPair, the same lookup the token provider makes).
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback)
    $clientId = Get-LiveRequiredValue -Values $V -Key 'client_id'
    $pair = $Clients.signer.Pair($V, $false)
    $rules = Get-BootstrapRules
    $r = Resolve-StampIdentity -Client $Clients.bootstrap -ClientId $clientId -Thumbprint ([string] $pair.Info.Thumbprint) -DisplayName ([string] $rules.display_name)
    Write-StampLog "stamp identity: client_id resolves to exactly one app registration carrying the data display name and this signer's certificate ($($r.certificates) certificate credential(s))"
    $Readback.objects = @($Readback.objects) + @([ordered]@{ id = $r.app_id; type = 'application'; state = 'OK' })
    return $r
}

function Get-BootstrapExistingState {
    # One read of what the tenant holds for the display name, BEFORE any write: the app (0 or 1; 2+ refuses), its service
    # principal, the principal's Graph grants and its Azure role assignments. Nothing is created here.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $DisplayName, [Parameter(Mandatory)][string] $SubscriptionId)
    $apps = @(Find-StampApplications -Client $Client -DisplayName $DisplayName)
    if ($apps.Count -gt 1) { throw (New-Refusal 'bootstrap-app-ambiguous' "refused: $($apps.Count) app registrations already carry the stamp identity's display name; bootstrap creates or completes exactly one and never picks among several") }
    $state = [ordered]@{ application = $null; servicePrincipal = $null; grants = @(); roleAssignments = @() }
    if ($apps.Count -eq 0) { return $state }
    $state.application = $apps[0]
    $appId = [string] (Get-LiveField $apps[0] 'appId')
    $sps = @($Client.List("$script:BootstrapGraph/servicePrincipals?`$filter=appId eq '$(ConvertTo-ODataLiteral $appId)'&`$select=id,appId,displayName") | Where-Object { $null -ne $_ })
    if ($sps.Count -gt 1) { throw (New-Refusal 'bootstrap-sp-ambiguous' "refused: $($sps.Count) service principals carry the app id of the stamp identity's app registration") }
    if ($sps.Count -eq 0) { return $state }
    $state.servicePrincipal = $sps[0]
    $spId = [string] (Get-LiveField $sps[0] 'id')
    $state.grants = @($Client.List("$script:BootstrapGraph/servicePrincipals/$spId/appRoleAssignments") | Where-Object { $null -ne $_ })
    $state.roleAssignments = @($Client.List("$script:BootstrapArm/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleAssignments?api-version=$script:BootstrapRoleAssignmentsApi&`$filter=principalId eq '$(ConvertTo-ODataLiteral $spId)'") | Where-Object { $null -ne $_ })
    return $state
}

function Get-RoleAssignmentDefinitionId {
    param([Parameter(Mandatory)] $Assignment)
    return ([string] (Get-LiveField (Get-LiveField $Assignment 'properties') 'roleDefinitionId')).ToLowerInvariant()
}

function Resolve-BootstrapExistingStep {
    # The -Existing hook of Invoke-IdentityBootstrapPlan: the object the tenant already holds for a plan step, or $null (send it).
    param([Parameter(Mandatory)] $State, [Parameter(Mandatory)] $Step)
    $name = [string] $Step.SaveAs
    if ($name -ceq 'application') { return $State.application }
    if ($name -ceq 'servicePrincipal') { return $State.servicePrincipal }
    if ($name.StartsWith('grant:', [System.StringComparison]::Ordinal)) {
        $want = [string] $Step.Body.appRoleId
        $hit = @($State.grants | Where-Object { [string] (Get-LiveField $_ 'appRoleId') -eq $want })
        return $(if ($hit.Count -ge 1) { $hit[0] } else { $null })
    }
    if ($name.StartsWith('role:', [System.StringComparison]::Ordinal) -or $name.StartsWith('customRole:', [System.StringComparison]::Ordinal)) {
        $want = ([string] $Step.Body.properties.roleDefinitionId).ToLowerInvariant()
        $hit = @($State.roleAssignments | Where-Object { (Get-RoleAssignmentDefinitionId -Assignment $_) -eq $want })
        return $(if ($hit.Count -ge 1) { $hit[0] } else { $null })
    }
    if ($name.StartsWith('roleDefinition:', [System.StringComparison]::Ordinal)) {
        # The definition (PUT, create-or-update) is re-sent only when its assignment is missing.
        $defId = (([string] $Step.Url -split '\?')[0]).Replace($script:BootstrapArm, '').ToLowerInvariant()
        $hit = @($State.roleAssignments | Where-Object { (Get-RoleAssignmentDefinitionId -Assignment $_) -eq $defId })
        return $(if ($hit.Count -ge 1) { [pscustomobject]@{ id = $defId } } else { $null })
    }
    return $null
}

function Assert-BootstrapReadback {
    <#
      .SYNOPSIS
      After the plan: the app holds data/bootstrap.json readback.password_credentials secrets (0) and at least
      key_credentials_min certificates, among them this signer's; the display name is the data one; the service principal's
      Graph grants are EXACTLY the profile's rows, all on Microsoft Graph; its Azure role assignments are exactly the profile's
      roles on the resource group plus its custom roles on the subscription. Returns counts.
    #>
    param(
        [Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)] $SelectedProfile, [Parameter(Mandatory)][string] $Thumbprint,
        [Parameter(Mandatory)][string] $ApplicationObjectId, [Parameter(Mandatory)][string] $ServicePrincipalId, [Parameter(Mandatory)][string] $GraphServicePrincipalId,
        [Parameter(Mandatory)][string] $SubscriptionId, [Parameter(Mandatory)][string] $ResourceGroupName,
        # J10b: the one data-plane role the state step assigns to the principal on the state account (role id|scope), allowed here.
        [string[]] $AlsoAllowed = @()
    )
    $app = $Client.Invoke('GET', "$script:BootstrapGraph/applications/$ApplicationObjectId`?`$select=id,appId,displayName,passwordCredentials,keyCredentials", $null)
    $secrets = @(Get-LiveField $app 'passwordCredentials' | Where-Object { $null -ne $_ }).Count
    $certs = @(Get-KeyCredentialThumbprints -Application $app)
    if ($secrets -ne [int] $Rules.readback.password_credentials) { throw (New-Refusal 'bootstrap-readback-password' "refused: the application holds $secrets password credential(s); the stamp identity holds $($Rules.readback.password_credentials)") }
    if ($certs.Count -lt [int] $Rules.readback.key_credentials_min -or $certs -cnotcontains $Thumbprint.ToUpperInvariant()) { throw (New-Refusal 'bootstrap-readback-certificate' "refused: the application holds $($certs.Count) certificate credential(s) and this signer's is not among them") }
    if ([string] (Get-LiveField $app 'displayName') -cne [string] $Rules.display_name) { throw (New-Refusal 'bootstrap-readback-name' 'refused: the application read back does not carry the data display name') }

    $grants = @($Client.List("$script:BootstrapGraph/servicePrincipals/$ServicePrincipalId/appRoleAssignments") | Where-Object { $null -ne $_ })
    foreach ($g in $grants) {
        if ([string] (Get-LiveField $g 'resourceId') -cne $GraphServicePrincipalId) { throw (New-Refusal 'bootstrap-readback-graph-resource' "refused: app role $([string] (Get-LiveField $g 'appRoleId')) is granted on a resource other than Microsoft Graph") }
    }
    $got = @($grants | ForEach-Object { ([string] (Get-LiveField $_ 'appRoleId')).ToLowerInvariant() } | Sort-Object -Unique)
    $want = @($SelectedProfile.Graph | ForEach-Object { ([string] $_.id).ToLowerInvariant() } | Sort-Object -Unique)
    if (($got -join "`n") -cne ($want -join "`n") -or $got.Count -ne $grants.Count) { throw (New-Refusal 'bootstrap-readback-graph-set' "refused: the service principal holds $($grants.Count) Graph application permission(s); the profile names $($want.Count) and the sets differ") }

    $assignments = @($Client.List("$script:BootstrapArm/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleAssignments?api-version=$script:BootstrapRoleAssignmentsApi&`$filter=principalId eq '$(ConvertTo-ODataLiteral $ServicePrincipalId)'") | Where-Object { $null -ne $_ })
    $rgScope = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName".ToLowerInvariant()
    $subScope = "/subscriptions/$SubscriptionId".ToLowerInvariant()
    $allowed = @(
        foreach ($r in @($SelectedProfile.AzureRoles)) { "$(([string] $r.id).ToLowerInvariant())|$rgScope" }
        foreach ($c in @($SelectedProfile.CustomRoles)) { "$(([string] $c.id).ToLowerInvariant())|$subScope" }
        foreach ($x in $AlsoAllowed) { $x.ToLowerInvariant() }
    ) | Sort-Object -Unique
    $held = @(foreach ($a in $assignments) {
            $p = Get-LiveField $a 'properties'
            "$(((Get-RoleAssignmentDefinitionId -Assignment $a) -split '/')[-1])|$(([string] (Get-LiveField $p 'scope')).TrimEnd('/').ToLowerInvariant())"
        }) | Sort-Object -Unique
    if ((@($allowed) -join "`n") -cne (@($held) -join "`n") -or @($held).Count -ne $assignments.Count) { throw (New-Refusal 'bootstrap-readback-azure-roles' "refused: the service principal holds $($assignments.Count) Azure role assignment(s); the profile names $(@($allowed).Count) (resource group and subscription scopes, plus the state account's data role) and the sets differ") }
    return [ordered]@{ graph_roles = $grants.Count; azure_roles = $assignments.Count; secrets = $secrets; certificates = $certs.Count }
}

function Get-BootstrapSignerPair {
    # The signer and its key for this run. No app yet: a new key (or the values file's thumbprint). An app that exists: the key
    # whose certificate it carries, found on this machine, or a named refusal; a second certificate is never made or added.
    param([Parameter(Mandatory)] $Signer, [Parameter(Mandatory)][hashtable] $V, [AllowNull()] $Application)
    if ($null -eq $Application) { return $Signer.Pair($V, $true, @()) }
    $held = @(Get-KeyCredentialThumbprints -Application $Application)
    $why = "the app registration holds $($held.Count) certificate credential(s)"
    if ($held.Count -gt 0) {
        try {
            $pair = $Signer.Pair($V, $false, $held)
            if ($held -contains [string] $pair.Info.Thumbprint) { return $pair }
            $why += ' and the values file''s signer_thumbprint is not one of them'
        } catch { $why += "; $($_.Exception.GetBaseException().Message)" }
    }
    throw (New-Refusal 'bootstrap-certificate-missing' "refused: the app registration carrying the stamp identity's display name cannot be used from this machine: $why. Run bootstrap on the machine and account that made it, or run stamp key to give this computer a key of its own. Bootstrap itself never adds a second certificate")
}

function Get-OperatorDesktopUser {
    # A1: the signed-in operator as the desktop's user (GET /me?$select=id,userPrincipalName), read only when one of the two
    # values keys is blank. A guest (the data marker in userPrincipalName) is refused by name: a guest cannot be the
    # desktop's assigned user. Returns the two keys to write, or an empty set when both are already filled.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][hashtable] $V)
    $rules = (Get-StampData 'avd').connect_access.desktop_user
    $idKey = [string] $rules.object_id_values_key; $upnKey = [string] $rules.upn_values_key
    $out = [ordered]@{}
    $blank = @($idKey, $upnKey | Where-Object { -not $V.ContainsKey($_) -or [string]::IsNullOrWhiteSpace([string] $V[$_]) })
    if ($blank.Count -eq 0) { return $out }
    $me = $Client.Invoke('GET', "$script:BootstrapGraph/me?`$select=id,userPrincipalName", $null)
    $id = [string] (Get-LiveField $me 'id'); $upn = [string] (Get-LiveField $me 'userPrincipalName')
    if (-not (Test-Guid $id) -or [string]::IsNullOrWhiteSpace($upn)) { throw (New-Refusal 'bootstrap-operator-unreadable' 'refused: GET /me returned no object id or no user name for the signed-in operator') }
    if ($upn.ToUpperInvariant().Contains(([string] $rules.guest_marker).ToUpperInvariant())) {
        throw (New-Refusal 'desktop-user-guest' "refused: the signed-in operator is a guest in this tenant, and a guest cannot be the desktop's user. Put a member user's object id and user name into the values file as $idKey and $upnKey, then run stamp bootstrap again")
    }
    if ($blank -contains $idKey) { $out[$idKey] = $id }
    if ($blank -contains $upnKey) { $out[$upnKey] = $upn }
    return $out
}

function Find-AvdServicePrincipal {
    # A1: the Azure Virtual Desktop service principal, by the app id in data/avd.json. It appears in the tenant after the
    # Microsoft.DesktopVirtualization provider is registered, so none is polled for to the data cap. Exactly one, or a named refusal.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Clock)
    $rules = (Get-StampData 'avd').connect_access.avd_service_principal
    $url = "$script:BootstrapGraph/servicePrincipals?`$filter=appId eq '$(ConvertTo-ODataLiteral ([string] $rules.app_id))'&`$select=id,appId"
    for ($i = 1; ; $i++) {
        $sps = @($Client.List($url) | Where-Object { $null -ne $_ })
        if ($sps.Count -gt 1) { throw (New-Refusal 'avd-service-principal-ambiguous' "refused: $($sps.Count) service principals carry the Azure Virtual Desktop app id; exactly one is expected") }
        if ($sps.Count -eq 1) {
            $id = [string] (Get-LiveField $sps[0] 'id')
            if (-not (Test-Guid $id)) { throw (New-Refusal 'avd-service-principal-missing' 'refused: the Azure Virtual Desktop service principal was returned without an object id') }
            return $id
        }
        if ($i -ge [int] $rules.poll.attempts) { throw (New-Refusal 'avd-service-principal-missing' "refused: the Azure Virtual Desktop service principal is not in this tenant after $i read(s). It appears after the Microsoft.DesktopVirtualization resource provider is registered; run stamp bootstrap again in a few minutes") }
        Write-StampLog "Azure Virtual Desktop service principal: not in the tenant yet ($i of $($rules.poll.attempts))"
        $Clock.Sleep([int] $rules.poll.wait_seconds)
    }
}

function Invoke-StampBootstrap {
    <#
      .SYNOPSIS
      The verb. Account guard, tenant check, the reads, the operator's role check (N1), the signer, the resource providers, the
      stamp's resource group, the identity plan with held objects standing in, the state location (check 1), the groups (check
      2), the read-back; prints every id and writes it into the values file (check 3). It asks nothing. Idempotent, also after
      a run that stopped half way: a second run completes what is missing, and a third sends 0 writes and says so.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback)
    $rules = Get-BootstrapRules
    $client = $Clients.bootstrap
    $displayName = [string] $rules.display_name
    $subscriptionId = Get-BootstrapRequiredValue -V $V -Key 'subscription_id'
    $resourceGroup = Get-BootstrapRequiredValue -V $V -Key 'resource_group_name'
    $stateGroup = Get-BootstrapRequiredValue -V $V -Key ([string] $rules.state.values_keys.resource_group)
    Assert-StateOutsideStamp -V $V | Out-Null                                                     # 1b, a values check: before anything
    Assert-SettingsReviewed -V $V -Now $Clients.clock.Today() -NoQuestion | Out-Null                # it gives the stamp its rights: a changed setting refuses

    Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $client) -V $V | Out-Null   # design 18.1 D1, under the operator's sign-in
    $tenant = Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $client) -TenantId ([string] $V['tenant_id'])   # before any write (and before any key is made)
    $Readback.tenant_id = $tenant.tenant_id

    $bootstrapExistingState = Get-BootstrapExistingState -Client $client -DisplayName $displayName -SubscriptionId $subscriptionId
    if ($null -ne $bootstrapExistingState.application) {
        $heldAppId = [string] (Get-LiveField $bootstrapExistingState.application 'appId')
        if ($V.ContainsKey('client_id') -and -not [string]::IsNullOrWhiteSpace([string] $V['client_id']) -and [string] $V['client_id'] -ne $heldAppId) {
            throw (New-Refusal 'bootstrap-client-id-mismatch' "refused: the values file's client_id is not the app id of the app registration carrying the stamp identity's display name; copy the client_id bootstrap prints, or remove the key")
        }
        Write-StampLog 'bootstrap: 1 app registration carries the display name; only what is missing is created'
    }
    else { Write-StampLog 'bootstrap: no app registration carries the display name; the identity is created' }

    # N1 (J10b): before ANY write, the operator can make the role assignments the plan and the state step need.
    $operatorId = Get-OperatorObjectId -Client $client
    Assert-OperatorCanAssignRoles -Client $client -Rules $rules -SubscriptionId $subscriptionId -StateResourceGroup $stateGroup -OperatorId $operatorId | Out-Null
    # J10b checks 1 and 2, the reads (lib/identity/BootstrapState.ps1): what the state location and the groups hold, every
    # refusal they can raise (an account that differs, one outside the state group, a duplicated group name) BEFORE any write.
    $stateSnapshot = Read-StateLocation -Client $client -Rules $rules -V $V -SubscriptionId $subscriptionId
    $groupSnapshot = Find-StampGroups -Client $client -Rules $rules -OperatorId $operatorId
    $missingProviders = @(Read-ResourceProviders -Client $client -Rules $rules -SubscriptionId $subscriptionId)
    # A1: the desktop's user (the signed-in operator, only when the keys are blank). A guest refuses here, before any write.
    $desktopUser = Get-OperatorDesktopUser -Client $client -V $V

    # The key, after every read that can refuse: the one an existing app already carries, or a new one when there is no app.
    $pair = Get-BootstrapSignerPair -Signer $Clients.signer -V $V -Application $bootstrapExistingState.application
    $thumbprint = ([string] $pair.Info.Thumbprint).ToUpperInvariant()
    Write-StampLog "signer: $($pair.Signer.Name); certificate $thumbprint, valid from $($pair.Info.Certificate.NotBefore.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')), expires $(([datetime] $pair.Info.NotAfter).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))"

    $providerWrites = Complete-ResourceProviders -Client $client -Clock $Clients.clock -Rules $rules -Missing $missingProviders -SubscriptionId $subscriptionId
    $stampGroupWrites = Complete-StampResourceGroup -Client $client -Rules $rules -Snapshot $stateSnapshot -SubscriptionId $subscriptionId -Readback $Readback

    $plan = New-IdentityBootstrapPlan -DisplayName $displayName -Certificate $pair.Info.Certificate -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroup -PermissionProfile ([string] $rules.permission_profile)
    $run = Invoke-IdentityBootstrapPlan -Plan $plan -Client $client -Existing { param($Step) Resolve-BootstrapExistingStep -State $bootstrapExistingState -Step $Step }
    # Writes are what change the tenant; the plan's one read (the Microsoft Graph service principal) is sent on every run.
    $identityWrites = @($run.Sent | Where-Object { [string] $_.Method -cne 'GET' }).Count
    $reads = @($run.Sent).Count - $identityWrites
    $kept = @($run.Kept).Count
    $app = $run.Results['application']
    $sp = $run.Results['servicePrincipal']
    $appId = [string] (Get-LiveField $app 'appId')
    $appObjectId = [string] (Get-LiveField $app 'id')
    $spId = [string] (Get-LiveField $sp 'id')
    $graphSpId = [string] (Get-LiveField $run.Results['graphServicePrincipal'] 'id')
    $sentNames = @($run.Sent | ForEach-Object { [string] $_.SaveAs })

    # J10b checks 1 and 2, the writes: the state location completed (the service principal now exists for its data role), then the groups.
    $state = Complete-StateLocation -Client $client -Clock $Clients.clock -Rules $rules -Snapshot $stateSnapshot -SubscriptionId $subscriptionId -StampPrincipalId $spId -OperatorId $operatorId -Readback $Readback
    $groups = Complete-StampGroups -Client $client -Snapshot $groupSnapshot -OperatorId $operatorId -Readback $Readback
    $writes = [int] $providerWrites + [int] $stampGroupWrites + $identityWrites + [int] $state.writes + [int] $groups.writes

    $selected = Get-IdentityProfile -Name ([string] $rules.permission_profile)
    $stateAccountScope = "/subscriptions/$subscriptionId/resourcegroups/$($state.resource_group)/providers/Microsoft.Storage/storageAccounts/$($state.account)"
    $rb = Assert-BootstrapReadback -Client $client -Rules $rules -SelectedProfile $selected -Thumbprint $thumbprint -ApplicationObjectId $appObjectId -ServicePrincipalId $spId -GraphServicePrincipalId $graphSpId -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroup -AlsoAllowed @("$($rules.state.data_role.id)|$stateAccountScope")
    $Readback.counts.bootstrap_writes_sent = $writes
    $Readback.counts.bootstrap_steps_held = $kept
    $Readback.counts.identity_graph_roles = [int] $rb.graph_roles
    $Readback.counts.identity_azure_roles = [int] $rb.azure_roles
    $Readback.counts.identity_secrets = [int] $rb.secrets
    $Readback.counts.identity_certificates = [int] $rb.certificates
    $Readback.objects = @($Readback.objects) + @(
        [ordered]@{ id = $appId; type = 'application'; state = $(if ($sentNames -ccontains 'application') { 'created' } else { 'OK' }) },
        [ordered]@{ id = $spId; type = 'servicePrincipal'; state = $(if ($sentNames -ccontains 'servicePrincipal') { 'created' } else { 'OK' }) }
    )
    Write-StampLog "bootstrap: $writes write(s) sent ($reads read(s) in the identity plan; providers $providerWrites, stamp group $stampGroupWrites, identity $identityWrites, state $($state.writes), groups $($groups.writes)), $kept identity step(s) already in place$(if ($writes -eq 0) { '; no change' })"
    Write-StampLog "read-back: $($rb.graph_roles) Graph application permission(s) (the profile's, exactly), $($rb.azure_roles) Azure role assignment(s), $($rb.secrets) secret(s), $($rb.certificates) certificate(s), signer $($pair.Signer.Name)"
    # Check 3: every id the later verbs need, in one block, and written into the values file where its key is blank.
    $ids = [ordered]@{ client_id = $appId; signer_thumbprint = $thumbprint; operator_user_object_id = $operatorId }
    foreach ($k in @($groups.ids.Keys)) { $ids[$k] = [string] $groups.ids[$k] }
    Write-StampLog 'values file: the ids'
    foreach ($k in @($ids.Keys)) { Write-StampLog "$k`: $($ids[$k])" }
    Write-StampLog "$($rules.groups.emergency_values_key): from $($rules.groups.emergency_from), not bootstrap"
    Write-StampLog "$($rules.state.values_keys.resource_group): $($state.resource_group) (as given); $($rules.state.values_keys.account): $($state.account) (as given)"
    # A1: what a connection needs, written with the ids above in ONE write of the values file. The keys are named in the
    # log, never their values (a user name is one of them). A service principal that cannot be found refuses by name, after
    # everything that was found has been written.
    $connectKeys = [ordered]@{}
    foreach ($k in @($desktopUser.Keys)) { $connectKeys[$k] = [string] $desktopUser[$k] }
    $avdKey = [string] (Get-StampData 'avd').connect_access.avd_service_principal.values_key
    $avdRefusal = $null
    if (-not $V.ContainsKey($avdKey) -or [string]::IsNullOrWhiteSpace([string] $V[$avdKey])) {
        try { $connectKeys[$avdKey] = Find-AvdServicePrincipal -Client $client -Clock $Clients.clock } catch [StampRefusal] { $avdRefusal = $_.Exception }
    }
    if ($connectKeys.Count -gt 0) { Write-StampLog "values file: connect keys found: $(@($connectKeys.Keys) -join ', ') (values not shown)" }
    else { Write-StampLog 'values file: the connect keys are already filled' }
    foreach ($k in @($connectKeys.Keys)) { $ids[$k] = [string] $connectKeys[$k] }
    Update-ValuesFile -V $V -Ids $ids
    if ($null -ne $avdRefusal) { throw $avdRefusal }
    # A6: encryption at host. Last, and never a reason to fail: the identity, the state location and the groups are done.
    $feature = Complete-EncryptionAtHostFeature -Client $client -Clock $Clients.clock -Rules $rules -SubscriptionId $subscriptionId -StateDir (Resolve-PriorRecordsDir -Dir ([string] $V.state_dir))
    $Readback.counts.bootstrap_writes_sent = $writes + [int] $feature.writes
    return [ordered]@{ client_id = $appId; writes_sent = $writes + [int] $feature.writes; steps_held = $kept; group_ids = $groups.ids; state = $state; encryption_at_host_registered = [bool] $feature.registered }
}
