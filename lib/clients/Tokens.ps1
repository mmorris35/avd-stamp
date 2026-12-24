# Token providers for the live clients (J8a). A provider is a script block: param($Resource) -> the access token string,
# cached in memory per resource until data refresh_skew_seconds before it expires. Nothing here writes a token anywhere.
#
# Stamp identity (Graph, ARM, blob): design v1m section 14 and 18.3. The certificate client assertion is minted by the
# signer the profile allows (signers/Signer.ps1: Select-Signer, Get-SignerInfo, New-Assertion), the same functions the
# 127.0.0.1 assertion endpoint serves to the Terraform providers; then client_credentials with scope <resource>/.default
# (data/live-clients.json token; Learn v2-oauth2-client-creds-grant-flow, second case).
# Operator (OperatorGraph for break-glass; the identity bootstrap client for Graph and ARM): design section 1 names az login
# as the operator's sign-in, and 18.4 NB3/NB5 put break-glass creation under it. The token is `az account get-access-token
# --resource-type <type>` (Learn: az account; data operator.token_arguments per resource), read once per resource, held in
# memory. Only stamp signin starts a sign-in (lib/clients/AzCli.ps1 Invoke-AzSignIn): for every other verb a CLI without one is the named refusal operator-not-signed-in.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..' '..' 'signers' 'Signer.ps1')
. (Join-Path $PSScriptRoot 'AzCli.ps1')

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
    # token request (New-Assertion). An object with Mint(), so it runs in the caller's scope (a closure would not see the
    # dot-sourced functions under the test harness). Tests pass a plain script block instead.
    param([Parameter(Mandatory)][hashtable] $Values)
    $source = [pscustomobject]@{ Values = $Values; Signer = $null; Info = $null }
    $source | Add-Member -MemberType ScriptMethod -Name Mint -Value {
        $v = $this.Values
        $tenant = Get-LiveRequiredValue -Values $v -Key 'tenant_id'
        $clientId = Get-LiveRequiredValue -Values $v -Key 'client_id'
        if ($null -eq $this.Signer) {
            $pair = Get-StampSignerPair -Values $v
            $this.Info = $pair.Info
            $this.Signer = $pair.Signer
        }
        return (New-Assertion -Signer $this.Signer -SignerInfo $this.Info -ClientId $clientId -Audience (Get-AssertionAudience -TenantId $tenant))
    }
    return $source
}

function Get-StampSignerPair {
    <#
      .SYNOPSIS
      The ONE place the signer and its key are found for the stamp identity (the token provider, the Terraform client's
      endpoint, stamp bootstrap and the plan-time identity check): Select-Signer (signers/Signer.ps1) holds the profile's
      signer rule; the key is the values file's signer_thumbprint when given. -DefaultSignerName (bootstrap: data/
      bootstrap.json default_signer) stands in when the values file has no 'signer'; without it the key is required.
      -HeldThumbprints (bootstrap's re-run, without a thumbprint): the certificates the app registration already carries; the
      signer finds the one whose key is on this machine, and never makes another. -Create (bootstrap only, with neither) asks
      the signer to make the key. Returns @{ Signer; Info }.
    #>
    param([Parameter(Mandatory)][hashtable] $Values, [string] $DefaultSignerName, [string[]] $HeldThumbprints, [switch] $Create,
        # The status card and stamp key -List read the certificate on this PC also after it has ended: no refusal for its dates.
        [switch] $AnyDates)
    $profileName = Get-LiveRequiredValue -Values $Values -Key 'profile'
    $signerName = $DefaultSignerName
    if ($Values.ContainsKey('signer') -and -not [string]::IsNullOrWhiteSpace([string] $Values['signer'])) { $signerName = [string] $Values['signer'] }
    if ([string]::IsNullOrWhiteSpace($signerName)) { $signerName = Get-LiveRequiredValue -Values $Values -Key 'signer' }
    $signer = Select-Signer -ProfileName $profileName -Name $signerName
    $options = @{}
    if ($Values.ContainsKey('client_id') -and -not [string]::IsNullOrWhiteSpace([string] $Values['client_id'])) { $options['ClientId'] = [string] $Values['client_id'] }
    if ($Values.ContainsKey('signer_thumbprint') -and -not [string]::IsNullOrWhiteSpace([string] $Values['signer_thumbprint'])) { $options['Thumbprint'] = [string] $Values['signer_thumbprint'] }
    elseif ($HeldThumbprints) { $options['AnyOf'] = $HeldThumbprints }
    elseif ($Create) { $options['Create'] = $true }
    $info = Get-SignerInfo -Signer $signer -Options $options
    $problem = Get-SignerCertificateDateProblem -Certificate $info.Certificate
    if ($problem -and -not $AnyDates) {
        # A certificate that has ended is renewed with stamp key (it runs under the operator's sign-in, so it still works); one
        # that is not valid YET works by itself later, and its text says so.
        $ended = ($info.Certificate.NotAfter.ToUniversalTime() -le [datetime]::UtcNow)
        throw (New-Refusal 'signer-certificate-dates' "refused: $problem$(if ($ended) { '. The stamp''s own sign-in has ended: run stamp key to give this computer a new key' })")
    }
    return [pscustomobject]@{ Signer = $signer; Info = $info }
}

