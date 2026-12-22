# stamp bootstrap, the identity part (design v1k section 14 "Bootstrap"): the ordered request set that creates ONE
# single-tenant app registration with ONE certificate credential and NO password credential, its service principal,
# the application-permission grants from data/identity-permissions.json, and the resource-group role assignments.
# This file builds and executes the plan against a client object; it makes no call itself. The live client is
# lib/identity/BootstrapClient.ps1 (the one REST transport under the operator's own sign-in); tests use tests/pester/fakes/IdentityGraph.ps1.
# Fleet identity design v2 section 1: the plan takes a permission PROFILE from data (default 'product', unchanged);
# 'fleet-test' adds a subscription-scope custom role (section 2). There is no second bootstrap path.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'IdentityPermissions.ps1')

$script:GraphBase = 'https://graph.microsoft.com/v1.0'
$script:ArmBase = 'https://management.azure.com'
$script:ArmRoleAssignmentsApi = '2022-04-01'
# Role Definitions - Create Or Update (PUT .../providers/Microsoft.Authorization/roleDefinitions/{id}):
# https://learn.microsoft.com/en-us/rest/api/authorization/role-definitions/create-or-update
$script:ArmRoleDefinitionsApi = '2022-04-01'

function New-IdentityBootstrapPlan {
    <#
      .SYNOPSIS
      Builds the request set. Values that only exist after a request (ids) are {{saveAs.property}} placeholders,
      resolved by Invoke-IdentityBootstrapPlan from the earlier responses.
    #>
    param(
        [Parameter(Mandatory)][string] $DisplayName,
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate,
        [Parameter(Mandatory)][string] $SubscriptionId,
        [Parameter(Mandatory)][string] $ResourceGroupName,
        [string] $PermissionsPath,
        # Fleet identity design v2 section 1: which profile in data/identity-permissions.json "profiles" to build.
        [Alias('Profile')][string] $PermissionProfile = 'product'
    )
    if ($SubscriptionId -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { throw "refused: subscription-id-shape: '$SubscriptionId' is not a lowercase GUID" }
    if ($ResourceGroupName -notmatch '^[-\w\.\(\)]{1,90}$') { throw "refused: resource-group-shape: '$ResourceGroupName'" }
    if ([string]::IsNullOrWhiteSpace($DisplayName)) { throw 'refused: display-name-empty' }
    $perms = Get-IdentityPermissions -Path $PermissionsPath
    $selected = Get-IdentityProfile -Name $PermissionProfile -Data $perms
    $graphAppId = [string] $perms.graph_resource_app_id
    $steps = [System.Collections.Generic.List[object]]::new()

    $steps.Add([pscustomobject]@{
        Purpose = 'Find the Microsoft Graph service principal in this tenant (the resource of every app role grant)'
        Method  = 'GET'
        Url     = "$script:GraphBase/servicePrincipals?`$filter=appId eq '$graphAppId'&`$select=id,appId"
        Body    = $null
        SaveAs  = 'graphServicePrincipal'
        Take    = 'first'
    })

    $application = [ordered]@{
        displayName                      = $DisplayName
        signInAudience                   = 'AzureADMyOrg'
        keyCredentials                   = @(
            [ordered]@{
                type        = 'AsymmetricX509Cert'
                usage       = 'Verify'
                key         = [Convert]::ToBase64String($Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert))
                displayName = "stamp signer $($Certificate.Thumbprint)"
                startDateTime = $Certificate.NotBefore.ToUniversalTime().ToString('o')
                endDateTime   = $Certificate.NotAfter.ToUniversalTime().ToString('o')
            }
        )
        passwordCredentials              = @()
        requiredResourceAccess           = @(
            [ordered]@{
                resourceAppId  = $graphAppId
                resourceAccess = @(foreach ($p in @($selected.Graph)) { [ordered]@{ id = [string] $p.id; type = 'Role' } })
            }
        )
        # App instance property lock (section 14): credentials cannot be added by someone with app-owner rights only.
        servicePrincipalLockConfiguration = [ordered]@{ isEnabled = $true; allProperties = $true }
    }
    $steps.Add([pscustomobject]@{
        Purpose = 'Create the single-tenant app registration with one certificate credential and no password credential'
        Method  = 'POST'
        Url     = "$script:GraphBase/applications"
        Body    = $application
        SaveAs  = 'application'
        Take    = $null
    })
    $steps.Add([pscustomobject]@{
        Purpose = 'Create the service principal for the app registration'
        Method  = 'POST'
        Url     = "$script:GraphBase/servicePrincipals"
        Body    = [ordered]@{ appId = '{{application.appId}}'; accountEnabled = $true }
        SaveAs  = 'servicePrincipal'
        Take    = $null
    })
    foreach ($p in @($selected.Graph)) {
        $steps.Add([pscustomobject]@{
            Purpose = "Grant application permission $($p.name) (admin consent as an app role assignment)"
            Method  = 'POST'
            Url     = "$script:GraphBase/servicePrincipals/{{servicePrincipal.id}}/appRoleAssignments"
            Body    = [ordered]@{ principalId = '{{servicePrincipal.id}}'; resourceId = '{{graphServicePrincipal.id}}'; appRoleId = [string] $p.id }
            SaveAs  = "grant:$($p.name)"
            Take    = $null
        })
    }
    $rgScope = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName"
    foreach ($r in @($selected.AzureRoles)) {
        $properties = [ordered]@{
            roleDefinitionId = "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleDefinitions/$($r.id)"
            principalId      = '{{servicePrincipal.id}}'
            principalType    = 'ServicePrincipal'
        }
        if ($r.PSObject.Properties['constrained_role_ids']) {
            $ids = @($r.constrained_role_ids | ForEach-Object { [string] $_ }) -join ', '
            $properties['condition'] = ([string] $perms.rbac_condition.template).Replace('ROLE_IDS', $ids)
            $properties['conditionVersion'] = [string] $perms.rbac_condition.version
        }
        $steps.Add([pscustomobject]@{
            Purpose = "Assign $($r.name) on the resource group"
            Method  = 'PUT'
            Url     = "$script:ArmBase$rgScope/providers/Microsoft.Authorization/roleAssignments/{{newGuid}}?api-version=$script:ArmRoleAssignmentsApi"
            Body    = [ordered]@{ properties = $properties }
            SaveAs  = "role:$($r.name)"
            Take    = $null
        })
    }
    # Fleet identity design v2 section 2 (S1): each custom role of the profile is defined at subscription scope with
    # its fixed id from data, assignable at that subscription only, then assigned there to the new principal.
    # Role Definitions - Create Or Update: https://learn.microsoft.com/en-us/rest/api/authorization/role-definitions/create-or-update
    # Role Assignments - Create: https://learn.microsoft.com/en-us/rest/api/authorization/role-assignments/create
    $subScope = "/subscriptions/$SubscriptionId"
    foreach ($c in @($selected.CustomRoles)) {
        $definitionId = "$subScope/providers/Microsoft.Authorization/roleDefinitions/$($c.id)"
        $steps.Add([pscustomobject]@{
            Purpose = "Define the custom role $($c.name) at subscription scope"
            Method  = 'PUT'
            Url     = "$script:ArmBase$definitionId`?api-version=$script:ArmRoleDefinitionsApi"
            Body    = [ordered]@{
                properties = [ordered]@{
                    roleName         = [string] $c.name
                    description      = [string] $c.reason
                    type             = 'CustomRole'
                    permissions      = @([ordered]@{ actions = @($c.actions | ForEach-Object { [string] $_ }); notActions = @() })
                    assignableScopes = @($subScope)
                }
            }
            SaveAs  = "roleDefinition:$($c.name)"
            Take    = $null
        })
        $steps.Add([pscustomobject]@{
            Purpose = "Assign the custom role $($c.name) on the subscription"
            Method  = 'PUT'
            Url     = "$script:ArmBase$subScope/providers/Microsoft.Authorization/roleAssignments/{{newGuid}}?api-version=$script:ArmRoleAssignmentsApi"
            Body    = [ordered]@{ properties = [ordered]@{ roleDefinitionId = $definitionId; principalId = '{{servicePrincipal.id}}'; principalType = 'ServicePrincipal' } }
            SaveAs  = "customRole:$($c.name)"
            Take    = $null
        })
    }
    [pscustomobject]@{
        DisplayName       = $DisplayName
        SubscriptionId    = $SubscriptionId
        ResourceGroupName = $ResourceGroupName
        ResourceGroupScope = $rgScope
        Steps             = @($steps)
    }
}

