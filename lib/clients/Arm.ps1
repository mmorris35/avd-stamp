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

function Test-ArmResourceId {
    # An ARM resource id of one type inside a resource group, as the listing returns it: nothing else can reach the URL.
    param([AllowNull()][AllowEmptyString()][string] $Id, [Parameter(Mandatory)][string] $Type)
    $pattern = '^/subscriptions/[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}/resourceGroups/[A-Za-z0-9._()\-]{1,90}/providers/' + [regex]::Escape($Type) + '/[A-Za-z0-9._\-]{1,90}$'
    if ([string]::IsNullOrWhiteSpace($Id) -or $Id -notmatch $pattern) { throw (New-Refusal 'arm-id-shape' "refused: '$Id' is not the id of one $Type in a resource group") }
    return $Id
}

function Get-ArmPowerState {
    # The VM's power state from its instance view: the status whose code starts with the data prefix, without the prefix
    # (running, deallocated, stopped, ...). $null when the instance view holds none.
    param([AllowNull()] $InstanceView)
    $prefix = [string] (Get-LiveClientRules).arm.power_state_prefix
    foreach ($st in @(Get-LiveField $InstanceView 'statuses' | Where-Object { $null -ne $_ })) {
        $code = [string] (Get-LiveField $st 'code')
        if ($code.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $code.Substring($prefix.Length).ToLowerInvariant() }
    }
    return $null
}

function Invoke-ArmGetOrNull {
    # One GET; 404 is "not there" ($null), anything else that is not 200 is the transport's named refusal.
    param([Parameter(Mandatory)] $Arm, [Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][hashtable] $Arguments)
    $r = Send-LiveRequest -Client $Arm.Transport -Request (New-ArmClientRequest -Name $Name -Values $Arm.Values -Arguments $Arguments) -Expect @(404)
    if ([int] $r.status -eq 404) { return $null }
    return (ConvertFrom-LiveJson -Response $r -What "ARM $Name")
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
        { $_ -in @('GetVirtualMachine', 'DeallocateVirtualMachine', 'StartVirtualMachine', 'ListUserSessions', 'GetSessionHost', 'GetDesktop', 'GetWorkspace', 'GetHostPool') } {
            # One call on one resource, with the method data names and no body, by the ARM id the stamp-tagged listing returned (and, for a child, the data or VM name).
            $id = Test-ArmResourceId -Id ([string] $Arguments.id) -Type ([string] $call.resource_type)
            $path = ([string] $call.path).Replace('{id}', $id)
            if ($path.Contains('{name}')) { $path = $path.Replace('{name}', (Test-ArmName ([string] $Arguments.name) 'resource name')) }
            return New-LiveRequest -Method ([string] $call.method) -Url (New-ArmUrl $path $call.api_version) -Resource 'arm' -What "ARM $Name"
        }
        default { throw (New-Refusal 'arm-call-unknown' "refused: '$Name' is listed in data but New-ArmClientRequest does not build it") }
    }
}

function New-LiveArmClient {
    param([Parameter(Mandatory)] $Transport, [Parameter(Mandatory)][hashtable] $Values)
    $arm = [pscustomobject]@{ kind = 'live'; name = 'Arm'; Transport = $Transport; Values = $Values }
    $arm | Add-Member ScriptMethod ListStampResources { param($resourceGroup, $tagKey)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-ArmClientRequest -Name 'ListStampResources' -Values $this.Values -Arguments @{ resourceGroup = $resourceGroup; tagKey = $tagKey })) }
    # Status and the plan's encryption read. Each returns $null when ARM answers 404, and a small shaped row otherwise.
    $arm | Add-Member ScriptMethod GetVirtualMachine { param($vmId)
        $vm = Invoke-ArmGetOrNull -Arm $this -Name 'GetVirtualMachine' -Arguments @{ id = $vmId }
        if ($null -eq $vm) { return $null }
        $p = Get-LiveField $vm 'properties'
        $sec = Get-LiveField $p 'securityProfile'
        [ordered]@{ vm_id = [string] (Get-LiveField $p 'vmId'); power_state = (Get-ArmPowerState (Get-LiveField $p 'instanceView')); encryption_at_host = ($null -ne $sec -and (Get-LiveField $sec 'encryptionAtHost') -eq $true) } }
    $arm | Add-Member ScriptMethod GetSessionHost { param($hostPoolId, $name)
        $h = Invoke-ArmGetOrNull -Arm $this -Name 'GetSessionHost' -Arguments @{ id = $hostPoolId; name = $name }
        if ($null -eq $h) { return $null }
        $p = Get-LiveField $h 'properties'
        [ordered]@{ status = [string] (Get-LiveField $p 'status'); last_heartbeat = [string] (Get-LiveField $p 'lastHeartBeat'); assigned_user = [string] (Get-LiveField $p 'assignedUser') } }
    # stamp stop and stamp start (lib/Power.ps1). Azure answers 200 or 202 and goes on by itself: the caller reads the power
    # state afterwards.
    $arm | Add-Member ScriptMethod DeallocateVirtualMachine { param($vmId) $null = Send-LiveRequest -Client $this.Transport -Request (New-ArmClientRequest -Name 'DeallocateVirtualMachine' -Values $this.Values -Arguments @{ id = $vmId }) }
    $arm | Add-Member ScriptMethod StartVirtualMachine { param($vmId) $null = Send-LiveRequest -Client $this.Transport -Request (New-ArmClientRequest -Name 'StartVirtualMachine' -Values $this.Values -Arguments @{ id = $vmId }) }
    # The state word of every session on the host pool's desktop, and nothing else of it.
    $arm | Add-Member ScriptMethod ListUserSessionStates { param($hostPoolId)
        @(Invoke-LivePagedList -Client $this.Transport -Request (New-ArmClientRequest -Name 'ListUserSessions' -Values $this.Values -Arguments @{ id = $hostPoolId }) | ForEach-Object { [string] (Get-LiveField (Get-LiveField $_ 'properties') 'sessionState') }) }
    $arm | Add-Member ScriptMethod GetDesktopObjectId { param($applicationGroupId)
        $d = Invoke-ArmGetOrNull -Arm $this -Name 'GetDesktop' -Arguments @{ id = $applicationGroupId; name = [string] (Get-StampData 'avd').desktop.name }
        if ($null -eq $d) { return $null }
        [string] (Get-LiveField (Get-LiveField $d 'properties') 'objectId') }
    $arm | Add-Member ScriptMethod GetWorkspaceObjectId { param($workspaceId)
        $w = Invoke-ArmGetOrNull -Arm $this -Name 'GetWorkspace' -Arguments @{ id = $workspaceId }
        if ($null -eq $w) { return $null }
        [string] (Get-LiveField (Get-LiveField $w 'properties') 'objectId') }
    # Read-back and status (lib/Workstation.ps1): the host pool's property string as the service holds it. $null when ARM
    # answers 404; an answer without the property is the empty string.
    $arm | Add-Member ScriptMethod GetHostPoolRdpProperties { param($hostPoolId)
        $h = Invoke-ArmGetOrNull -Arm $this -Name 'GetHostPool' -Arguments @{ id = $hostPoolId }
        if ($null -eq $h) { return $null }
        [string] (Get-LiveField (Get-LiveField $h 'properties') ([string] (Get-StampData 'workstation').host_pool_read.field)) }
    return $arm
}
