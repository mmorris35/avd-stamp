# The live Graph and ARM client for the identity bootstrap plan (fleet identity design v2 section 6: "the live Graph
# client for the plan (az rest under the operator's sign-in, implementing the plan's Invoke(method, url, body)
# interface; the fake stays the test client)"). Every request is ONE `az rest` process under the operator's own Azure
# CLI sign-in: this code never asks for, sees or stores a token. A request body goes to a 0600 temp file that is
# deleted after the call. Rules (allowed endpoints, methods, retry) are data/az-rest.json.
# az rest: https://learn.microsoft.com/en-us/cli/azure/reference-index#az-rest (--method, --url, --body @{file};
# Content-Type defaults to application/json when the body is JSON; the token resource is derived from --url).
# az account show: https://learn.microsoft.com/en-us/cli/azure/account#az-account-show (fields id, tenantId, name).
Set-StrictMode -Version Latest

function Get-AzRestRules {
    param([string] $Path)
    if (-not $Path) { $Path = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' 'data' 'az-rest.json')).Path }
    $rules = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    foreach ($key in 'allowed_url_prefixes', 'methods', 'retry', 'learn') {
        if (-not $rules.PSObject.Properties[$key]) { throw "refused: az-rest-data-incomplete: $Path lacks '$key'" }
    }
    return $rules
}

function New-AzRestArguments {
    # The exact argument list for one az rest call. Refuses a method or URL outside data/az-rest.json before az runs.
    param([Parameter(Mandatory)][string] $Method, [Parameter(Mandatory)][string] $Url, [string] $BodyFile, [Parameter(Mandatory)] $Rules)
    $m = $Method.ToLowerInvariant()
    if (@($Rules.methods) -cnotcontains $m) { throw "refused: az-rest-method: '$Method' is not one of: $(@($Rules.methods) -join ', ')" }
    $allowed = @($Rules.allowed_url_prefixes | Where-Object { $Url.StartsWith([string] $_, [System.StringComparison]::Ordinal) })
    if ($allowed.Count -lt 1) { throw "refused: az-rest-url: '$(($Url -split '\?')[0])' is not under an allowed endpoint (data/az-rest.json)" }
    if ($Url -match '\s{2,}|[\r\n]') { throw 'refused: az-rest-url: the URL carries a line break or a run of spaces' }
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @('rest', '--method', $m, '--url', $Url)) { $list.Add($a) }
    if ($BodyFile) { $list.Add('--body'); $list.Add("@$BodyFile") }
    $list.Add('--output'); $list.Add('json')
    return , $list.ToArray()
}

function New-AzRestBodyFile {
    # The request body in a temp file created 0600 (POSIX create mode, so it is never readable by others, not even
    # briefly). The caller deletes it.
    param([Parameter(Mandatory)][string] $Content)
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('azrest-' + [guid]::NewGuid().ToString('N') + '.json')
    $opts = [System.IO.FileStreamOptions]::new()
    $opts.Mode = [System.IO.FileMode]::CreateNew
    $opts.Access = [System.IO.FileAccess]::Write
    if (-not $IsWindows) { $opts.UnixCreateMode = [System.IO.UnixFileMode] 'UserRead, UserWrite' }
    $fs = [System.IO.FileStream]::new($path, $opts)
    try {
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Content)
        $fs.Write($bytes, 0, $bytes.Length)
    } finally { $fs.Dispose() }
    return $path
}

function Invoke-AzCliProcess {
    # The default invoker: runs az with an argument LIST (no shell, so nothing in a URL or body is re-parsed) and
    # returns exit code, stdout and stderr. Refused on Windows, where az is a .cmd file and cmd.exe re-parses & and
    # quotes inside a URL: the live bootstrap runs from Linux or macOS.
    param([Parameter(Mandatory)][string[]] $Arguments)
    if ($IsWindows) { throw 'refused: az-rest-platform: the live az rest client runs on Linux or macOS only (cmd.exe re-parses URLs passed to az.cmd)' }
    $psi = [System.Diagnostics.ProcessStartInfo]::new('az')
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $errTask = $proc.StandardError.ReadToEndAsync()
    $out = $proc.StandardOutput.ReadToEnd()
    $proc.WaitForExit()
    return [pscustomobject]@{ exit = $proc.ExitCode; stdout = $out; stderr = $errTask.Result }
}