function New-StampSignerSource {
    # The signer entry of the client set (lib/Clients.ps1): Pair($values, $create, $held) -> @{ Signer; Info } through
    # Get-StampSignerPair ($held: the thumbprints an existing app carries, bootstrap only); -SignerSource (tests) answers instead. The fake set has the same method (tests/pester/fakes/Clients.ps1).
    # For stamp key and the status card (lib/identity/Key.ps1), every one through the same Get-StampSignerPair:
    #   Find($values)                   the key the values file names, also when its certificate has ended; $null when it is not on this PC
    #   Open($values, $name, $thumb)    one named key of one signer on this PC
    #   New($values, $name)             a NEW key with the signer $name (data/key.json signer), whatever the values file names
    #   Local($values)                  the stamp's own certificates on this PC (signers/Signer.ps1 Get-LocalSignerCertificates)
    #   Token($values, $pair, $resource) one token for one resource with THAT key alone; nothing is cached or kept
    #   Remove($values, $thumb)         deletes that certificate from this PC with its private key
    param([scriptblock] $SignerSource, [scriptblock] $Transport)
    $source = [pscustomobject]@{ kind = 'live'; name = 'Signer'; Override = $SignerSource; Transport = $Transport }
    $source | Add-Member -MemberType ScriptMethod -Name Pair -Value {
        param([hashtable] $values, [bool] $create, [string[]] $held)
        if ($null -ne $this.Override) { return (& $this.Override) }
        if ($create -or $held) { return (Get-StampSignerPair -Values $values -DefaultSignerName ([string] (Get-StampData 'bootstrap').default_signer) -HeldThumbprints $held -Create:$create) }
        return (Get-StampSignerPair -Values $values)
    }
    $source | Add-Member -MemberType ScriptMethod -Name Find -Value {
        param([hashtable] $values)
        if ($null -ne $this.Override) { return (& $this.Override 'find' $values) }
        if (-not $values.ContainsKey('signer_thumbprint') -or [string]::IsNullOrWhiteSpace([string] $values['signer_thumbprint'])) { return $null }
        try { return (Get-StampSignerPair -Values $values -AnyDates) } catch { return $null }
    }
    $source | Add-Member -MemberType ScriptMethod -Name Open -Value {
        param([hashtable] $values, [string] $name, [string] $thumbprint)
        if ($null -ne $this.Override) { return (& $this.Override 'open' $values $name $thumbprint) }
        return (Get-StampSignerPair -Values (Get-KeyValuesFor -Values $values -SignerName $name -Thumbprint $thumbprint))
    }
    $source | Add-Member -MemberType ScriptMethod -Name New -Value {
        param([hashtable] $values, [string] $name)
        if ($null -ne $this.Override) { return (& $this.Override 'new' $values $name) }
        return (Get-StampSignerPair -Values (Get-KeyValuesFor -Values $values -SignerName $name -Thumbprint '') -Create)
    }
    $source | Add-Member -MemberType ScriptMethod -Name Local -Value {
        param([hashtable] $values)
        if ($null -ne $this.Override) { return @(& $this.Override 'local' $values) }
        return @(Get-LocalSignerCertificates -ClientId (Get-LiveRequiredValue -Values $values -Key 'client_id'))
    }
    $source | Add-Member -MemberType ScriptMethod -Name Token -Value {
        param([hashtable] $values, $pair, [string] $resource)
        return (Request-StampKeyToken -Values $values -Pair $pair -Resource $resource -Transport $this.Transport)
    }
    $source | Add-Member -MemberType ScriptMethod -Name Remove -Value {
        param([hashtable] $values, [string] $thumbprint)
        if ($null -ne $this.Override) { return (& $this.Override 'remove' $values $thumbprint) }
        return (Remove-LocalSignerCertificate -ClientId (Get-LiveRequiredValue -Values $values -Key 'client_id') -Thumbprint $thumbprint)
    }
    return $source
}

