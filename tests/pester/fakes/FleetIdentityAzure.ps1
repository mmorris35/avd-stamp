# Fake Graph and ARM for the fleet-test identity tools (ops/fleet-identity): one in-memory tenant and subscription that
# answers every request the bootstrap, the read-back, the policy switch and the remover make, records each request,
# and throws on anything else. No network. Tests edit $fake.State to set up a world (an extra grant, an untagged
# resource) and read $fake.Requests back.
Set-StrictMode -Version Latest

function ConvertTo-FakeObject {
    # Responses come back the way ConvertFrom-Json gives them from the live client: pscustomobjects.
    param($Value)
    if ($null -eq $Value) { return $null }
    return ($Value | ConvertTo-Json -Depth 20 | ConvertFrom-Json -Depth 20)
}

function New-FakeFleetAzure {
    param(
        [string] $TenantId = '0a0a0a0a-0000-4000-8000-00000000000a',
        [string] $SubscriptionId = '0b0b0b0b-0000-4000-8000-00000000000b'
    )
    $state = [ordered]@{
        account            = [ordered]@{ tenantId = $TenantId; id = $SubscriptionId; name = 'Example Subscription'; user = [ordered]@{ name = 'operator@example.invalid' } }
        organization       = [ordered]@{ id = $TenantId; verifiedDomains = @([ordered]@{ name = 'example.invalid'; isDefault = $true }) }
        skus               = [System.Collections.Generic.List[object]]::new()
        graphSpId          = 'aaaaaaaa-0000-0000-0000-000000000003'
        groups             = [System.Collections.Generic.List[object]]::new()
        resources          = [System.Collections.Generic.List[object]]::new()
        apps               = [System.Collections.Generic.List[object]]::new()
        sps                = [System.Collections.Generic.List[object]]::new()
        appRoleAssignments = [System.Collections.Generic.List[object]]::new()
        roleAssignments    = [System.Collections.Generic.List[object]]::new()
        roleDefinitions    = [System.Collections.Generic.List[object]]::new()
        namedLocations     = [System.Collections.Generic.List[object]]::new()
        policies           = [System.Collections.Generic.List[object]]::new()
        deleted            = [System.Collections.Generic.List[object]]::new()
        counter            = 0
    }
    $state.skus.Add([ordered]@{ skuPartNumber = 'Workload_Identities_P2'; capabilityStatus = 'Enabled' })
    $fake = [pscustomobject]@{ State = $state; Requests = [System.Collections.Generic.List[object]]::new(); AccountCalls = 0 }
    $fake | Add-Member -MemberType ScriptMethod -Name NewId -Value {
        $this.State.counter++
        return ('dddddddd-0000-4000-8000-{0:d12}' -f $this.State.counter)
    }
    $fake | Add-Member -MemberType ScriptMethod -Name AccountShow -Value {
        $this.AccountCalls++
        return (ConvertTo-FakeObject $this.State.account)
    }
    $fake | Add-Member -MemberType ScriptMethod -Name List -Value {
        # The live client's List: every page's value rows, following @odata.nextLink / nextLink (the fake never pages, so one GET).
        param([string] $Url)
        $rows = [System.Collections.Generic.List[object]]::new()
        $next = $Url
        while ($next) {
            $r = $this.Invoke('GET', $next, $null)
            foreach ($item in @($r.value)) { if ($null -ne $item) { $rows.Add($item) } }
            $next = $null
            foreach ($k in '@odata.nextLink', 'nextLink') { if ($r.PSObject.Properties[$k] -and $r.$k) { $next = [string] $r.$k } }
        }
        return @($rows.ToArray())
    }
    $fake | Add-Member -MemberType ScriptMethod -Name Invoke -Value {
        param([string] $Method, [string] $Url, [string] $BodyJson)
        $body = if ($BodyJson) { $BodyJson | ConvertFrom-Json -AsHashtable -Depth 20 } else { $null }
        $this.Requests.Add([pscustomobject]@{ Method = $Method; Url = $Url; BodyJson = $BodyJson })
        $s = $this.State
        $arm = 'https://management.azure.com'
        $path = ($Url -split '\?')[0]
        $query = if ($Url.Contains('?')) { [uri]::UnescapeDataString(($Url -split '\?', 2)[1]) } else { '' }
        $nameFilter = if ($query -match "displayName eq '([^']*)'") { $Matches[1] } else { $null }
        $list = { param($items) return (ConvertTo-FakeObject ([ordered]@{ value = @($items) })) }

        switch -Regex ("$Method $path") {
            '^GET https://graph\.microsoft\.com/v1\.0/subscribedSkus$' { return (& $list $s.skus) }
            '^GET https://graph\.microsoft\.com/v1\.0/organization$' { return (& $list @($s.organization)) }
            '^GET https://graph\.microsoft\.com/v1\.0/servicePrincipals$' {
                if ($query -match "appId eq '00000003-0000-0000-c000-000000000000'") { return (& $list @([ordered]@{ id = $s.graphSpId; appId = '00000003-0000-0000-c000-000000000000' })) }
                return (& $list @($s.sps | Where-Object { $null -eq $nameFilter -or $_.displayName -ceq $nameFilter }))
            }
            '^GET https://graph\.microsoft\.com/v1\.0/applications$' { return (& $list @($s.apps | Where-Object { $null -eq $nameFilter -or $_.displayName -ceq $nameFilter })) }
            '^GET https://graph\.microsoft\.com/v1\.0/applications/([^/]+)$' {
                $id = $Matches[1]
                $app = @($s.apps | Where-Object { $_.id -ceq $id })
                if ($app.Count -ne 1) { throw "refused: az-rest-failed: fake 404 $path" }
                return (ConvertTo-FakeObject $app[0])
            }
            '^POST https://graph\.microsoft\.com/v1\.0/applications$' {
                $app = [ordered]@{ id = $this.NewId(); appId = $this.NewId(); displayName = $body.displayName; passwordCredentials = @($body.passwordCredentials); keyCredentials = @($body.keyCredentials) }
                $s.apps.Add($app)
                return (ConvertTo-FakeObject $app)
            }
            '^POST https://graph\.microsoft\.com/v1\.0/servicePrincipals$' {
                $app = @($s.apps | Where-Object { $_.appId -ceq $body.appId })[0]
                $sp = [ordered]@{ id = $this.NewId(); appId = $body.appId; displayName = $app.displayName }
                $s.sps.Add($sp)
                return (ConvertTo-FakeObject $sp)
            }
            '^POST https://graph\.microsoft\.com/v1\.0/servicePrincipals/([^/]+)/appRoleAssignments$' {
                $a = [ordered]@{ id = $this.NewId(); principalId = $body.principalId; resourceId = $body.resourceId; appRoleId = $body.appRoleId }
                $s.appRoleAssignments.Add($a)
                return (ConvertTo-FakeObject $a)
            }
            '^GET https://graph\.microsoft\.com/v1\.0/servicePrincipals/([^/]+)/appRoleAssignments$' {
                $sp = $Matches[1]
                return (& $list @($s.appRoleAssignments | Where-Object { $_.principalId -ceq $sp }))
            }
            '^DELETE https://graph\.microsoft\.com/v1\.0/servicePrincipals/([^/]+)$' {
                $id = $Matches[1]
                $sp = @($s.sps | Where-Object { $_.id -ceq $id })
                if ($sp.Count -ne 1) { throw "refused: az-rest-failed: fake 404 $path" }
                $null = $s.sps.Remove($sp[0])
                $s.deleted.Add([ordered]@{ id = $id; kind = 'servicePrincipal'; displayName = $sp[0].displayName })
                foreach ($a in @($s.appRoleAssignments | Where-Object { $_.principalId -ceq $id })) { $null = $s.appRoleAssignments.Remove($a) }
                return $null
            }
            '^DELETE https://graph\.microsoft\.com/v1\.0/applications/([^/]+)$' {
                $id = $Matches[1]
                $app = @($s.apps | Where-Object { $_.id -ceq $id })
                if ($app.Count -ne 1) { throw "refused: az-rest-failed: fake 404 $path" }
                $null = $s.apps.Remove($app[0])
                $s.deleted.Add([ordered]@{ id = $id; kind = 'application'; displayName = $app[0].displayName })
                return $null
            }
            '^GET https://graph\.microsoft\.com/v1\.0/directory/deletedItems/microsoft\.graph\.(application|servicePrincipal)$' {
                $kind = $Matches[1]
                return (& $list @($s.deleted | Where-Object { $_.kind -ceq $kind -and ($null -eq $nameFilter -or $_.displayName -ceq $nameFilter) }))
            }
            '^DELETE https://graph\.microsoft\.com/v1\.0/directory/deletedItems/([^/]+)$' {
                $id = $Matches[1]
                $d = @($s.deleted | Where-Object { $_.id -ceq $id })
                if ($d.Count -ne 1) { throw "refused: az-rest-failed: fake 404 $path" }
                $null = $s.deleted.Remove($d[0])
                return $null
            }
            '^GET https://graph\.microsoft\.com/v1\.0/identity/conditionalAccess/namedLocations$' { return (& $list $s.namedLocations) }
            '^POST https://graph\.microsoft\.com/v1\.0/identity/conditionalAccess/namedLocations$' {
                $l = [ordered]@{ id = $this.NewId(); displayName = $body.displayName; ipRanges = $body.ipRanges }
                $s.namedLocations.Add($l)
                return (ConvertTo-FakeObject $l)
            }
            '^DELETE https://graph\.microsoft\.com/v1\.0/identity/conditionalAccess/namedLocations/([^/]+)$' {
                $id = $Matches[1]
                foreach ($l in @($s.namedLocations | Where-Object { $_.id -ceq $id })) { $null = $s.namedLocations.Remove($l) }
                return $null
            }
            '^GET https://graph\.microsoft\.com/v1\.0/identity/conditionalAccess/policies$' { return (& $list $s.policies) }
            '^GET https://graph\.microsoft\.com/v1\.0/identity/conditionalAccess/policies/([^/]+)$' {
                $id = $Matches[1]
                return (ConvertTo-FakeObject (@($s.policies | Where-Object { $_.id -ceq $id })[0]))
            }
            '^POST https://graph\.microsoft\.com/v1\.0/identity/conditionalAccess/policies$' {
                $p = [ordered]@{ id = $this.NewId() }
                foreach ($k in $body.Keys) { $p[$k] = $body[$k] }
                $s.policies.Add($p)
                return (ConvertTo-FakeObject $p)
            }
            '^PATCH https://graph\.microsoft\.com/v1\.0/identity/conditionalAccess/policies/([^/]+)$' {
                $id = $Matches[1]
                foreach ($p in @($s.policies | Where-Object { $_.id -ceq $id })) { foreach ($k in $body.Keys) { $p[$k] = $body[$k] } }
                return $null
            }
            '^DELETE https://graph\.microsoft\.com/v1\.0/identity/conditionalAccess/policies/([^/]+)$' {
                $id = $Matches[1]
                foreach ($p in @($s.policies | Where-Object { $_.id -ceq $id })) { $null = $s.policies.Remove($p) }
                return $null
            }
            '^GET https://management\.azure\.com/subscriptions/[^/]+/resourcegroups$' { return (& $list $s.groups) }
            '^PUT https://management\.azure\.com/subscriptions/[^/]+/resourcegroups/([^/]+)$' {
                $grp = [ordered]@{ id = "/subscriptions/$($s.account.id)/resourceGroups/$($Matches[1])"; name = $Matches[1]; location = $body.location; tags = $body.tags }
                $s.groups.Add($grp)
                return (ConvertTo-FakeObject $grp)
            }
            '^DELETE https://management\.azure\.com/subscriptions/[^/]+/resourcegroups/([^/]+)$' {
                $name = $Matches[1]
                foreach ($x in @($s.groups | Where-Object { $_.name -ieq $name })) { $null = $s.groups.Remove($x) }
                foreach ($x in @($s.resources | Where-Object { $_.resourceGroup -ieq $name })) { $null = $s.resources.Remove($x) }
                return $null
            }
            '^GET https://management\.azure\.com/subscriptions/[^/]+/resourceGroups/([^/]+)/resources$' {
                $name = $Matches[1]
                return (& $list @($s.resources | Where-Object { $_.resourceGroup -ieq $name }))
            }
            '^PUT https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.Authorization/roleDefinitions/([^/]+)$' {
                $d = [ordered]@{ id = $path.Substring($arm.Length); name = $Matches[1]; properties = $body.properties }
                $s.roleDefinitions.Add($d)
                return (ConvertTo-FakeObject $d)
            }
            '^GET https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.Authorization/roleDefinitions/([^/]+)$' {
                $id = $Matches[1]
                $d = @($s.roleDefinitions | Where-Object { $_.name -ceq $id })
                if ($d.Count -ne 1) { throw "refused: az-rest-failed: fake 404 $path" }
                return (ConvertTo-FakeObject $d[0])
            }
            '^GET https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.Authorization/roleDefinitions$' { return (& $list $s.roleDefinitions) }
            '^DELETE https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.Authorization/roleDefinitions/([^/]+)$' {
                $id = $Matches[1]
                if (@($s.roleAssignments | Where-Object { $_.properties.roleDefinitionId -like "*/$id" }).Count -gt 0) { throw 'refused: az-rest-failed: fake RoleDefinitionHasAssignments' }
                foreach ($d in @($s.roleDefinitions | Where-Object { $_.name -ceq $id })) { $null = $s.roleDefinitions.Remove($d) }
                return $null
            }
            '^PUT https://management\.azure\.com(/subscriptions/[^/]+(/resourceGroups/[^/]+)?)/providers/Microsoft\.Authorization/roleAssignments/([^/]+)$' {
                $a = [ordered]@{ id = $path.Substring($arm.Length); name = $Matches[3]; properties = [ordered]@{ roleDefinitionId = $body.properties.roleDefinitionId; principalId = $body.properties.principalId; scope = $Matches[1] } }
                $s.roleAssignments.Add($a)
                return (ConvertTo-FakeObject $a)
            }
            '^GET https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.Authorization/roleAssignments$' {
                $principal = if ($query -match "principalId eq '([^']*)'") { $Matches[1] } else { $null }
                return (& $list @($s.roleAssignments | Where-Object { $null -eq $principal -or $_.properties.principalId -ceq $principal }))
            }
            '^DELETE https://management\.azure\.com(/subscriptions/.+/providers/Microsoft\.Authorization/roleAssignments/[^/]+)$' {
                $id = $Matches[1]
                foreach ($a in @($s.roleAssignments | Where-Object { $_.id -ceq $id })) { $null = $s.roleAssignments.Remove($a) }
                return $null
            }
            default { throw "fake fleet azure: unexpected $Method $Url" }
        }
    }
    return $fake
}
