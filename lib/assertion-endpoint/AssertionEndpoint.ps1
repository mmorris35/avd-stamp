# The local assertion endpoint (design v1k section 14 [K] contract, verified from go-azure-sdk
# sdk/auth/github_oidc_authorizer.go at 2aa30b36): the Terraform providers send
#   GET http://127.0.0.1:<port>/assertion?audience=api://AzureADTokenExchange
#   Authorization: Bearer <per-run token>
# and expect {"value":"<jwt>"}. Each request mints a fresh certificate client assertion through the selected signer.
#
# Trust boundary [J3-s1]: the same OS user. The per-run token file is readable by the current user only (POSIX
# 0600, or a Windows ACL naming only that user); anything running as the operator can read it, and that is
# accepted. The endpoint binds 127.0.0.1 only, the token is new for every run, the file is deleted when the run
# ends, and a leftover from a killed run is removed at the next run's start.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..' 'identity' 'Assertion.ps1')
. (Join-Path $PSScriptRoot '..' '..' 'signers' 'Signer.ps1')

$script:SignerEntry = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' 'signers' 'Signer.ps1')).Path
$script:TokenFileName = 'assertion-token'
$script:LoopbackAddress = '127.0.0.1'

function New-RunToken {
    param([int] $Bytes)
    if (-not $Bytes) { $Bytes = [int] (Get-AssertionSettings).token_bytes }
    if ($Bytes -lt 32) { throw "refused: run-token-short: $Bytes bytes; at least 32 are required" }
    $buffer = [byte[]]::new($Bytes)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($buffer)
    ConvertTo-Base64Url $buffer
}

function Get-CurrentUserSid {
    [System.Security.Principal.WindowsIdentity]::GetCurrent().User
}

function New-PrivateDirectory {
    param([Parameter(Mandatory)][string] $Path)
    if (Test-Path -LiteralPath $Path) {
        if (-not $IsWindows) { [System.IO.File]::SetUnixFileMode($Path, [System.IO.UnixFileMode] 'UserRead, UserWrite, UserExecute') }
        return (Resolve-Path -LiteralPath $Path).Path
    }
    if ($IsWindows) {
        $dir = [System.IO.Directory]::CreateDirectory($Path)
        $acl = [System.Security.AccessControl.DirectorySecurity]::new()
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new((Get-CurrentUserSid), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
        [System.IO.FileSystemAclExtensions]::SetAccessControl($dir, $acl)
    }
    else {
        [System.IO.Directory]::CreateDirectory($Path, [System.IO.UnixFileMode] 'UserRead, UserWrite, UserExecute') | Out-Null
    }
    (Resolve-Path -LiteralPath $Path).Path
}

function Write-PrivateFile {
    # Creates the file with the private permission in the same call that creates it: no window with a wider ACL.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Content)
    if (Test-Path -LiteralPath $Path) { throw "refused: private-file-exists: $Path" }
    $bytes = [Text.Encoding]::UTF8.GetBytes($Content)
    if ($IsWindows) {
        $acl = [System.Security.AccessControl.FileSecurity]::new()
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new((Get-CurrentUserSid), 'FullControl', 'Allow'))
        $stream = [System.IO.FileSystemAclExtensions]::Create([System.IO.FileInfo]::new($Path), [System.IO.FileMode]::CreateNew, [System.Security.AccessControl.FileSystemRights]::Write, [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::None, $acl)
    }
    else {
        $options = [System.IO.FileStreamOptions]::new()
        $options.Mode = [System.IO.FileMode]::CreateNew
        $options.Access = [System.IO.FileAccess]::Write
        $options.Share = [System.IO.FileShare]::None
        $options.UnixCreateMode = [System.IO.UnixFileMode] 'UserRead, UserWrite'
        $stream = [System.IO.File]::Open($Path, $options)
    }
    try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
    if (-not $IsWindows) { [System.IO.File]::SetUnixFileMode($Path, [System.IO.UnixFileMode] 'UserRead, UserWrite') }
    if (-not (Test-PrivateFile -Path $Path)) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        throw "refused: private-file-permissions: $Path could not be made readable by the current user only"
    }
}

