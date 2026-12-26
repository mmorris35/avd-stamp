# The one REST transport for the live clients (J8a). Every Graph, ARM and blob request is built as a plain request
# object (method, url, headers without the token, body) by the client that owns it, then sent through Send-LiveRequest:
# the token is added here, right before the wire, and never appears in a log line, a thrown message, a file or argv.
# Rules (retry status codes, Retry-After cap, paging caps, timeout) are data/live-clients.json "http". Redirects are never
# followed (AllowAutoRedirect off): any 3xx is the named refusal redirected, on the token path and the egress path alike.
# Tests replace the transport with a scripted one (-Transport): it receives the request (with the Authorization
# header) and answers {status; headers; body}. The default transport is one System.Net.Http.HttpClient.
Set-StrictMode -Version Latest

function Get-LiveClientRules {
    # data/live-clients.json, read once per process.
    if (-not (Get-Variable -Name LiveClientRules -Scope Script -ErrorAction SilentlyContinue) -or $null -eq $script:LiveClientRules) {
        $script:LiveClientRules = Get-StampData 'live-clients'
    }
    return $script:LiveClientRules
}

function Get-LiveField {
    # A field from a hashtable or a pscustomobject (JSON arrives either way), or $null when absent.
    param([AllowNull()] $Object, [Parameter(Mandatory)][string] $Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return $(if ($Object.Contains($Name)) { $Object[$Name] } else { $null }) }
    $p = $Object.PSObject.Properties[$Name]
    return $(if ($null -ne $p) { $p.Value } else { $null })
}

function Test-LiveField {
    # Whether the field exists at all (an empty array is present but unrolls to nothing through Get-LiveField).
    param([AllowNull()] $Object, [Parameter(Mandatory)][string] $Name)
    if ($null -eq $Object) { return $false }
    if ($Object -is [System.Collections.IDictionary]) { return [bool] $Object.Contains($Name) }
    return ($null -ne $Object.PSObject.Properties[$Name])
}

function ConvertTo-ODataLiteral {
    # A string inside an OData $filter: single quotes doubled (OData ABNF: SQUOTE-in-string is SQUOTE SQUOTE), then
    # URL-escaped, so a display name with a quote never ends the literal early.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Value)
    if ($Value -match '[\r\n]') { throw (New-Refusal 'odata-literal' 'refused: a filter value carries a line break') }
    return [uri]::EscapeDataString($Value.Replace("'", "''"))
}

function New-LiveRequest {
    # The request object every client builds. Headers never include Authorization: Send-LiveRequest adds it.
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PATCH', 'PUT', 'DELETE')][string] $Method,
        [Parameter(Mandatory)][string] $Url,
        [hashtable] $Headers = @{},
        [AllowNull()][AllowEmptyString()][string] $Body,
        [AllowNull()][byte[]] $Bytes,
        [string] $ContentType = 'application/json',
        [Parameter(Mandatory)][string] $Resource,
        [Parameter(Mandatory)][string] $What
    )
    if ($Url -match '\s|[\r\n]') { throw (New-Refusal 'request-url' "refused: the URL for $What carries whitespace") }
    foreach ($k in @($Headers.Keys)) {
        if ($k -ieq 'Authorization') { throw (New-Refusal 'request-header' "refused: $What tried to set Authorization itself; the transport owns the token") }
    }
    $request = [ordered]@{ method = $Method; url = $Url; headers = $Headers; body = $Body; content_type = $ContentType; resource = $Resource; what = $What }
    if ($null -ne $Bytes) { $request['bytes'] = $Bytes }   # a file's content (the upload of a program), sent as it is
    return $request
}

function Get-LiveHttpClient {
    if (-not (Get-Variable -Name LiveHttpClient -Scope Script -ErrorAction SilentlyContinue) -or $null -eq $script:LiveHttpClient) {
        $rules = Get-LiveClientRules
        # Review N1: no request follows a redirect on its own. A 3xx comes back as a status and is refused by name downstream
        # (Assert-LiveNotRedirected), so a token or an egress read never silently travels to a second location.
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $script:LiveHttpHandler = $handler
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [timespan]::FromSeconds([int] $rules.http.timeout_seconds)
        $null = $client.DefaultRequestHeaders.UserAgent.TryParseAdd([string] $rules.http.user_agent)
        $script:LiveHttpClient = $client
    }
    return $script:LiveHttpClient
}

