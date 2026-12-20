# stamp bootstrap, the identity part (design v1k section 14 "Bootstrap"): the ordered request set that creates ONE
# single-tenant app registration with ONE certificate credential and NO password credential, its service principal,
# the application-permission grants from data/identity-permissions.json, and the resource-group role assignments.
# This file builds and executes the plan against a client object; it makes no call itself. The live client is a
# later job; tests use tests/pester/fakes/IdentityGraph.ps1.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'IdentityPermissions.ps1')

$script:GraphBase = 'https://graph.microsoft.com/v1.0'
$script:ArmBase = 'https://management.azure.com'
$script:ArmRoleAssignmentsApi = '2022-04-01'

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
        [string] $PermissionsPath
    )
    if ($SubscriptionId -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { throw "refused: subscription-id-shape: '$SubscriptionId' is not a lowercase GUID" }
    if ($ResourceGroupName -notmatch '^[-\w\.\(\)]{1,90}$') { throw "refused: resource-group-shape: '$ResourceGroupName'" }
    if ([string]::IsNullOrWhiteSpace($DisplayName)) { throw 'refused: display-name-empty' }
    $perms = Get-IdentityPermissions -Path $PermissionsPath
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
                resourceAccess = @(foreach ($p in @($perms.graph_application_permissions)) { [ordered]@{ id = [string] $p.id; type = 'Role' } })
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
    foreach ($p in @($perms.graph_application_permissions)) {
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
    foreach ($r in @($perms.azure_roles)) {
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

function Invoke-IdentityBootstrapPlan {
    <#
      .SYNOPSIS
      Runs the plan's steps in order through a client with Invoke(method, url, bodyJson) and returns the
      per-step responses keyed by SaveAs. The client decides whether that is a fake or, in a later job, live.
    #>
    param([Parameter(Mandatory)] $Plan, [Parameter(Mandatory)] $Client)
    $results = @{}
    $sent = [System.Collections.Generic.List[object]]::new()
    foreach ($step in $Plan.Steps) {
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
    [pscustomobject]@{ Results = $results; Sent = @($sent) }
}