function Test-PrivateFile {
    <#
      .SYNOPSIS
      True when the file is readable by the current OS user only: POSIX mode with no group or other bits and the
      current user as owner, or a protected Windows ACL whose every rule names the current user's SID [J3-s1].
    #>
    param([Parameter(Mandatory)][string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    if ($IsWindows) {
        $acl = [System.IO.FileSystemAclExtensions]::GetAccessControl([System.IO.FileInfo]::new($Path))
        if (-not $acl.AreAccessRulesProtected) { return $false }
        $me = (Get-CurrentUserSid).Value
        $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
        if ($rules.Count -lt 1) { return $false }
        foreach ($rule in $rules) {
            if ($rule.IdentityReference.Value -ne $me) { return $false }
            if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { return $false }
        }
        return $true
    }
    $mode = [System.IO.File]::GetUnixFileMode($Path)
    $wide = [System.IO.UnixFileMode] 'GroupRead, GroupWrite, GroupExecute, OtherRead, OtherWrite, OtherExecute'
    if (($mode -band $wide) -ne [System.IO.UnixFileMode]::None) { return $false }
    if (($mode -band [System.IO.UnixFileMode]::UserRead) -eq [System.IO.UnixFileMode]::None) { return $false }
    $owner = [string] (Get-Item -LiteralPath $Path).User
    return ($owner -eq [Environment]::UserName)
}

function Get-FreeLoopbackPort {
    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    try { return ([System.Net.IPEndPoint] $probe.LocalEndpoint).Port } finally { $probe.Stop() }
}

function Open-LoopbackListener {
    # A listener on 127.0.0.1 that is open when this returns: @{ listener; port }. A port that was free a moment ago can be
    # taken before it is opened, so picking and opening are one step and another port is tried. -First: this port to begin with;
    # -OnlyFirst: no other one.
    param([string] $Path = '/', [int] $First = 0, [switch] $OnlyFirst)
    for ($try = 1; ; $try++) {
        $port = $(if ($try -eq 1 -and $First -ne 0) { $First } else { Get-FreeLoopbackPort })
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add("http://$($script:LoopbackAddress):$port$Path")
        try { $listener.Start(); return @{ listener = $listener; port = $port } }
        catch { $listener.Close(); if ($OnlyFirst -or $try -ge 20) { throw } }
    }
}

$script:ListenerLoop = {
    param($Listener, $Token, $SignerName, $SignerInfo, $ClientId, $Audience, $LifetimeSeconds, $ExchangeAudience, $SignerEntry, $State)
    Set-StrictMode -Version Latest
    . $SignerEntry
    $signer = Get-Signer -Name $SignerName
    $tokenBytes = [Text.Encoding]::UTF8.GetBytes([string] $Token)
    $pending = $null
    while ($Listener.IsListening) {
        try {
            if ($null -eq $pending) { $pending = $Listener.GetContextAsync() }
            if (-not $pending.Wait(250)) { continue }
            $context = $pending.Result
            $pending = $null
        }
        catch { break }
        $State.Requests++
        $request = $context.Request
        $response = $context.Response
        try {
            $status = 401
            $body = '{"error":"unauthorized"}'
            if ($request.HttpMethod -cne 'GET') {
                $status = 405
                $body = '{"error":"method not allowed"}'
            }
            else {
                $auth = [string] $request.Headers['Authorization']
                $given = $null
                # Exactly "Bearer <token>", as the provider sends it: no trimming, so a padded token is a different token.
                if ($auth -and $auth.StartsWith('Bearer ', [System.StringComparison]::Ordinal)) { $given = $auth.Substring(7) }
                $okToken = $false
                if ($given) {
                    $givenBytes = [Text.Encoding]::UTF8.GetBytes($given)
                    $okToken = ($givenBytes.Length -eq $tokenBytes.Length) -and [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals($givenBytes, $tokenBytes)
                }
                if ($okToken) {
                    # Not $audience: variable names are case-insensitive and $Audience is the assertion's aud.
                    $requestedAudience = [string] $request.QueryString['audience']
                    if ($requestedAudience -cne $ExchangeAudience) {
                        $status = 400
                        $body = '{"error":"audience"}'
                    }
                    else {
                        $jwt = New-Assertion -Signer $signer -SignerInfo $SignerInfo -ClientId $ClientId -Audience $Audience -LifetimeSeconds $LifetimeSeconds
                        $status = 200
                        $body = (@{ value = $jwt } | ConvertTo-Json -Compress)
                    }
                }
            }
            if ($status -eq 200) { $State.Served++ } else { $State.Refused++ }
            $bytes = [Text.Encoding]::UTF8.GetBytes($body)
            $response.StatusCode = $status
            $response.ContentType = 'application/json'
            $response.ContentLength64 = $bytes.Length
            $response.OutputStream.Write($bytes, 0, $bytes.Length)
            $response.Close()
        }
        catch {
            $State.Errors.Add([string] $_) | Out-Null
            try { $response.StatusCode = 500; $response.Close() } catch { $State.Errors.Add("close: $_") | Out-Null }
        }
    }
}

function Start-AssertionEndpoint {
    <#
      .SYNOPSIS
      Starts the per-run endpoint on 127.0.0.1 and a random port, writes the per-run token to <RunDir>/assertion-token
      readable by the current user only, and serves assertions until Stop-AssertionEndpoint.
    #>
    param(
        [Parameter(Mandatory)] $Signer,
        [Parameter(Mandatory)] $SignerInfo,
        [Parameter(Mandatory)][string] $ClientId,
        [Parameter(Mandatory)][string] $TenantId,
        [Parameter(Mandatory)][string] $RunDir,
        [string] $BindAddress = $script:LoopbackAddress,
        [int] $Port = 0
    )
    if ($BindAddress -cne $script:LoopbackAddress) {
        throw "refused: endpoint-bind-not-loopback: the assertion endpoint listens on $script:LoopbackAddress only; '$BindAddress' refused"
    }
    $settings = Get-AssertionSettings
    $audience = Get-AssertionAudience -TenantId $TenantId
    $runDirPath = New-PrivateDirectory -Path $RunDir
    $tokenPath = Join-Path $runDirPath $script:TokenFileName
    $leftover = $false
    if (Test-Path -LiteralPath $tokenPath) {
        # A killed earlier run left its token: it is removed before this run's token is minted.
        Remove-Item -LiteralPath $tokenPath -Force
        $leftover = $true
    }
    $token = New-RunToken -Bytes ([int] $settings.token_bytes)
    Write-PrivateFile -Path $tokenPath -Content $token
    try { $opened = Open-LoopbackListener -Path '/assertion/' -First $Port -OnlyFirst:($Port -ne 0); $listener = $opened.listener; $Port = [int] $opened.port }
    catch {
        Remove-Item -LiteralPath $tokenPath -Force -ErrorAction SilentlyContinue
        throw
    }
    $state = [hashtable]::Synchronized(@{ Requests = 0; Served = 0; Refused = 0; Errors = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new()) })
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $worker = [powershell]::Create()
    $worker.Runspace = $runspace
    $null = $worker.AddScript($script:ListenerLoop.ToString()).AddParameters(@{
        Listener         = $listener
        Token            = $token
        SignerName       = [string] $Signer.Name
        SignerInfo       = $SignerInfo
        ClientId         = $ClientId
        Audience         = $audience
        LifetimeSeconds  = [int] $settings.lifetime_seconds
        ExchangeAudience = [string] $settings.exchange_audience
        SignerEntry      = $script:SignerEntry
        State            = $state
    })
    $handle = $worker.BeginInvoke()
    [pscustomobject]@{
        RunId           = [guid]::NewGuid().ToString()
        Url             = "http://$($script:LoopbackAddress):$Port/assertion"
        Port            = $Port
        TokenPath       = $tokenPath
        RunDir          = $runDirPath
        Audience        = $audience
        Signer          = [string] $Signer.Name
        LeftoverRemoved = $leftover
        Listener        = $listener
        Worker          = $worker
        Handle          = $handle
        State           = $state
        Stopped         = $false
    }
}

function Stop-AssertionEndpoint {
    <#
      .SYNOPSIS
      Closes the port, ends the worker and deletes the per-run token file. Safe to call twice.
    #>
    param([Parameter(Mandatory)] $Endpoint)
    if ($Endpoint.Stopped) { return }
    # Each step runs even if the one before failed: the token file must go and the port must close whatever happens.
    $problems = [System.Collections.Generic.List[string]]::new()
    try { if (Test-Path -LiteralPath $Endpoint.TokenPath) { Remove-Item -LiteralPath $Endpoint.TokenPath -Force } } catch { $problems.Add("token file: $_") }
    try { $Endpoint.Listener.Stop() } catch { $problems.Add("listener stop: $_") }
    try { $Endpoint.Listener.Close() } catch { $problems.Add("listener close: $_") }
    try {
        if (-not $Endpoint.Handle.AsyncWaitHandle.WaitOne(5000)) { $Endpoint.Worker.Stop() }
        else { $null = $Endpoint.Worker.EndInvoke($Endpoint.Handle) }
    } catch { $problems.Add("worker: $_") }
    try { $Endpoint.Worker.Runspace.Dispose() } catch { $problems.Add("runspace: $_") }
    try { $Endpoint.Worker.Dispose() } catch { $problems.Add("worker dispose: $_") }
    $Endpoint.Stopped = $true
    if (Test-Path -LiteralPath $Endpoint.TokenPath) { throw "refused: token-file-not-deleted: $($Endpoint.TokenPath) ($($problems -join '; '))" }
    if ($Endpoint.Listener.IsListening) { throw "refused: endpoint-still-listening: port $($Endpoint.Port) ($($problems -join '; '))" }
    foreach ($p in $problems) { Write-Verbose "Stop-AssertionEndpoint: $p" }
}

function Invoke-WithAssertionEndpoint {
    <#
      .SYNOPSIS
      Runs a script block with the endpoint up and stops it however the block ends (return, throw or break).
    #>
    param(
        [Parameter(Mandatory)][hashtable] $StartParameters,
        [Parameter(Mandatory)][scriptblock] $ScriptBlock
    )
    $endpoint = Start-AssertionEndpoint @StartParameters
    try { & $ScriptBlock $endpoint }
    finally { Stop-AssertionEndpoint -Endpoint $endpoint }
}

function Get-ProviderEnvironment {
    <#
      .SYNOPSIS
      Returns the two J1 ephemeral variables as environment entries (TF_VAR_oidc_request_url,
      TF_VAR_oidc_request_token) for the Terraform CHILD process only. No second copy of the token is written to
      disk (B3): the per-run token file stays the only one, and Stop deletes it.
    #>
    param([Parameter(Mandatory)] $Endpoint)
    if ($Endpoint.Stopped) { throw 'refused: endpoint-stopped: no run is in progress' }
    $token = (Get-Content -LiteralPath $Endpoint.TokenPath -Raw).Trim()
    @{ TF_VAR_oidc_request_url = [string] $Endpoint.Url; TF_VAR_oidc_request_token = $token }
}
