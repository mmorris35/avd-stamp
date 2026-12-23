# The live client for the identity bootstrap plan and the fleet identity tools (J9; fleet identity design v2 section 6,
# review point "one Graph transport"). It implements the plan's Invoke(method, url, bodyJson), List(url) and AccountShow()
# on the ONE REST transport, lib/clients/Http.ps1 Send-LiveRequest: paging, Retry-After, redirects, named refusals and the
# token all live there. The token is the operator's own delegated sign-in (lib/clients/Tokens.ps1 New-OperatorTokenProvider,
# `az account get-access-token` per resource), held in memory; this file never sees it. The fake stays the test client
# (tests/pester/fakes/FleetIdentityAzure.ps1, tests/pester/fakes/IdentityGraph.ps1).
# Rules (allowed endpoints and their token resource, methods, the directory-replication retry) are data/bootstrap-client.json.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..' 'clients' 'Http.ps1')
. (Join-Path $PSScriptRoot '..' 'clients' 'Tokens.ps1')

function Get-BootstrapClientRules {
    $rules = Get-StampData 'bootstrap-client'
    foreach ($key in 'endpoints', 'methods', 'retry') {
        if (-not $rules.ContainsKey($key)) { throw (New-Refusal 'bootstrap-data-incomplete' "refused: data/bootstrap-client.json lacks '$key'") }
    }
    return $rules
}

function Resolve-BootstrapResource {
    # The token resource for a URL, by its data-listed endpoint prefix: the URL's PARSED scheme, host and port must equal the
    # prefix's (J12 check 11: a host such as graph.microsoft.com.evil.example, or a string prefix trick, refuses), then its
    # path must start with the prefix's path; the LONGEST matching prefix wins (the Conditional Access paths go to the
    # operator's own sign-in, the rest of Graph to the CLI's token). Anything else is refused before any request is built.
    param([Parameter(Mandatory)][string] $Url, [Parameter(Mandatory)] $Rules)
    $target = $null
    if (-not [uri]::TryCreate($Url, [System.UriKind]::Absolute, [ref] $target)) { throw (New-Refusal 'bootstrap-url' "refused: '$(($Url -split '\?')[0])' is not an absolute URL") }
    $best = $null
    $bestLength = -1
    foreach ($prefix in @($Rules.endpoints.Keys)) {
        $p = $null
        if (-not [uri]::TryCreate([string] $prefix, [System.UriKind]::Absolute, [ref] $p)) { continue }
        if ($target.Scheme -ne $p.Scheme -or $target.Port -ne $p.Port) { continue }
        if (-not [string]::Equals($target.DnsSafeHost, $p.DnsSafeHost, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not $target.AbsolutePath.StartsWith($p.AbsolutePath, [System.StringComparison]::Ordinal)) { continue }
        if ($p.AbsolutePath.Length -gt $bestLength) { $bestLength = $p.AbsolutePath.Length; $best = [string] $Rules.endpoints[$prefix] }
    }
    if ($null -ne $best) { return $best }
    throw (New-Refusal 'bootstrap-url' "refused: '$(($Url -split '\?')[0])' is not under an allowed endpoint (data/bootstrap-client.json endpoints: scheme, host and port must equal, then the path prefix)")
}

function New-BootstrapRequest {
    # One request object for the transport: method from the data list, resource from the URL prefix, single spaces in a
    # query (an OData filter) percent-encoded, a line break or a run of spaces refused.
    param([Parameter(Mandatory)][string] $Method, [Parameter(Mandatory)][string] $Url, [AllowNull()][AllowEmptyString()][string] $BodyJson, [Parameter(Mandatory)] $Rules)
    $m = $Method.ToUpperInvariant()
    if (@($Rules.methods) -cnotcontains $m) { throw (New-Refusal 'bootstrap-method' "refused: '$Method' is not one of: $(@($Rules.methods) -join ', ') (data/bootstrap-client.json methods)") }
    if ($Url -match '\s{2,}|[\r\n]') { throw (New-Refusal 'bootstrap-url' 'refused: the URL carries a line break or a run of spaces') }
    $resource = Resolve-BootstrapResource -Url $Url -Rules $Rules
    $body = if ([string]::IsNullOrEmpty($BodyJson)) { $null } else { $BodyJson }
    return New-LiveRequest -Method $m -Url $Url.Replace(' ', '%20') -Body $body -Resource $resource -What "bootstrap $m $(($Url -split '\?')[0])"
}

function Test-BootstrapRetryable {
    # Whether a refusal names one of the data retry error codes (a role assignment made seconds after its principal was
    # created fails with PrincipalNotFound while the directory replicates).
    param([Parameter(Mandatory)][string] $Message, [Parameter(Mandatory)] $Rules)
    foreach ($code in @($Rules.retry.error_codes)) { if ($Message.Contains([string] $code)) { return $true } }
    return $false
}

function Invoke-BootstrapRequest {
    # One request through the transport; the data-listed error codes are retried the data number of times, sleeping the
    # data seconds; any other refusal is rethrown as the transport named it (the message carries the error code, never the token).
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Method, [Parameter(Mandatory)][string] $Url, [AllowNull()][AllowEmptyString()][string] $BodyJson)
    $rules = $Client.Rules
    $request = New-BootstrapRequest -Method $Method -Url $Url -BodyJson $BodyJson -Rules $rules
    $attempt = 0
    while ($true) {
        $attempt++
        try { return (Invoke-LiveJson -Client $Client.Transport -Request $request) }
        catch [StampRefusal] {
            if ((Test-BootstrapRetryable -Message $_.Exception.Message -Rules $rules) -and $attempt -le [int] $rules.retry.attempts) {
                Write-StampLog "$($request.what): $($_.Exception.Reason), retrying in $($rules.retry.wait_seconds) s (attempt $attempt of $($rules.retry.attempts); data/bootstrap-client.json retry)"
                & $Client.Transport.Sleeper ([int] $rules.retry.wait_seconds)
                continue
            }
            throw
        }
    }
}

