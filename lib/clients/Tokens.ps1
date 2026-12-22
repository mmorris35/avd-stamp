# Token providers for the live clients (J8a). A provider is a script block: param($Resource) -> the access token string,
# cached in memory per resource until data refresh_skew_seconds before it expires. Nothing here writes a token anywhere.
#
# Stamp identity (Graph, ARM, blob): design v1m section 14 and 18.3. The certificate client assertion is minted by the
# signer the profile allows (signers/Signer.ps1: Select-Signer, Get-SignerInfo, New-Assertion), the same functions the
# 127.0.0.1 assertion endpoint serves to the Terraform providers; then client_credentials with scope <resource>/.default
# (data/live-clients.json token; Learn v2-oauth2-client-creds-grant-flow, second case).
# Operator (OperatorGraph, break-glass only): design section 1 names az login as the operator's sign-in, and 18.4 NB3/NB5
# put break-glass creation under it. The token is `az account get-access-token --resource-type ms-graph` (Learn: az account),
# read once, held in memory. The stamp never starts a sign-in: a CLI without one is the named refusal operator-not-signed-in.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..' '..' 'signers' 'Signer.ps1')
. (Join-Path $PSScriptRoot '..' 'identity' 'AzRestClient.ps1')

function Get-LiveRequiredValue {
    param([Parameter(Mandatory)][hashtable] $Values, [Parameter(Mandatory)][string] $Key)
    if (-not $Values.ContainsKey($Key) -or [string]::IsNullOrWhiteSpace([string] $Values[$Key])) {
        throw (New-Refusal 'values-missing-key' "refused: the values file has no '$Key' (data/live-clients.json values_keys): the live clients cannot sign in without it")
    }
    return [string] $Values[$Key]
}

function Get-TokenEpochNow { return [long] [math]::Floor(([datetime]::UtcNow - [datetime]::UnixEpoch).TotalSeconds) }

function New-StampAssertionSource {
    # The default assertion source: the profile's allowed signer, its key found once (Get-SignerInfo), a fresh assertion per
    # token request (New-Assertion). Returns a script block with no parameters.
    param([Parameter(Mandatory)][hashtable] $Values)
    $state = @{ Signer = $null; Info = $null }
    return {
        $tenant = Get-LiveRequiredValue -Values $Values -Key 'tenant_id'
        $clientId = Get-LiveRequiredValue -Values $Values -Key 'client_id'
        if ($null -eq $state.Signer) {
            $profileName = Get-LiveRequiredValue -Values $Values -Key 'profile'
            $signerName = Get-LiveRequiredValue -Values $Values -Key 'signer'
            $state.Signer = Select-Signer -ProfileName $profileName -Name $signerName
            $options = @{ ClientId = $clientId }
            if ($Values.ContainsKey('signer_thumbprint') -and -not [string]::IsNullOrWhiteSpace([string] $Values['signer_thumbprint'])) { $options['Thumbprint'] = [string] $Values['signer_thumbprint'] }
            $state.Info = Get-SignerInfo -Signer $state.Signer -Options $options
        }
        return (New-Assertion -Signer $state.Signer -SignerInfo $state.Info -ClientId $clientId -Audience (Get-AssertionAudience -TenantId $tenant))
    }.GetNewClosure()
}

