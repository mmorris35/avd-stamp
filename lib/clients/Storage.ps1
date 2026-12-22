# The live Storage client (J8a): the state account's network rules and public access through the Storage resource
# provider under the OPERATOR's sign-in (the stamp identity holds a blob data role on that account and no right to change it), and
# the prior-record blobs plus the firewall probe through the blob endpoint as the stamp identity (storage token).
# Design v1m 3.4 (Entra auth only, shared key off). Calls and versions: data/live-clients.json arm.storage_accounts and blob.
Set-StrictMode -Version Latest

function Test-StorageAccountName {
    param([AllowNull()][AllowEmptyString()][string] $Name)
    if ($Name -cnotmatch '^[a-z0-9]{3,24}$') { throw (New-Refusal 'storage-account-name' "refused: '$Name' is not a storage account name (3 to 24 lowercase letters and digits)") }
    return $Name
}

function Test-BlobSegment {
    param([AllowNull()][AllowEmptyString()][string] $Value, [Parameter(Mandatory)][string] $What)
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value -match '[/\\?#%\s]' -or $Value.Length -gt 1024) { throw (New-Refusal 'blob-name-shape' "refused: $What '$Value' is not a plain blob path segment") }
    return $Value
}

function New-StorageClientRequest {
    <#
      .SYNOPSIS
      The one request builder for the Storage client. ARM calls take -AccountId (the resolved resource id); blob calls
      take the account name. -Now fixes x-ms-date for tests.
    #>
    param([Parameter(Mandatory)][string] $Name, [hashtable] $Arguments = @{}, [datetime] $Now = [datetime]::UtcNow)
    $rules = Get-LiveClientRules
    $sa = $rules.arm.storage_accounts
    switch ($Name) {
        'ListAccounts' {
            $sub = [string] $Arguments.subscriptionId
            if (-not (Test-Guid $sub)) { throw (New-Refusal 'subscription-id-shape' "refused: subscription_id '$sub' is not a GUID") }
            return New-LiveRequest -Method 'GET' -Url (New-ArmUrl (([string] $sa.list.path).Replace('{subscription_id}', $sub.ToLowerInvariant())) $sa.list.api_version) -Resource 'arm' -What 'ARM storage accounts list'
        }
        'GetAccount' {
            return New-LiveRequest -Method 'GET' -Url (New-ArmUrl ([string] $Arguments.accountId) $sa.get.api_version) -Resource 'arm' -What "ARM storage account read $(([string] $Arguments.accountId -split '/')[-1])"
        }
        'UpdateAccount' {
            return New-LiveRequest -Method 'PATCH' -Url (New-ArmUrl ([string] $Arguments.accountId) $sa.update.api_version) -Body (($Arguments.body | ConvertTo-Json -Depth 16 -Compress)) -Resource 'arm' -What "ARM storage account update $(([string] $Arguments.accountId -split '/')[-1])"
        }
        { $_ -in 'ProbeBlob', 'PutBlobIfAbsent', 'GetBlob' } {
            $account = Test-StorageAccountName ([string] $Arguments.account)
            $call = Get-LiveField $rules.blob.calls $Name
            $base = ([string] $rules.blob.endpoint_template).Replace('{account}', $account)
            $headers = @{ 'x-ms-version' = [string] $rules.blob.x_ms_version; 'x-ms-date' = $Now.ToUniversalTime().ToString('R', [cultureinfo]::InvariantCulture) }
            if ($Name -eq 'ProbeBlob') { return New-LiveRequest -Method 'GET' -Url "$base$($call.path)" -Headers $headers -Resource 'storage' -What "blob probe $account" }
            $container = Test-BlobSegment ([string] $Arguments.container) 'container'
            $blob = Test-BlobSegment ([string] $Arguments.name) 'blob name'
            $url = "$base$(([string] $call.path).Replace('{container}', $container).Replace('{name}', $blob))"
            if ($Name -eq 'GetBlob') { return New-LiveRequest -Method 'GET' -Url $url -Headers $headers -Resource 'storage' -What "blob read $account/$container/$blob" }
            foreach ($k in @($call.headers.Keys)) { if ($k -ine 'Content-Type') { $headers[[string] $k] = [string] $call.headers[$k] } }
            return New-LiveRequest -Method 'PUT' -Url $url -Headers $headers -Body ([string] $Arguments.content) -ContentType ([string] $call.headers['Content-Type']) -Resource 'storage' -What "blob create $account/$container/$blob"
        }
        default { throw (New-Refusal 'storage-call-unknown' "refused: no Storage call named '$Name'") }
    }
}