function Resolve-PlanPlaceholders {
    # $Results is read inside the match evaluator below (dynamic scope); the analyzer cannot see that.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Results')]
    param([Parameter(Mandatory)][string] $Text, [Parameter(Mandatory)][hashtable] $Results)
    [regex]::Replace($Text, '\{\{([A-Za-z]+)(?:\.([A-Za-z]+))?\}\}', {
        param($m)
        $name = $m.Groups[1].Value
        if ($name -eq 'newGuid') { return [guid]::NewGuid().ToString() }
        if (-not $Results.ContainsKey($name)) { throw "bootstrap: placeholder '$($m.Value)' refers to a step that has not run" }
        $value = $Results[$name]
        $prop = $m.Groups[2].Value
        if ($prop) {
            if (-not $value.PSObject.Properties[$prop]) { throw "bootstrap: response for '$name' has no '$prop'" }
            $value = $value.$prop
        }
        [string] $value
    })
}

function Assert-IdentityPlanNoPassword {
    # Section 14 and fleet identity design v2 section 1: the identity holds a certificate credential only. Refuses,
    # before any request is sent, a plan with an addPassword step, a non-empty passwordCredentials or any secret field.
    param([Parameter(Mandatory)] $Plan)
    foreach ($step in @($Plan.Steps)) {
        if ([string] $step.Url -match '(?i)addPassword|passwordCredentials') {
            throw "refused: plan-password-credential: step '$($step.Purpose)' calls $($step.Url); the identity never holds a password credential"
        }
        if ($null -ne $step.Body) {
            $json = $step.Body | ConvertTo-Json -Depth 10 -Compress
            if ($json -match '"passwordCredentials":\[(?!\])' -or $json -match '(?i)"(secretText|password|clientSecret|client_secret)"\s*:') {
                throw "refused: plan-password-credential: step '$($step.Purpose)' carries a password credential or secret; the identity never holds one"
            }
        }
    }
}

