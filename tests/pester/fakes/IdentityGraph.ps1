# Fake Graph and ARM client for the bootstrap plan: records every request and answers with fixed documentation ids.
# No network. Selected only by the tests that build it; lib/identity never names it.
Set-StrictMode -Version Latest

function New-FakeIdentityClient {
    $client = [pscustomobject]@{
        Requests            = [System.Collections.Generic.List[object]]::new()
        GraphSpId           = 'aaaaaaaa-0000-0000-0000-000000000003'
        ApplicationId       = 'bbbbbbbb-0000-0000-0000-000000000001'
        ApplicationObjectId = 'bbbbbbbb-0000-0000-0000-000000000002'
        ServicePrincipalId  = 'cccccccc-0000-0000-0000-000000000001'
    }
    $client | Add-Member -MemberType ScriptMethod -Name Invoke -Value {
        param([string] $Method, [string] $Url, [string] $BodyJson)
        $body = if ($BodyJson) { $BodyJson | ConvertFrom-Json } else { $null }
        $this.Requests.Add([pscustomobject]@{ Method = $Method; Url = $Url; Body = $body; BodyJson = $BodyJson })
        if ($Method -eq 'GET' -and $Url -like '*/servicePrincipals?*') {
            return [pscustomobject]@{ value = @([pscustomobject]@{ id = $this.GraphSpId; appId = '00000003-0000-0000-c000-000000000000' }) }
        }
        if ($Method -eq 'POST' -and $Url -like '*/applications') {
            return [pscustomobject]@{ id = $this.ApplicationObjectId; appId = $this.ApplicationId; displayName = $body.displayName }
        }
        if ($Method -eq 'POST' -and $Url -like '*/servicePrincipals') {
            return [pscustomobject]@{ id = $this.ServicePrincipalId; appId = $body.appId }
        }
        if ($Method -eq 'POST' -and $Url -like '*/appRoleAssignments') {
            return [pscustomobject]@{ id = [guid]::NewGuid().ToString(); appRoleId = $body.appRoleId; principalId = $body.principalId; resourceId = $body.resourceId }
        }
        if ($Method -eq 'PUT' -and $Url -like '*/providers/Microsoft.Authorization/roleDefinitions/*') {
            return [pscustomobject]@{ id = ($Url -split '\?')[0]; name = (($Url -split '\?')[0] -split '/')[-1]; properties = $body.properties }
        }
        if ($Method -eq 'PUT' -and $Url -like '*/providers/Microsoft.Authorization/roleAssignments/*') {
            return [pscustomobject]@{ id = ($Url -split '\?')[0]; properties = $body.properties }
        }
        throw "fake identity client: unexpected $Method $Url"
    }
    $client
}
