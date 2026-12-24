# The live Intune apps client (stamp app): the stamp identity's calls on Win32 apps, and the two Azure Storage calls to the
# upload address Intune gives. Calls: data/live-clients.json apps. Every request goes through lib/clients/Http.ps1. The upload
# address carries its own short-lived right to write one file: no token of ours goes there, and it is never logged.
Set-StrictMode -Version Latest

function New-AppsRequest {
    # The one request builder for the Graph calls of the apps client.
    param([Parameter(Mandatory)][string] $Name, [hashtable] $Arguments = @{}, $Body = $null)
    $rules = (Get-LiveClientRules).apps
    $call = Get-LiveField $rules.calls $Name
    if ($null -eq $call) { throw (New-Refusal 'graph-call-unknown' "refused: no apps call named '$Name' in data/live-clients.json") }
    $path = [string] $call.path
    if ($path.Contains('{id}')) { $path = $path.Replace('{id}', (Test-GraphId ([string] $Arguments.id) 'app id')) }
    foreach ($k in 'version', 'file') {
        if (-not $path.Contains("{$k}")) { continue }
        if ([string] $Arguments[$k] -cnotmatch '^[A-Za-z0-9\-]{1,64}$') { throw (New-Refusal 'graph-id-shape' "refused: the app content's $k id has a form that can't be used") }
        $path = $path.Replace("{$k}", [string] $Arguments[$k])
    }
    $request = @{ Method = [string] $call.method; Url = (New-GraphUrl ([string] $rules.api_version) $path.Replace(' ', '%20')); Resource = 'graph'; What = "Intune apps $Name" }
    if ($null -ne $Body) { $request['Body'] = ConvertTo-GraphBody $Body }
    return New-LiveRequest @request
}

function New-AppsBlobRequest {
    # One PUT to the upload address: https, one of data's Azure Storage hosts, with a query of its own. Resource 'none': the
    # transport adds no token.
    param([Parameter(Mandatory)][string] $Address, [Parameter(Mandatory)][string] $Suffix, [Parameter(Mandatory)][hashtable] $Content, [Parameter(Mandatory)][string] $What)
    $uri = $null
    $ok = [uri]::TryCreate($Address, [System.UriKind]::Absolute, [ref] $uri) -and $uri.Scheme -ceq 'https' -and $uri.Port -eq 443 -and $uri.Query -and -not $uri.UserInfo
    if ($ok) { $ok = @(@((Get-LiveClientRules).apps.blob.host_suffixes) | Where-Object { $uri.DnsSafeHost.EndsWith([string] $_, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0 }
    if (-not $ok) { throw (New-Refusal 'app-upload-host' ([string] (Get-StampData 'app').refusals.upload_host)) }
    return New-LiveRequest -Method 'PUT' -Url "$Address$Suffix" -Resource 'none' -What $What @Content
}

function New-LiveAppsClient {
    param([Parameter(Mandatory)] $Transport)
    $apps = [pscustomobject]@{ kind = 'live'; name = 'Apps'; Transport = $Transport }
    $apps | Add-Member ScriptMethod List { @(Invoke-LivePagedList -Client $this.Transport -Request (New-AppsRequest -Name 'List')) }
    $apps | Add-Member ScriptMethod Get { param($id) Invoke-LiveJson -Client $this.Transport -Request (New-AppsRequest -Name 'Get' -Arguments @{ id = $id }) }
    $apps | Add-Member ScriptMethod Create { param($body)
        $r = Invoke-LiveJson -Client $this.Transport -Request (New-AppsRequest -Name 'Create' -Body $body)
        if (-not (Test-Guid ([string] (Get-LiveField $r 'id')))) { throw (New-Refusal 'response-shape' 'refused: Intune apps Create returned no app id') }
        [string] (Get-LiveField $r 'id') }
    $apps | Add-Member ScriptMethod Update { param($id, $body) $null = Invoke-LiveJson -Client $this.Transport -Request (New-AppsRequest -Name 'Update' -Arguments @{ id = $id } -Body $body) }
    $apps | Add-Member ScriptMethod Delete { param($id) $null = Send-LiveRequest -Client $this.Transport -Request (New-AppsRequest -Name 'Delete' -Arguments @{ id = $id }) -Expect @(404) }
    $apps | Add-Member ScriptMethod ListAssignments { param($id) @(Invoke-LivePagedList -Client $this.Transport -Request (New-AppsRequest -Name 'ListAssignments' -Arguments @{ id = $id })) }
    $apps | Add-Member ScriptMethod Assign { param($id, $body) $null = Invoke-LiveJson -Client $this.Transport -Request (New-AppsRequest -Name 'Assign' -Arguments @{ id = $id } -Body $body) }
    $apps | Add-Member ScriptMethod CreateVersion { param($id)
        [string] (Get-LiveField (Invoke-LiveJson -Client $this.Transport -Request (New-AppsRequest -Name 'CreateVersion' -Arguments @{ id = $id } -Body @{})) 'id') }
    $apps | Add-Member ScriptMethod CreateFile { param($id, $version, $body)
        [string] (Get-LiveField (Invoke-LiveJson -Client $this.Transport -Request (New-AppsRequest -Name 'CreateFile' -Arguments @{ id = $id; version = $version } -Body $body)) 'id') }
    $apps | Add-Member ScriptMethod GetFile { param($id, $version, $file)
        $r = Invoke-LiveJson -Client $this.Transport -Request (New-AppsRequest -Name 'GetFile' -Arguments @{ id = $id; version = $version; file = $file })
        if ($null -ne (Get-LiveField $r 'value')) { $r = Get-LiveField $r 'value' }   # Learn's example wraps the object; Microsoft's own sample reads it bare
        [ordered]@{ state = [string] (Get-LiveField $r 'uploadState'); address = [string] (Get-LiveField $r 'azureStorageUri') } }
    $apps | Add-Member ScriptMethod CommitFile { param($id, $version, $file, $body) $null = Invoke-LiveJson -Client $this.Transport -Request (New-AppsRequest -Name 'CommitFile' -Arguments @{ id = $id; version = $version; file = $file } -Body $body) }
    $apps | Add-Member ScriptMethod UploadBlock { param($address, $block, [byte[]] $bytes)
        $suffix = ([string] (Get-LiveClientRules).apps.blob.block).Replace('{block}', [uri]::EscapeDataString([string] $block))
        $null = Send-LiveRequest -Client $this.Transport -Request (New-AppsBlobRequest -Address $address -Suffix $suffix -Content @{ Bytes = $bytes; ContentType = 'application/octet-stream'; Headers = @{ 'x-ms-blob-type' = 'BlockBlob' } } -What 'the upload of the program') }
    $apps | Add-Member ScriptMethod CommitBlocks { param($address, $blocks)
        $xml = '<?xml version="1.0" encoding="utf-8"?><BlockList>' + (@($blocks | ForEach-Object { "<Latest>$_</Latest>" }) -join '') + '</BlockList>'
        $null = Send-LiveRequest -Client $this.Transport -Request (New-AppsBlobRequest -Address $address -Suffix ([string] (Get-LiveClientRules).apps.blob.list) -Content @{ Body = $xml; ContentType = 'text/plain' } -What 'the end of the upload') }
    return $apps
}