function Invoke-LiveHttpTransport {
    # The default transport: one HttpClient call. Returns {status; headers (name -> first value); body (string)}.
    # A request carrying timeout_seconds (the egress GETs: data egress.timeout_seconds) is cancelled after that many seconds;
    # the others run under the client's http.timeout_seconds.
    param([Parameter(Mandatory)] $Request)
    $client = Get-LiveHttpClient
    $msg = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Request.method), [uri] $Request.url)
    $cts = [System.Threading.CancellationTokenSource]::new()
    $perRequest = Get-LiveField $Request 'timeout_seconds'
    if ($null -ne $perRequest) { $cts.CancelAfter([timespan]::FromSeconds([int] $perRequest)) }
    try {
        foreach ($k in @($Request.headers.Keys)) {
            if ($k -ieq 'Content-Type') { continue }
            $null = $msg.Headers.TryAddWithoutValidation([string] $k, [string] $Request.headers[$k])
        }
        if ($null -ne (Get-LiveField $Request 'bytes')) {
            $msg.Content = [System.Net.Http.ByteArrayContent]::new([byte[]] $Request.bytes)
            $msg.Content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::new([string] $Request.content_type)
        } elseif ($null -ne $Request.body -and $Request.method -ne 'GET') {
            $msg.Content = [System.Net.Http.StringContent]::new([string] $Request.body, [System.Text.Encoding]::UTF8, [string] $Request.content_type)
        }
        $toFile = Get-LiveField $Request 'to_file'
        if ($null -ne $toFile) {
            # Save-LiveFile: the answer's headers first, then the body straight to the disk. The client's timeout counts only
            # until the headers are there (HttpCompletionOption.ResponseHeadersRead: https://learn.microsoft.com/dotnet/api/system.net.http.httpclient.timeout);
            # from then on the limit is the time without a byte, started again before every read.
            $cts.CancelAfter([timespan]::FromSeconds([int] $toFile.stall_seconds))
            $response = $client.SendAsync($msg, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token).GetAwaiter().GetResult()
        } else { $response = $client.SendAsync($msg, $cts.Token).GetAwaiter().GetResult() }
        try {
            $headers = @{}
            foreach ($h in $response.Headers) { $headers[[string] $h.Key] = [string] (@($h.Value) | Select-Object -First 1) }
            foreach ($h in $response.Content.Headers) { $headers[[string] $h.Key] = [string] (@($h.Value) | Select-Object -First 1) }
            if ($null -ne $toFile) {
                # Only a good answer is written; any other status goes back without its body (it is somebody else's text).
                $file = $null
                if ([int] $response.StatusCode -ge 200 -and [int] $response.StatusCode -lt 300) { $file = Copy-LiveResponseToFile -Response $response -ToFile $toFile -Cancel $cts }
                return [ordered]@{ status = [int] $response.StatusCode; headers = $headers; body = ''; file = $file }
            }
            $body = $response.Content.ReadAsStringAsync($cts.Token).GetAwaiter().GetResult()
            return [ordered]@{ status = [int] $response.StatusCode; headers = $headers; body = $body }
        } finally { $response.Dispose() }
    } finally { $msg.Dispose(); $cts.Dispose() }
}

function Copy-LiveResponseToFile {
    # The body of one answer into a new file, as it comes. It counts the bytes and stops above max_bytes (nothing past the
    # limit is written); it gives up after stall_seconds without a byte, however long the whole takes; a connection that
    # breaks is said, not thrown. Returns @{ bytes; stopped }: stopped is '' (the body ended), 'too-large', 'stalled' or
    # 'broken'. on_bytes, when given, is called with the count after each piece; an error in it never reaches the download.
    param([Parameter(Mandatory)] $Response, [Parameter(Mandatory)] $ToFile, [Parameter(Mandatory)][System.Threading.CancellationTokenSource] $Cancel)
    $max = [long] $ToFile.max_bytes
    $stall = [timespan]::FromSeconds([int] $ToFile.stall_seconds)
    $onBytes = Get-LiveField $ToFile 'on_bytes'
    $total = [long] 0
    $stopped = ''
    $out = [System.IO.File]::Open([string] $ToFile.path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        try {
            $Cancel.CancelAfter($stall)
            $stream = $Response.Content.ReadAsStreamAsync($Cancel.Token).GetAwaiter().GetResult()
            $buffer = [byte[]]::new([int] (Get-LiveClientRules).http.file_buffer_bytes)
            while ($true) {
                $Cancel.CancelAfter($stall)   # the limit is a time without progress, not a total
                $n = $stream.ReadAsync($buffer, 0, $buffer.Length, $Cancel.Token).GetAwaiter().GetResult()
                if ($n -le 0) { break }
                $total += $n
                if ($total -gt $max) { $stopped = 'too-large'; break }
                $out.Write($buffer, 0, $n)
                if ($null -ne $onBytes) { try { & $onBytes $total } catch { Write-Debug "progress handler: $($_.Exception.Message)" } }
            }
        } catch {
            $ex = $_.Exception
            while ($null -ne $ex.InnerException -and $ex -isnot [System.OperationCanceledException]) { $ex = $ex.InnerException }
            if ($ex -is [System.OperationCanceledException]) { $stopped = 'stalled' }
            elseif ($ex -is [System.IO.IOException] -or $ex -is [System.Net.Http.HttpRequestException] -or $ex -is [System.Net.Sockets.SocketException]) { $stopped = 'broken' }
            else { throw }
        }
        $out.Flush($true)
    } finally { $out.Dispose() }
    return [ordered]@{ bytes = $total; stopped = $stopped }
}