function Invoke-IdentityBootstrapPlan {
    <#
      .SYNOPSIS
      Runs the plan's steps in order through a client with Invoke(method, url, bodyJson) and returns the
      per-step responses keyed by SaveAs (Results), the requests sent (Sent) and the steps a held object stood in for
      (Kept, see -Existing). The client decides whether that is a fake or the live one (lib/identity/BootstrapClient.ps1).
    #>
    param([Parameter(Mandatory)] $Plan, [Parameter(Mandatory)] $Client, [scriptblock] $Existing)
    Assert-IdentityPlanNoPassword -Plan $Plan
    $results = @{}
    $sent = [System.Collections.Generic.List[object]]::new()
    $kept = [System.Collections.Generic.List[object]]::new()
    foreach ($step in $Plan.Steps) {
        if ($Existing) {
            # J10 (stamp bootstrap is idempotent): -Existing answers, for a step, the object the tenant already holds (found by
            # a read before the plan runs) or $null. A held object stands in for the step's response and the request is not sent.
            $held = & $Existing $step
            if ($null -ne $held) {
                $results[$step.SaveAs] = $held
                $kept.Add([pscustomobject]@{ Purpose = $step.Purpose; SaveAs = $step.SaveAs })
                continue
            }
        }
        $url = Resolve-PlanPlaceholders -Text $step.Url -Results $results
        $bodyJson = $null
        if ($null -ne $step.Body) {
            $bodyJson = Resolve-PlanPlaceholders -Text ($step.Body | ConvertTo-Json -Depth 10 -Compress) -Results $results
        }
        $response = $Client.Invoke($step.Method, $url, $bodyJson)
        if ($step.Take -eq 'first') {
            if (-not $response.PSObject.Properties['value'] -or @($response.value).Count -lt 1) { throw "bootstrap: '$($step.Purpose)' returned no value" }
            $response = @($response.value)[0]
        }
        $results[$step.SaveAs] = $response
        $sent.Add([pscustomobject]@{ Purpose = $step.Purpose; Method = $step.Method; Url = $url; BodyJson = $bodyJson; SaveAs = $step.SaveAs })
    }
    [pscustomobject]@{ Results = $results; Sent = @($sent); Kept = @($kept) }
}