function Request-StampAccessToken {
    # One client_credentials request with a certificate assertion. Returns @{ token; expires_at (epoch) }.
    param([Parameter(Mandatory)][hashtable] $Values, [Parameter(Mandatory)][string] $Scope, [Parameter(Mandatory)][scriptblock] $AssertionSource, [Parameter(Mandatory)][scriptblock] $Transport)
    $rules = (Get-LiveClientRules).token
    $tenant = Get-LiveRequiredValue -Values $Values -Key 'tenant_id'
    $clientId = Get-LiveRequiredValue -Values $Values -Key 'client_id'
    if ($tenant -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { throw (New-Refusal 'tenant-id-shape' "refused: tenant_id '$tenant' is not a lowercase GUID") }
    $assertion = [string] (& $AssertionSource)
    if ([string]::IsNullOrWhiteSpace($assertion)) { throw (New-Refusal 'assertion-empty' 'refused: the signer returned no client assertion') }
    $form = @(
        "scope=$([uri]::EscapeDataString($Scope))",
        "client_id=$([uri]::EscapeDataString($clientId))",
        "client_assertion_type=$([uri]::EscapeDataString([string] $rules.client_assertion_type))",
        "client_assertion=$([uri]::EscapeDataString($assertion))",
        "grant_type=$([uri]::EscapeDataString([string] $rules.grant_type))"
    ) -join '&'
    $assertion = $null
    $url = ([string] $rules.endpoint_template).Replace('{tenant_id}', $tenant)
    $request = [ordered]@{ method = 'POST'; url = $url; headers = @{}; body = $form; content_type = 'application/x-www-form-urlencoded'; what = "token request for $Scope" }
    try { $response = & $Transport $request }
    catch { throw (New-Refusal 'token-request-failed' "refused: the token request for $Scope could not be sent: $($_.Exception.GetType().Name)") }
    finally { $request = $null; $form = $null }
    $status = [int] $response.status
    if ($status -lt 200 -or $status -ge 300) {
        $code = 'HTTP ' + $status
        try { $j = ([string] $response.body) | ConvertFrom-Json -Depth 8; $e = [string] (Get-LiveField $j 'error'); if ($e) { $code = $e } } catch { }
        throw (New-Refusal 'token-request-failed' "refused: the token request for $Scope answered $status ($code); the stamp identity could not sign in")
    }
    $j = ConvertFrom-LiveJson -Response $response -What "token request for $Scope"
    $token = [string] (Get-LiveField $j 'access_token')
    $expiresIn = Get-LiveField $j 'expires_in'
    if ([string]::IsNullOrWhiteSpace($token) -or $null -eq $expiresIn) { throw (New-Refusal 'token-response-shape' "refused: the token response for $Scope carries no access_token or expires_in") }
    return @{ token = $token; expires_at = (Get-TokenEpochNow) + [long] $expiresIn }
}

function New-StampTokenProvider {
    # param($Resource) -> token for data token.scopes[$Resource], cached per resource in memory.
    param([Parameter(Mandatory)][hashtable] $Values, [scriptblock] $AssertionSource, [Parameter(Mandatory)][scriptblock] $Transport)
    if (-not $AssertionSource) { $AssertionSource = New-StampAssertionSource -Values $Values }
    $cache = @{}
    return {
        param([string] $Resource)
        $rules = (Get-LiveClientRules).token
        $scope = [string] (Get-LiveField $rules.scopes $Resource)
        if (-not $scope) { throw (New-Refusal 'token-resource' "refused: no token scope named '$Resource' in data/live-clients.json") }
        $now = Get-TokenEpochNow
        if ($cache.ContainsKey($Resource) -and ([long] $cache[$Resource].expires_at - [int] $rules.refresh_skew_seconds) -gt $now) { return $cache[$Resource].token }
        $cache[$Resource] = Request-StampAccessToken -Values $Values -Scope $scope -AssertionSource $AssertionSource -Transport $Transport
        return $cache[$Resource].token
    }.GetNewClosure()
}

function Request-OperatorAccessToken {
    # `az account get-access-token --resource-type ms-graph` as an argument list (no shell), under the operator's own az login.
    param([Parameter(Mandatory)][scriptblock] $AzInvoker)
    $rules = (Get-LiveClientRules).operator
    $r = & $AzInvoker @([string[]] $rules.token_arguments)
    if ([int] $r.exit -ne 0) {
        throw (New-Refusal 'operator-not-signed-in' "refused: az account get-access-token exited $($r.exit): $(Get-AzFirstErrorLine ([string] $r.stderr)). The operator signs in with az login first (design section 1); the stamp never starts a sign-in")
    }
    $j = ConvertFrom-AzOutput -Text ([string] $r.stdout) -What 'az account get-access-token'
    $token = [string] (Get-LiveField $j ([string] $rules.token_fields.access_token))
    $expires = Get-LiveField $j ([string] $rules.token_fields.expires_on_epoch)
    if ([string]::IsNullOrWhiteSpace($token) -or $null -eq $expires) { throw (New-Refusal 'operator-token-shape' 'refused: az account get-access-token returned no accessToken or expires_on') }
    return @{ token = $token; expires_at = [long] $expires }
}

function New-OperatorTokenProvider {
    param([scriptblock] $AzInvoker)
    if (-not $AzInvoker) { $AzInvoker = { param([string[]] $Arguments) Invoke-AzCliProcess -Arguments $Arguments } }
    $cache = @{}
    return {
        param([string] $Resource)
        if ($Resource -ne 'graph') { throw (New-Refusal 'token-resource' "refused: the operator's sign-in is used for Graph only, not '$Resource'") }
        $skew = [int] (Get-LiveClientRules).token.refresh_skew_seconds
        if ($cache.ContainsKey('graph') -and ([long] $cache['graph'].expires_at - $skew) -gt (Get-TokenEpochNow)) { return $cache['graph'].token }
        $cache['graph'] = Request-OperatorAccessToken -AzInvoker $AzInvoker
        return $cache['graph'].token
    }.GetNewClosure()
}

function Get-TokenScopes {
    # The scp claim of a delegated token, split on spaces. The token is read in memory and not kept.
    param([Parameter(Mandatory)][string] $Token)
    try { $decoded = ConvertFrom-Jwt -Jwt $Token } catch { throw (New-Refusal 'operator-token-shape' 'refused: the operator token is not a JWT; its scopes cannot be read') }
    $scp = [string] (Get-LiveField $decoded.Claims 'scp')
    return @($scp -split ' ' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}