function New-BootstrapClient {
    <#
      .SYNOPSIS
      The live client: Invoke(method, url, bodyJson) and List(url) for the plan and the fleet identity tools, AccountShow()
      for the account guard. -Transport, -AzInvoker and -Sleeper exist for tests (a scripted transport receives the request
      as the transport sends it and answers {status; headers; body}; an invoker receives the az argument list and returns
      exit, stdout, stderr); the defaults are the live wire, the az process and Start-Sleep.
    #>
    param([scriptblock] $Transport, [scriptblock] $AzInvoker, [scriptblock] $Sleeper, $TokenProvider)
    # J12: -TokenProvider is the shared operator provider (CLI token for graph and arm; the operator's own Graph sign-in for
    # graph_operator); without one, a CLI-only provider is built as before.
    $provider = if ($null -ne $TokenProvider) { $TokenProvider } else { New-OperatorTokenProvider -AzInvoker $AzInvoker -Resources @((Get-LiveClientRules).operator.bootstrap_resources) }
    $client = [pscustomobject]@{
        Kind      = 'bootstrap'
        Rules     = (Get-BootstrapClientRules)
        Transport = (New-LiveTransportClient -TokenProvider $provider -Transport $Transport -Sleeper $Sleeper)
        AzInvoker = $provider.AzInvoker
    }
    $client | Add-Member -MemberType ScriptMethod -Name Invoke -Value {
        param([string] $Method, [string] $Url, [string] $BodyJson)
        return (Invoke-BootstrapRequest -Client $this -Method $Method -Url $Url -BodyJson $BodyJson)
    }
    $client | Add-Member -MemberType ScriptMethod -Name List -Value {
        # A Graph or ARM collection to its end (Invoke-LivePagedList: @odata.nextLink and nextLink, the data paging caps). Callers wrap the result in @().
        param([string] $Url)
        return @(Invoke-LivePagedList -Client $this.Transport -Request (New-BootstrapRequest -Method 'GET' -Url $Url -BodyJson $null -Rules $this.Rules))
    }
    $client | Add-Member -MemberType ScriptMethod -Name AccountShow -Value {
        return (Invoke-AzAccountShow -AzInvoker $this.AzInvoker)
    }
    $client | Add-Member -MemberType ScriptMethod -Name GetScopes -Value {
        # J12: the scp claim of the token that would serve this URL (the resource by data prefix), read in memory and not kept.
        # Callers wrap the result in @(). For the operator's own sign-in this is the first call that opens the browser.
        param([string] $Url)
        $token = $this.Transport.TokenProvider.Get((Resolve-BootstrapResource -Url $Url -Rules $this.Rules))
        try { return @(Get-TokenScopes -Token ([string] $token)) } finally { $token = $null }
    }
    return $client
}
