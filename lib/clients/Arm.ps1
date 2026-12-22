# The live Arm client (J8a): the stamp-tagged resource listing as the stamp identity (ARM token). Calls: data/live-clients.json
# arm.calls. The account guard is not here: it reads the operator's own `az account show` (lib/identity/Bootstrap.ps1).
Set-StrictMode -Version Latest

function New-ArmUrl {
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $ApiVersion)
    $sep = if ($Path.Contains('?')) { '&' } else { '?' }
    return "$((Get-LiveClientRules).arm.base_url)$Path${sep}api-version=$ApiVersion"
}

function Test-ArmName {
    # A resource group, account or tag name: no path or query characters, so it cannot change the URL's shape.
    param([AllowNull()][AllowEmptyString()][string] $Value, [Parameter(Mandatory)][string] $What)
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value -notmatch '^[A-Za-z0-9._()\-]{1,90}$') { throw (New-Refusal 'arm-name-shape' "refused: $What '$Value' is not a plain resource name") }
    return $Value
}

function New-ArmClientRequest {
    # The one request builder for the Arm client.
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][hashtable] $Values, [hashtable] $Arguments = @{})
    $call = Get-LiveField (Get-LiveClientRules).arm.calls $Name
    if ($null -eq $call) { throw (New-Refusal 'arm-call-unknown' "refused: no ARM call named '$Name' in data/live-clients.json") }
    $sub = Get-LiveRequiredValue -Values $Values -Key 'subscription_id'
    if (-not (Test-Guid $sub)) { throw (New-Refusal 'subscription-id-shape' "refused: subscription_id '$sub' is not a GUID") }
    switch ($Name) {
        'ListStampResources' {
            $rg = Test-ArmName ([string] $Arguments.resourceGroup) 'resource group'
            $tag = Test-ArmName ([string] $Arguments.tagKey) 'tag key'
            $path = ([string] $call.path).Replace('{subscription_id}', $sub.ToLowerInvariant()).Replace('{rg}', $rg).Replace('{tag}', $tag).Replace(' ', '%20')
            return New-LiveRequest -Method 'GET' -Url (New-ArmUrl $path $call.api_version) -Resource 'arm' -What "ARM ListStampResources $rg"
        }
        default { throw (New-Refusal 'arm-call-unknown' "refused: '$Name' is listed in data but New-ArmClientRequest does not build it") }
    }
}

function New-LiveArmClient {
    param([Parameter(Mandatory)] $Transport, [Parameter(Mandatory)][hashtable] $Values)
    $arm = [pscustomobject]@{ kind = 'live'; name = 'Arm'; Transport = $Transport; Values = $Values }
    $arm | Add-Member ScriptMethod ListStampResources { param($resourceGroup, $tagKey)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-ArmClientRequest -Name 'ListStampResources' -Values $this.Values -Arguments @{ resourceGroup = $resourceGroup; tagKey = $tagKey })) }
    return $arm
}