function Resolve-StorageAccountId {
    # The account's ARM resource id from the subscription listing (design 3.4: the state account lives outside the stamp's
    # state, so its resource group is not a values key). Cached per client. 0 or 2+ matches refuse by name.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Account)
    $name = Test-StorageAccountName $Account
    if ($Client.Ids.ContainsKey($name)) { return $Client.Ids[$name] }
    $sub = Get-LiveRequiredValue -Values $Client.Values -Key 'subscription_id'
    $rows = @(Invoke-LivePagedList -Client $Client.Operator.Transport -Request (New-StorageClientRequest -Name 'ListAccounts' -Arguments @{ subscriptionId = $sub }))
    $hits = @($rows | Where-Object { [string] (Get-LiveField $_ 'name') -ceq $name })
    if ($hits.Count -ne 1) { throw (New-Refusal 'storage-account-not-found' "refused: storage account '$name' matched $($hits.Count) accounts in subscription $sub (1 expected)") }
    $id = [string] (Get-LiveField $hits[0] 'id')
    if (-not $id.StartsWith("/subscriptions/", [System.StringComparison]::OrdinalIgnoreCase) -or $id -match '[?#\s]') { throw (New-Refusal 'response-shape' "refused: storage account '$name' has no ARM id") }
    $Client.Ids[$name] = $id
    return $id
}

function Get-StorageAccountProperties {
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Account)
    $id = Resolve-StorageAccountId -Client $Client -Account $Account
    $r = Invoke-LiveJson -Client $Client.Operator.Transport -Request (New-StorageClientRequest -Name 'GetAccount' -Arguments @{ accountId = $id })
    $props = Get-LiveField $r 'properties'
    if ($null -eq $props) { throw (New-Refusal 'response-shape' "refused: storage account '$Account' read returned no properties") }
    return $props
}

function Get-NetworkAclsShape {
    # The read networkAcls as an ordered hashtable, so the PATCH sends the whole rule set with only ipRules changed.
    param([Parameter(Mandatory)] $Properties, [Parameter(Mandatory)][string] $Account)
    $acls = Get-LiveField $Properties 'networkAcls'
    if ($null -eq $acls) { throw (New-Refusal 'response-shape' "refused: storage account '$Account' has no networkAcls in its properties") }
    $shape = [ordered]@{}
    foreach ($k in 'bypass', 'defaultAction') { if (Test-LiveField $acls $k) { $shape[$k] = [string] (Get-LiveField $acls $k) } }
    foreach ($k in 'virtualNetworkRules', 'resourceAccessRules') { if (Test-LiveField $acls $k) { $shape[$k] = @(Get-LiveField $acls $k) } }
    if (-not $shape.Contains('defaultAction')) { throw (New-Refusal 'response-shape' "refused: storage account '$Account' networkAcls has no defaultAction") }
    $shape['ipRules'] = @(@(Get-LiveField $acls 'ipRules') | Where-Object { $null -ne $_ } | ForEach-Object { [ordered]@{ value = [string] (Get-LiveField $_ 'value'); action = [string] (Get-LiveField $_ 'action') } })
    return $shape
}

function Set-StorageIpRules {
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][scriptblock] $Edit)
    $props = Get-StorageAccountProperties -Client $Client -Account $Account
    $acls = Get-NetworkAclsShape -Properties $props -Account $Account
    $acls['ipRules'] = @(& $Edit @($acls['ipRules']))
    $id = Resolve-StorageAccountId -Client $Client -Account $Account
    $null = Invoke-LiveJson -Client $Client.Operator.Transport -Request (New-StorageClientRequest -Name 'UpdateAccount' -Arguments @{ accountId = $id; body = @{ properties = @{ networkAcls = $acls } } })
}