function Save-LiveFile {
    <#
      .SYNOPSIS
      One GET straight to a NEW file, through the one transport (Send-LiveRequest: the same redirect refusal, the same retry
      rule, the same named refusals for a status that is not 2xx). The body is never held in memory or read as text.
      -MaxBytes: above it the download is stopped (download-too-large). -StallSeconds: given up after that long without a
      byte (download-stalled); there is no limit on the whole. A connection that breaks is download-broken. Returns the
      number of bytes written. The file is the caller's: on a refusal the caller deletes what is there.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Request, [Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][long] $MaxBytes, [Parameter(Mandatory)][int] $StallSeconds, [scriptblock] $OnBytes)
    if ([string] $Request.method -cne 'GET') { throw (New-Refusal 'request-method' "refused: $($Request.what): only a GET is saved to a file") }
    $Request['to_file'] = [ordered]@{ path = $Path; max_bytes = $MaxBytes; stall_seconds = $StallSeconds; on_bytes = $OnBytes }
    $response = Send-LiveRequest -Client $Client -Request $Request
    $file = Get-LiveField $response 'file'
    if ($null -eq $file) { throw (New-Refusal 'response-shape' "refused: $($Request.what) was not written to a file") }
    $where = ([string] $Request.url -split '\?')[0]
    switch ([string] $file.stopped) {
        'too-large' { throw (New-Refusal 'download-too-large' "refused: $($Request.what) ($where) sent more than the $MaxBytes bytes it may have; the download was stopped") }
        'stalled' { throw (New-Refusal 'download-stalled' "refused: $($Request.what) ($where) stood still for $StallSeconds seconds after $($file.bytes) bytes; the download was given up") }
        'broken' { throw (New-Refusal 'download-broken' "refused: $($Request.what) ($where) broke off after $($file.bytes) bytes") }
    }
    return [long] $file.bytes
}

function Assert-LiveNotRedirected {
    # Review N1: a 3xx answer is the named refusal redirected. The transport never follows a hop, so the status reaches here;
    # the message names the status and the Location host only, never the token, the body or the full target.
    param([Parameter(Mandatory)] $Response, [Parameter(Mandatory)][string] $What)
    $status = [int] $Response.status
    if ($status -lt 300 -or $status -ge 400) { return }
    $where = 'no Location header'
    $location = Get-LiveResponseHeader -Response $Response -Name 'Location'
    if ($location) {
        $target = $null
        $where = if ([uri]::TryCreate([string] $location, [System.UriKind]::Absolute, [ref] $target)) { "Location host $($target.DnsSafeHost)" } else { 'a relative Location' }
    }
    throw (New-Refusal 'redirected' "refused: $What answered $status ($where); redirects are never followed")
}

function Test-LiveSameAuthority {
    # Review B1: whether $Link is an absolute URL on the same scheme, host and port as $Url, compared on the PARSED parts
    # (a string prefix lets https://graph.microsoft.com.example.net through). A relative or unparsable link is not the same.
    param([Parameter(Mandatory)][string] $Url, [AllowNull()][AllowEmptyString()][string] $Link)
    $origin = $null
    $target = $null
    if (-not [uri]::TryCreate($Url, [System.UriKind]::Absolute, [ref] $origin)) { return $false }
    if (-not [uri]::TryCreate([string] $Link, [System.UriKind]::Absolute, [ref] $target)) { return $false }
    return ($target.Scheme -eq $origin.Scheme) -and
        [string]::Equals($target.DnsSafeHost, $origin.DnsSafeHost, [System.StringComparison]::OrdinalIgnoreCase) -and
        ($target.Port -eq $origin.Port)
}