function Get-KeyValuesFor {
    # A copy of the values with another signer and key named, for Get-StampSignerPair: the ONE lookup stays the one lookup.
    param([Parameter(Mandatory)][hashtable] $Values, [Parameter(Mandatory)][string] $SignerName, [AllowEmptyString()][string] $Thumbprint)
    $copy = @{}
    foreach ($k in @($Values.Keys)) { $copy[$k] = $Values[$k] }
    $copy['signer'] = $SignerName
    $copy['signer_thumbprint'] = $Thumbprint
    return $copy
}

function Request-StampKeyToken {
    <#
      .SYNOPSIS
      stamp key, steps 3 and the proof after a removal: ONE token for ONE resource (data/live-clients.json token.scopes) with
      the given key alone, through the same request the token provider makes (Request-StampAccessToken). The token is dropped
      at once; only that it came is the result. A refusal is the token request's own (token-request-failed, with Microsoft's text).
    #>
    param([Parameter(Mandatory)][hashtable] $Values, [Parameter(Mandatory)] $Pair, [Parameter(Mandatory)][string] $Resource, [scriptblock] $Transport)
    if (-not $Transport) { $Transport = { param($Request) Invoke-LiveHttpTransport -Request $Request } }
    $scope = [string] (Get-LiveField (Get-LiveClientRules).token.scopes $Resource)
    if (-not $scope) { throw (New-Refusal 'token-resource' "refused: no token scope named '$Resource' in data/live-clients.json") }
    $source = [pscustomobject]@{ Values = $Values; Signer = $Pair.Signer; Info = $Pair.Info }
    $source | Add-Member -MemberType ScriptMethod -Name Mint -Value {
        $tenant = Get-LiveRequiredValue -Values $this.Values -Key 'tenant_id'
        $clientId = Get-LiveRequiredValue -Values $this.Values -Key 'client_id'
        return (New-Assertion -Signer $this.Signer -SignerInfo $this.Info -ClientId $clientId -Audience (Get-AssertionAudience -TenantId $tenant))
    }
    $null = Request-StampAccessToken -Values $Values -Scope $scope -AssertionSource $source -Transport $Transport
    return $true
}

function Get-MintedAssertion {
    # A fresh assertion from a source: a plain script block (tests) or an object with Mint() (the signer path).
    param([Parameter(Mandatory)] $Source)
    if ($Source -is [scriptblock]) { return [string] (& $Source) }
    return [string] $Source.Mint()
}

function Get-TokenErrorText {
    # What the token endpoint said: error and error_description on one line, bounded. It names a code (AADSTS...), the app id, a
    # certificate thumbprint and the trace ids; anything shaped like a token is cut out in case it is ever echoed.
    param([Parameter(Mandatory)] $Response)
    try { $j = ([string] $Response.body) | ConvertFrom-Json -Depth 8 } catch { return "HTTP $($Response.status), no readable error" }
    $text = ("$(Get-LiveField $j 'error'): $(Get-LiveField $j 'error_description')" -replace '\s+', ' ' -replace 'eyJ[A-Za-z0-9_.-]+', '<cut>').Trim()
    return $text.Substring(0, [math]::Min($text.Length, 900))
}

function Get-AssertionSelfCheck {
    # After a refused sign-in, the causes this machine can rule out by itself: the assertion against the signer's own certificate
    # (Test-ClientAssertion: the key belongs to the certificate, the claims are right) and this machine's clock against the
    # endpoint's Date header. Returns lines; it never throws and never prints the assertion. Callers wrap in @().
    param([Parameter(Mandatory)][string] $Assertion, [AllowNull()] $AssertionSource, [Parameter(Mandatory)] $Response, [Parameter(Mandatory)][string] $ClientId, [Parameter(Mandatory)][string] $TenantId)
    $info = if ($AssertionSource -isnot [scriptblock]) { Get-LiveField $AssertionSource 'Info' } else { $null }
    if ($null -ne $info) {
        $check = Test-ClientAssertion -Jwt $Assertion -Certificate $info.Certificate -ClientId $ClientId -Audience (Get-AssertionAudience -TenantId $TenantId)
        $problem = Get-SignerCertificateDateProblem -Certificate $info.Certificate
        if ($problem) { $problem }
        "signed with certificate $($info.Thumbprint); algorithm $(Get-LiveField $check.Header 'alg'); verifies on this machine: $($check.Valid)$(if (-not $check.Valid) { " ($(@($check.Reasons) -join '; '))" })"
    }
    $server = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse([string] (Get-LiveResponseHeader -Response $Response -Name 'Date'), [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref] $server)) {
        "this machine's clock is $([int] [math]::Round(([datetimeoffset]::UtcNow - $server).TotalSeconds)) s ahead of Microsoft's (minus is behind; a gap of minutes gets a sign-in refused)"
    }
}