function Get-AzFirstErrorLine {
    param([AllowNull()][AllowEmptyString()][string] $Text)
    $lines = @(([string] $Text) -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -lt 1) { return '(az wrote nothing to stderr)' }
    return $lines[0].Trim()
}

function ConvertFrom-AzOutput {
    param([AllowNull()][AllowEmptyString()][string] $Text, [Parameter(Mandatory)][string] $What)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }   # 204 No Content (a DELETE, a PATCH) prints nothing
    try { return ($Text | ConvertFrom-Json -Depth 32) } catch { throw "refused: az-rest-output: $What returned output that is not JSON" }
}

function Invoke-AzRestRequest {
    <#
      .SYNOPSIS
      One request through az rest: argument list from New-AzRestArguments, body in a 0600 temp file deleted in finally,
      the data-listed error codes retried, any other non-zero exit a named refusal carrying az's first stderr line.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Method, [Parameter(Mandatory)][string] $Url, [AllowNull()][AllowEmptyString()][string] $BodyJson)
    $bodyFile = $null
    $shown = "az rest $($Method.ToLowerInvariant()) $(($Url -split '\?')[0])"
    try {
        if (-not [string]::IsNullOrEmpty($BodyJson)) { $bodyFile = New-AzRestBodyFile -Content $BodyJson }
        $azArgs = New-AzRestArguments -Method $Method -Url $Url -BodyFile $bodyFile -Rules $Client.Rules
        $attempt = 0
        while ($true) {
            $attempt++
            $r = & $Client.Invoker $azArgs
            if ([int] $r.exit -eq 0) { break }
            $err = [string] $r.stderr
            $retryable = @($Client.Rules.retry.error_codes | Where-Object { $err.Contains([string] $_) }).Count -gt 0
            if ($retryable -and $attempt -le [int] $Client.Rules.retry.attempts) {
                & $Client.Sleeper ([int] $Client.Rules.retry.wait_seconds)
                continue
            }
            throw "refused: az-rest-failed: $shown exited $($r.exit): $(Get-AzFirstErrorLine $err)"
        }
    } finally {
        if ($bodyFile -and (Test-Path -LiteralPath $bodyFile)) { Remove-Item -LiteralPath $bodyFile -Force }
    }
    return (ConvertFrom-AzOutput -Text ([string] $r.stdout) -What $shown)
}

function New-AzRestClient {
    <#
      .SYNOPSIS
      The live client: Invoke(method, url, bodyJson) for the plan and the fleet identity tools, AccountShow() for
      `az account show`. -Invoker and -Sleeper exist for tests (an invoker receives the argument list and returns
      exit, stdout, stderr); the defaults run az and sleep.
    #>
    param([scriptblock] $Invoker, [scriptblock] $Sleeper, [string] $RulesPath)
    if (-not $Invoker) { $Invoker = { param([string[]] $Arguments) Invoke-AzCliProcess -Arguments $Arguments } }
    if (-not $Sleeper) { $Sleeper = { param([int] $Seconds) Start-Sleep -Seconds $Seconds } }
    $client = [pscustomobject]@{ Kind = 'az-rest'; Invoker = $Invoker; Sleeper = $Sleeper; Rules = (Get-AzRestRules -Path $RulesPath) }
    $client | Add-Member -MemberType ScriptMethod -Name Invoke -Value {
        param([string] $Method, [string] $Url, [string] $BodyJson)
        return (Invoke-AzRestRequest -Client $this -Method $Method -Url $Url -BodyJson $BodyJson)
    }
    $client | Add-Member -MemberType ScriptMethod -Name AccountShow -Value {
        $r = & $this.Invoker @('account', 'show', '--output', 'json')
        if ([int] $r.exit -ne 0) { throw "refused: az-account-show-failed: az account show exited $($r.exit): $(Get-AzFirstErrorLine ([string] $r.stderr))" }
        return (ConvertFrom-AzOutput -Text ([string] $r.stdout) -What 'az account show')
    }
    return $client
}
