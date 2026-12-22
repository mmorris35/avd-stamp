# The live Network client (J8a, review N2): the operator's public egress address, which the stamp opens the state-account
# firewall to. No Azure-owned echo endpoint exists (data/live-clients.json egress.comment), so every service listed in data
# (two, each with its owner and citation) must return the same IPv4 or the run refuses by name. Plain anonymous GETs.
Set-StrictMode -Version Latest

function Get-EgressServices {
    $egress = (Get-LiveClientRules).egress
    $services = @($egress.services | Where-Object { $null -ne $_ })
    if ($services.Count -lt [int] $egress.minimum_services) { throw (New-Refusal 'egress-data' "refused: data/live-clients.json names $($services.Count) egress services; at least $($egress.minimum_services) are required") }
    return @($services)
}

function New-NetworkClientRequest {
    # The one request builder for the Network client: an anonymous GET to one named service, cancelled after the data
    # egress.timeout_seconds (review N2: the shared client's http.timeout_seconds is for Graph, ARM and blob calls).
    param([Parameter(Mandatory)] $Service)
    $url = [string] $Service.url
    if (-not $url.StartsWith('https://', [System.StringComparison]::Ordinal)) { throw (New-Refusal 'egress-data' "refused: egress service '$($Service.name)' is not https") }
    $timeout = 0
    if (-not [int]::TryParse([string] (Get-LiveField (Get-LiveClientRules).egress 'timeout_seconds'), [ref] $timeout) -or $timeout -lt 1) {
        throw (New-Refusal 'egress-data' "refused: data/live-clients.json egress.timeout_seconds must be a whole number of seconds, at least 1")
    }
    return [ordered]@{ method = 'GET'; url = $url; headers = @{ Accept = 'text/plain' }; body = $null; content_type = 'text/plain'; what = "egress $($Service.name)"; timeout_seconds = $timeout }
}

function ConvertFrom-EgressAnswer {
    # The address a service answered, or a named refusal: a non-IPv4 answer (text, IPv6, an error page) is never used.
    param([Parameter(Mandatory)] $Service, [Parameter(Mandatory)] $Response)
    $name = [string] $Service.name
    Assert-LiveNotRedirected -Response $Response -What "egress service $name"
    if ([int] $Response.status -ne 200) { throw (New-Refusal 'egress-unreachable' "refused: egress service $name answered HTTP $($Response.status)") }
    $text = [string] $Response.body
    $answer = switch ([string] $Service.format) {
        { $_ -like 'key=value*' } { $line = @($text -split "`r?`n" | Where-Object { $_.StartsWith('ip=') }); if ($line.Count -ne 1) { '' } else { $line[0].Substring(3).Trim() } }
        default { $text.Trim() }
    }
    $ip = $null
    if ([string]::IsNullOrWhiteSpace($answer) -or $answer -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -or -not [System.Net.IPAddress]::TryParse($answer, [ref] $ip) -or $ip.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        throw (New-Refusal 'egress-not-ipv4' "refused: egress service $name did not answer an IPv4 address")
    }
    return $answer
}

function New-LiveNetworkClient {
    param([Parameter(Mandatory)] $Transport)
    $network = [pscustomobject]@{ kind = 'live'; name = 'Network'; Transport = $Transport }
    $network | Add-Member ScriptMethod GetEgressAddress {
        $answers = [ordered]@{}
        foreach ($svc in @(Get-EgressServices)) {
            $request = New-NetworkClientRequest -Service $svc   # its own refusals (egress-data) keep their name: only the wire is caught below
            try { $response = & $this.Transport.Transport $request }
            catch { throw (New-Refusal 'egress-unreachable' "refused: egress service $($svc.name) could not be reached: $($_.Exception.GetType().Name)") }
            $answers[[string] $svc.name] = ConvertFrom-EgressAnswer -Service $svc -Response $response
        }
        $distinct = @($answers.Values | Sort-Object -Unique)
        if ($distinct.Count -ne 1) { throw (New-Refusal 'egress-disagree' "refused: the egress services disagree ($(@($answers.Keys | ForEach-Object { "$_=$($answers[$_])" }) -join ', ')); no firewall rule is written for an uncertain address") }
        [string] $distinct[0] }
    return $network
}