function Test-IpRuleAddress {
    param([AllowNull()][AllowEmptyString()][string] $Address)
    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($Address, [ref] $ip) -or $ip.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork -or $Address -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        throw (New-Refusal 'ip-rule-address' "refused: '$Address' is not an IPv4 address")
    }
    return $Address
}

function New-LiveStorageClient {
    # -Transport: the stamp identity (blobs). -Operator: the operator's client, lib/identity/BootstrapClient.ps1 (the account's network settings).
    param([Parameter(Mandatory)] $Transport, [Parameter(Mandatory)] $Operator, [Parameter(Mandatory)][hashtable] $Values)
    $storage = [pscustomobject]@{ kind = 'live'; name = 'Storage'; Transport = $Transport; Operator = $Operator; Values = $Values; Ids = @{} }
    $storage | Add-Member ScriptMethod ListIpRules { param($account)
        $props = Get-StorageAccountProperties -Client $this -Account $account
        @((Get-NetworkAclsShape -Properties $props -Account $account)['ipRules']) }
    $storage | Add-Member ScriptMethod AddIpRule { param($account, $address)
        $ip = Test-IpRuleAddress ([string] $address)
        $action = [string] (Get-LiveClientRules).arm.storage_accounts.ip_rule_action
        Set-StorageIpRules -Client $this -Account $account -Edit { param($rules) @($rules) + @([ordered]@{ value = $ip; action = $action }) }.GetNewClosure() }
    $storage | Add-Member ScriptMethod RemoveIpRule { param($account, $address)
        $ip = Test-IpRuleAddress ([string] $address)
        Set-StorageIpRules -Client $this -Account $account -Edit { param($rules) @($rules | Where-Object { [string] $_.value -ne $ip }) }.GetNewClosure() }
    $storage | Add-Member ScriptMethod SetPublicNetworkAccess { param($account, $value)
        $allowed = @((Get-LiveClientRules).arm.storage_accounts.public_network_access_values)
        if ($allowed -cnotcontains [string] $value) { throw (New-Refusal 'public-network-access-value' "refused: '$value' is not one of $($allowed -join ', ')") }
        $id = Resolve-StorageAccountId -Client $this -Account $account
        $null = Invoke-LiveJson -Client $this.Operator.Transport -Request (New-StorageClientRequest -Name 'UpdateAccount' -Arguments @{ accountId = $id; body = @{ properties = @{ publicNetworkAccess = [string] $value } } }) }
    $storage | Add-Member ScriptMethod GetPublicNetworkAccess { param($account)
        $props = Get-StorageAccountProperties -Client $this -Account $account
        $v = [string] (Get-LiveField $props 'publicNetworkAccess')
        if (-not $v) { throw (New-Refusal 'response-shape' "refused: storage account '$account' read returned no publicNetworkAccess") }
        $v }
    # 200: this address is admitted; 403: the firewall (AuthorizationFailure) or a missing data role, named by code.
    $storage | Add-Member ScriptMethod ProbeBlob { param($account, $from)
        $r = Send-LiveRequest -Client $this.Transport -Request (New-StorageClientRequest -Name 'ProbeBlob' -Arguments @{ account = $account }) -Expect @(403)
        [ordered]@{ status = [int] $r.status; code = $(if ([int] $r.status -eq 200) { 'OK' } else { Get-LiveErrorCode -Response $r }); from = [string] $from } }
    $storage | Add-Member ScriptMethod PutBlobIfAbsent { param($account, $container, $name, $content)
        $null = Send-LiveRequest -Client $this.Transport -Request (New-StorageClientRequest -Name 'PutBlobIfAbsent' -Arguments @{ account = $account; container = $container; name = $name; content = [string] $content }) }
    $storage | Add-Member ScriptMethod GetBlob { param($account, $container, $name)
        $r = Send-LiveRequest -Client $this.Transport -Request (New-StorageClientRequest -Name 'GetBlob' -Arguments @{ account = $account; container = $container; name = $name }) -Expect @(404)
        if ([int] $r.status -eq 404) { $null } else { [string] $r.body } }
    return $storage
}
