# Frozen copy of New-IdentityBootstrapPlan as merged at 32d56b0 (before permission profiles), with its data file
# tests/pester/fixtures/identity-permissions.32d56b0.json. Only change: the base URLs are locals instead of script
# variables, and the data file is read without the (newer) validator. BootstrapPlan.Tests.ps1 compares the plan this
# builds with today's New-IdentityBootstrapPlan -Profile product, byte for byte (fleet identity design v2 section 1:
# "product (today's rows, unchanged)"). Never edit this file to make that test pass.
Set-StrictMode -Version Latest

function New-IdentityBootstrapPlan32d56b0 {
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
        [Parameter(Mandatory)][string] $PermissionsPath
    )
    if ($SubscriptionId -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { throw "refused: subscription-id-shape: '$SubscriptionId' is not a lowercase GUID" }
    if ($ResourceGroupName -notmatch '^[-\w\.\(\)]{1,90}$') { throw "refused: resource-group-shape: '$ResourceGroupName'" }
    if ([string]::IsNullOrWhiteSpace($DisplayName)) { throw 'refused: display-name-empty' }
    $perms = Get-Content -LiteralPath $PermissionsPath -Raw | ConvertFrom-Json   # the frozen data file, read as it was
    $GraphBase = 'https://graph.microsoft.com/v1.0'
    $ArmBase = 'https://management.azure.com'
    $ArmRoleAssignmentsApi = '2022-04-01'
    $graphAppId = [string] $perms.graph_resource_app_id
    $steps = [System.Collections.Generic.List[object]]::new()

    $steps.Add([pscustomobject]@{
        Purpose = 'Find the Microsoft Graph service principal in this tenant (the resource of every app role grant)'
        Method  = 'GET'
        Url     = "$GraphBase/servicePrincipals?`$filter=appId eq '$graphAppId'&`$select=id,appId"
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
        Url     = "$GraphBase/applications"
        Body    = $application
        SaveAs  = 'application'
        Take    = $null
    })
    $steps.Add([pscustomobject]@{
        Purpose = 'Create the service principal for the app registration'
        Method  = 'POST'
        Url     = "$GraphBase/servicePrincipals"
        Body    = [ordered]@{ appId = '{{application.appId}}'; accountEnabled = $true }
        SaveAs  = 'servicePrincipal'
        Take    = $null
    })
    foreach ($p in @($perms.graph_application_permissions)) {
        $steps.Add([pscustomobject]@{
            Purpose = "Grant application permission $($p.name) (admin consent as an app role assignment)"
            Method  = 'POST'
            Url     = "$GraphBase/servicePrincipals/{{servicePrincipal.id}}/appRoleAssignments"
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
            Url     = "$ArmBase$rgScope/providers/Microsoft.Authorization/roleAssignments/{{newGuid}}?api-version=$ArmRoleAssignmentsApi"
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