function Get-LiveResponseHeader {
    param([Parameter(Mandatory)] $Response, [Parameter(Mandatory)][string] $Name)
    $h = $Response.headers
    if ($null -eq $h) { return $null }
    foreach ($k in @($h.Keys)) { if ([string] $k -ieq $Name) { return [string] $h[$k] } }
    return $null
}

function Get-LiveErrorCode {
    # The error code a failed response names: Graph/ARM JSON {error:{code,message}} or a storage XML <Code>; else the status text.
    param([Parameter(Mandatory)] $Response)
    $body = [string] $Response.body
    if ([string]::IsNullOrWhiteSpace($body)) { return "HTTP $($Response.status)" }
    try {
        $j = $body | ConvertFrom-Json -Depth 16
        $err = Get-LiveField $j 'error'
        if ($null -ne $err) {
            $code = [string] (Get-LiveField $err 'code')
            $message = [string] (Get-LiveField $err 'message')
            if ($code) { return "$code$(if ($message) { ": $(($message -split "`r?`n")[0])" })" }
        }
        $flat = [string] (Get-LiveField $j 'error_description')
        if ($flat) { return ($flat -split "`r?`n")[0] }
    } catch { $null = $_ }   # not JSON: fall through to the XML and status forms
    if ($body -match '<Code>([^<]+)</Code>') { return $Matches[1] }
    return "HTTP $($Response.status)"
}

function Send-LiveRequest {
    <#
      .SYNOPSIS
      Sends one built request with the token for its resource, honours Retry-After on the data status codes up to the
      data cap, and turns any other failure into a named refusal carrying the error code, never the token or the body.
      -Expect lists the statuses the caller treats as data (for example 404 for GetBlob, 403 for the probe): those are
      returned instead of thrown.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Request, [int[]] $Expect = @())
    $rules = (Get-LiveClientRules).http.retry
    $attempt = 0
    while ($true) {
        $attempt++
        # Resource 'none': the address carries its own right (an upload address of Azure Storage); no token of ours is sent.
        $token = $(if ([string] $Request.resource -ceq 'none') { $null } else { $Client.TokenProvider.Get([string] $Request.resource) })
        if ([string] $Request.resource -cne 'none' -and [string]::IsNullOrWhiteSpace([string] $token)) { throw (New-Refusal 'token-empty' "refused: no access token for $($Request.resource) ($($Request.what))") }
        $headers = @{}
        foreach ($k in @($Request.headers.Keys)) { $headers[[string] $k] = [string] $Request.headers[$k] }
        if ($null -ne $token) { $headers['Authorization'] = "Bearer $token" }
        $wire = [ordered]@{ method = $Request.method; url = $Request.url; headers = $headers; body = $Request.body; content_type = $Request.content_type; what = $Request.what }
        if ($Request.Contains('bytes')) { $wire['bytes'] = $Request.bytes }
        if ($Request.Contains('to_file')) { $wire['to_file'] = $Request.to_file }   # Save-LiveFile: the body goes to this file
        $token = $null
        try { $response = & $Client.Transport $wire }
        catch { throw (New-Refusal 'request-failed' "refused: $($Request.what) ($($Request.method) $(($Request.url -split '\?')[0])) could not be sent: $($_.Exception.GetType().Name)") }
        finally { $wire.headers['Authorization'] = $null; $wire = $null }
        Assert-LiveNotRedirected -Response $response -What $Request.what
        $status = [int] $response.status
        if ($status -ge 200 -and $status -lt 300) { return $response }
        if ($Expect -contains $status) { return $response }
        if (@($rules.status_codes) -contains $status) {
            if ($attempt -ge [int] $rules.max_attempts) {
                throw (New-Refusal 'throttled' "refused: $($Request.what) answered $status $attempt times (data cap $($rules.max_attempts)); not retried further")
            }
            $wait = [int] $rules.default_wait_seconds
            $after = Get-LiveResponseHeader -Response $response -Name 'Retry-After'
            if ($after) {
                $parsed = 0
                if ([int]::TryParse($after, [ref] $parsed)) { $wait = $parsed }
                else {
                    $when = [datetime]::MinValue
                    if ([datetime]::TryParse($after, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref] $when)) { $wait = [int] [math]::Ceiling(($when - [datetime]::UtcNow).TotalSeconds) }
                }
            }
            if ($wait -lt 0) { $wait = 0 }
            if ($wait -gt [int] $rules.max_wait_seconds) {
                throw (New-Refusal 'throttled' "refused: $($Request.what) answered $status with Retry-After $wait s, above the data cap of $($rules.max_wait_seconds) s")
            }
            Write-StampLog "$($Request.what): $status, waiting $wait s (attempt $attempt of $($rules.max_attempts))"
            & $Client.Sleeper $wait
            continue
        }
        $reason = switch ($status) { 401 { 'unauthorized' } 403 { 'forbidden' } 404 { 'not-found' } 409 { 'conflict' } default { "http-$status" } }
        throw (New-Refusal $reason "refused: $($Request.what) ($($Request.method) $(($Request.url -split '\?')[0])) answered $status $(Get-LiveErrorCode -Response $response)")
    }
}