function Request-StampAccessToken {
    # One client_credentials request with a certificate assertion. Returns @{ token; expires_at (epoch) }.
    param([Parameter(Mandatory)][hashtable] $Values, [Parameter(Mandatory)][string] $Scope, [Parameter(Mandatory)] $AssertionSource, [Parameter(Mandatory)][scriptblock] $Transport)
    $rules = (Get-LiveClientRules).token
    $tenant = Get-LiveRequiredValue -Values $Values -Key 'tenant_id'
    $clientId = Get-LiveRequiredValue -Values $Values -Key 'client_id'
    if ($tenant -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { throw (New-Refusal 'tenant-id-shape' "refused: tenant_id '$tenant' is not a lowercase GUID") }
    $assertion = Get-MintedAssertion -Source $AssertionSource
    if ([string]::IsNullOrWhiteSpace($assertion)) { throw (New-Refusal 'assertion-empty' 'refused: the signer returned no client assertion') }
    $form = @(
        "scope=$([uri]::EscapeDataString($Scope))",
        "client_id=$([uri]::EscapeDataString($clientId))",
        "client_assertion_type=$([uri]::EscapeDataString([string] $rules.client_assertion_type))",
        "client_assertion=$([uri]::EscapeDataString($assertion))",
        "grant_type=$([uri]::EscapeDataString([string] $rules.grant_type))"
    ) -join '&'
    $url = ([string] $rules.endpoint_template).Replace('{tenant_id}', $tenant)
    $request = [ordered]@{ method = 'POST'; url = $url; headers = @{}; body = $form; content_type = 'application/x-www-form-urlencoded'; what = "token request for $Scope" }
    try { $response = & $Transport $request }
    catch { throw (New-Refusal 'token-request-failed' "refused: the token request for $Scope could not be sent: $($_.Exception.GetType().Name)") }
    finally { $request = $null; $form = $null }
    $status = [int] $response.status
    if ($status -lt 200 -or $status -ge 300) {
        $said = Get-TokenErrorText -Response $response
        Write-StampLog "token request for $Scope`: $status. Microsoft says: $said"
        foreach ($line in @(Get-AssertionSelfCheck -Assertion $assertion -AssertionSource $AssertionSource -Response $response -ClientId $clientId -TenantId $tenant)) { Write-StampLog "sign-in check: $line" }
        throw (New-Refusal 'token-request-failed' "refused: the token request for $Scope answered $status; the stamp identity could not sign in. Microsoft says: $said")
    }
    $assertion = $null
    $j = ConvertFrom-LiveJson -Response $response -What "token request for $Scope"
    $token = [string] (Get-LiveField $j 'access_token')
    $expiresIn = Get-LiveField $j 'expires_in'
    if ([string]::IsNullOrWhiteSpace($token) -or $null -eq $expiresIn) { throw (New-Refusal 'token-response-shape' "refused: the token response for $Scope carries no access_token or expires_in") }
    return @{ token = $token; expires_at = (Get-TokenEpochNow) + [long] $expiresIn }
}

function New-StampTokenProvider {
    # Get($Resource) -> token for data token.scopes[$Resource], cached per resource in memory (the Cache property).
    param([Parameter(Mandatory)][hashtable] $Values, $AssertionSource, [Parameter(Mandatory)][scriptblock] $Transport)
    if ($null -eq $AssertionSource) { $AssertionSource = New-StampAssertionSource -Values $Values }
    $provider = [pscustomobject]@{ kind = 'stamp-identity'; Values = $Values; Source = $AssertionSource; Transport = $Transport; Cache = @{} }
    $provider | Add-Member -MemberType ScriptMethod -Name Get -Value {
        param([string] $Resource)
        $rules = (Get-LiveClientRules).token
        $scope = [string] (Get-LiveField $rules.scopes $Resource)
        if (-not $scope) { throw (New-Refusal 'token-resource' "refused: no token scope named '$Resource' in data/live-clients.json") }
        $now = Get-TokenEpochNow
        if ($this.Cache.ContainsKey($Resource) -and ([long] $this.Cache[$Resource].expires_at - [int] $rules.refresh_skew_seconds) -gt $now) { return $this.Cache[$Resource].token }
        $this.Cache[$Resource] = Request-StampAccessToken -Values $this.Values -Scope $scope -AssertionSource $this.Source -Transport $this.Transport
        return $this.Cache[$Resource].token
    }
    return $provider
}

function Request-OperatorAccessToken {
    # `az account get-access-token --resource-type <type>` as an argument list (no shell), under the operator's own az login;
    # the list for each resource is data operator.token_arguments.
    param([Parameter(Mandatory)][scriptblock] $AzInvoker, [Parameter(Mandatory)][string] $Resource)
    $rules = (Get-LiveClientRules).operator
    $arguments = Get-LiveField $rules.token_arguments $Resource
    if ($null -eq $arguments) { throw (New-Refusal 'token-resource' "refused: no operator token arguments for '$Resource' in data/live-clients.json operator.token_arguments") }
    $r = & $AzInvoker @([string[]] $arguments)
    if ([int] $r.exit -ne 0) {
        throw (New-Refusal 'operator-not-signed-in' "refused: az account get-access-token exited $($r.exit): $(Get-AzFirstErrorLine ([string] $r.stderr)). Run stamp signin first (az login for the values file's tenant; the only place the stamp starts a sign-in)")
    }
    $j = ConvertFrom-AzOutput -Text ([string] $r.stdout) -What 'az account get-access-token'
    $token = [string] (Get-LiveField $j ([string] $rules.token_fields.access_token))
    $expires = Get-LiveField $j ([string] $rules.token_fields.expires_on_epoch)
    if ([string]::IsNullOrWhiteSpace($token) -or $null -eq $expires) { throw (New-Refusal 'operator-token-shape' 'refused: az account get-access-token returned no accessToken or expires_on') }
    return @{ token = $token; expires_at = [long] $expires }
}

function New-OperatorTokenProvider {
    # Get($Resource) -> the operator's delegated token for that resource from az, cached in memory per resource for the run.
    # -Resources is the list the provider may serve: data operator.stamp_resources (Graph only) for the stamp's OperatorGraph
    # client, operator.bootstrap_resources (Graph and ARM) for the identity bootstrap client. Anything else is token-resource.
    param([scriptblock] $AzInvoker, [string[]] $Resources)
    if (-not $AzInvoker) { $AzInvoker = { param([string[]] $Arguments) Invoke-AzCliProcess -Arguments $Arguments } }
    if ($null -eq $Resources -or $Resources.Count -eq 0) { $Resources = @((Get-LiveClientRules).operator.stamp_resources) }
    $provider = [pscustomobject]@{ kind = 'operator'; AzInvoker = $AzInvoker; Resources = @($Resources); Cache = @{} }
    $provider | Add-Member -MemberType ScriptMethod -Name Get -Value {
        param([string] $Resource)
        if ($Resource -cnotin $this.Resources) { throw (New-Refusal 'token-resource' "refused: the operator's sign-in is used for $($this.Resources -join ' and ') only, not '$Resource'") }
        $skew = [int] (Get-LiveClientRules).token.refresh_skew_seconds
        if ($this.Cache.ContainsKey($Resource) -and ([long] $this.Cache[$Resource].expires_at - $skew) -gt (Get-TokenEpochNow)) { return $this.Cache[$Resource].token }
        $this.Cache[$Resource] = Request-OperatorAccessToken -AzInvoker $this.AzInvoker -Resource $Resource
        return $this.Cache[$Resource].token
    }
    return $provider
}

function Get-TokenScopes {
    # The scp claim of a delegated token, split on spaces. The token is read in memory and not kept.
    param([Parameter(Mandatory)][string] $Token)
    try { $decoded = ConvertFrom-Jwt -Jwt $Token } catch { throw (New-Refusal 'operator-token-shape' 'refused: the operator token is not a JWT; its scopes cannot be read') }
    $scp = [string] (Get-LiveField $decoded.Claims 'scp')
    return @($scp -split ' ' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}