function ConvertFrom-LiveJson {
    param([Parameter(Mandatory)] $Response, [Parameter(Mandatory)][string] $What)
    $body = [string] $Response.body
    if ([string]::IsNullOrWhiteSpace($body)) { return $null }   # 204 No Content
    try { return ($body | ConvertFrom-Json -Depth 32) } catch { throw (New-Refusal 'response-not-json' "refused: $What returned a body that is not JSON") }
}

function Invoke-LiveJson {
    # One request, the JSON body (or $null for 204).
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Request, [int[]] $Expect = @())
    $r = Send-LiveRequest -Client $Client -Request $Request -Expect $Expect
    return (ConvertFrom-LiveJson -Response $r -What $Request.what)
}

function Invoke-LivePagedList {
    <#
      .SYNOPSIS
      Follows a collection to its end: each page's "value" rows are collected and the next link (@odata.nextLink for
      Graph, nextLink for ARM) is fetched with the same headers, until there is none. More pages than max_pages or more
      rows than max_items is the named refusal paging-cap: a partial list is never returned as the whole.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Request)
    $caps = (Get-LiveClientRules).http.paging
    $rows = [System.Collections.Generic.List[object]]::new()
    $next = $Request
    $pages = 0
    while ($null -ne $next) {
        $pages++
        if ($pages -gt [int] $caps.max_pages) { throw (New-Refusal 'paging-cap' "refused: $($Request.what) has more than $($caps.max_pages) pages (data cap); the listing is not read as complete") }
        $page = Invoke-LiveJson -Client $Client -Request $next
        if ($null -eq $page) { throw (New-Refusal 'response-not-json' "refused: $($Request.what) returned an empty page") }
        if (-not (Test-LiveField $page 'value')) { throw (New-Refusal 'response-shape' "refused: $($Request.what) returned no 'value' collection") }
        foreach ($row in @(Get-LiveField $page 'value')) { if ($null -ne $row) { $rows.Add($row) } }
        if ($rows.Count -gt [int] $caps.max_items) { throw (New-Refusal 'paging-cap' "refused: $($Request.what) lists more than $($caps.max_items) rows (data cap); the listing is not read as complete") }
        $link = Get-LiveField $page '@odata.nextLink'
        if ($null -eq $link) { $link = Get-LiveField $page 'nextLink' }
        if ([string]::IsNullOrWhiteSpace([string] $link)) { $next = $null }
        else {
            $base = ([uri] $Request.url).GetLeftPart([System.UriPartial]::Authority)
            if (-not (Test-LiveSameAuthority -Url $Request.url -Link ([string] $link))) { throw (New-Refusal 'paging-link' "refused: $($Request.what) gave a next link outside $base (scheme, host and port must match)") }
            $next = New-LiveRequest -Method 'GET' -Url ([string] $link) -Headers $Request.headers -Resource $Request.resource -What "$($Request.what) (page $($pages + 1))"
        }
    }
    return @($rows.ToArray())
}

function New-LiveTransportClient {
    # The transport-side object the five clients share: a token provider (Get(resource)), the transport, the sleeper.
    param([Parameter(Mandatory)] $TokenProvider, [scriptblock] $Transport, [scriptblock] $Sleeper)
    if (-not $Transport) { $Transport = { param($Request) Invoke-LiveHttpTransport -Request $Request } }
    if (-not $Sleeper) { $Sleeper = { param([int] $Seconds) Start-Sleep -Seconds $Seconds } }
    return [pscustomobject]@{ TokenProvider = $TokenProvider; Transport = $Transport; Sleeper = $Sleeper }
}
