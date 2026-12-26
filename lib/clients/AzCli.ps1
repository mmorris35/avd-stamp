# The Azure CLI process helpers (J9). Apart from stamp signin (Invoke-AzSignIn below, the one place a sign-in is started),
# the CLI is used for exactly two things, both under the sign-in stamp signin made, kept in the stamp's own folder
# (Get-StampAzureFolder below), so the operator's other work with az on this machine is never touched:
# `az account get-access-token` (lib/clients/Tokens.ps1, the operator token provider) and `az account show` (the account
# guard, data/gates.json account_guard). No REST request runs through the CLI: every Graph, ARM and blob call goes through
# lib/clients/Http.ps1 Send-LiveRequest, the one transport. Every call here is an argument LIST (no shell), so nothing in
# an argument is re-parsed.
Set-StrictMode -Version Latest

function Resolve-AzCliStart {
    # What to start for one az call, without a shell. On Linux and macOS `az` is a script started directly. On Windows `az`
    # is az.cmd, and starting a .cmd runs cmd.exe, which re-parses & | and quotes inside an argument; so on Windows the CLI's
    # own Python entry point is started instead, with the same arguments az.cmd passes it (az.cmd's one working line:
    # "%~dp0\..\python.exe" -IBm azure.cli %*). The python path comes from az.cmd's own location and its content is checked,
    # so a CLI laid out differently refuses by name instead of guessing. Which az.cmd: the one function for every verb
    # (lib/clients/Tools.ps1 Get-StampToolPath: the values file, the stamp's own folder, PATH).
    # az.cmd also says how the CLI was installed (SET AZ_INSTALLER=MSI in the installer's copy, =ZIP in the archive's, read
    # in both on 2026-12-25); the same word is set here, taken from the file that was found, never assumed.
    param([string] $AzCmdPath, [bool] $OnWindows = [bool] $IsWindows)
    if (-not $OnWindows) { return [pscustomobject]@{ file = 'az'; prefix = @(); env = @{} } }
    if (-not $AzCmdPath) {
        $AzCmdPath = [string] (Get-StampToolPath -Name 'az').path
        if (-not $AzCmdPath) { throw (New-Refusal 'az-cli-missing' "refused: the Azure CLI (az.cmd) was found neither in the stamp's own folder nor on PATH. Get it with stamp tools -Get (the page's Get them), then run stamp signin") }
    }
    $text = Get-Content -LiteralPath $AzCmdPath -Raw -ErrorAction Stop
    if ($text -notmatch '\\\.\.\\python\.exe"?\s+-IBm\s+azure\.cli') { throw (New-Refusal 'az-cli-layout' "refused: $AzCmdPath does not start ..\python.exe -IBm azure.cli as expected, so the CLI's entry point can't be resolved safely") }
    $python = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($AzCmdPath), '..', 'python.exe'))
    if (-not (Test-Path -LiteralPath $python -PathType Leaf)) { throw (New-Refusal 'az-cli-layout' "refused: the Azure CLI's python ($python) next to $AzCmdPath is missing") }
    $rule = (Get-LiveClientRules).operator.az_installer
    $env0 = @{}
    $installer = [regex]::Match($text, [string] $rule.pattern)
    if ($installer.Success) { $env0[[string] $rule.variable] = [string] $installer.Groups[1].Value }
    return [pscustomobject]@{ file = $python; prefix = @('-IBm', 'azure.cli'); env = $env0 }
}

function Get-StampAzureFolder {
    # Where the CLI keeps the stamp's sign-in and its chosen subscription (data/live-clients.json operator.az_folder). An
    # AZURE_CONFIG_DIR that is already set stands: whoever started the stamp chose that folder. own = the stamp's own one.
    $rules = (Get-LiveClientRules).operator.az_folder
    $given = [Environment]::GetEnvironmentVariable([string] $rules.variable)
    if (-not [string]::IsNullOrWhiteSpace($given)) { return [pscustomobject]@{ path = $given; own = $false } }
    $base = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData, [Environment+SpecialFolderOption]::DoNotVerify)
    if ([string]::IsNullOrWhiteSpace($base)) { throw (New-Refusal 'az-folder' 'refused: this account has no folder for application data, so the stamp has no place of its own for its Azure sign-in') }
    return [pscustomobject]@{ path = [System.IO.Path]::Combine([string[]] (@($base) + @($rules.path))); own = $true }
}

function Assert-OwnAzureFolder {
    # A sign-out only ever happens in the stamp's own folder: in one the caller named, other work may use the same sign-in.
    if (-not (Get-StampAzureFolder).own) { throw (New-Refusal 'signout-shared-folder' 'refused: AZURE_CONFIG_DIR is set, so the sign-in in that folder may belong to other work too; the stamp does not sign it out. az logout does, if that is what you want') }
}

function New-AzProcessStartInfo {
    # The one place an az process is described: the entry point (Resolve-AzCliStart), the argument list, and the environment:
    # what az.cmd sets before it starts python, then data/live-clients.json operator.az_environment and the folder of the
    # stamp's own sign-in, for every az call.
    param([Parameter(Mandatory)] $Start, [Parameter(Mandatory)][string[]] $Arguments)
    $psi = [System.Diagnostics.ProcessStartInfo]::new([string] $Start.file)
    foreach ($a in @($Start.prefix) + $Arguments) { $psi.ArgumentList.Add([string] $a) }
    foreach ($k in @($Start.env.Keys)) { $psi.Environment[[string] $k] = [string] $Start.env[$k] }
    $values = (Get-LiveClientRules).operator.az_environment.values
    foreach ($k in @($values.Keys)) { $psi.Environment[[string] $k] = [string] $values[$k] }
    $psi.Environment[[string] (Get-LiveClientRules).operator.az_folder.variable] = [string] (Get-StampAzureFolder).path
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    return $psi
}

function Invoke-AzCliProcess {
    # The default invoker: runs az with an argument list (no shell on any OS; see Resolve-AzCliStart) and returns exit code,
    # stdout and stderr.
    param([Parameter(Mandatory)][string[]] $Arguments)
    $psi = New-AzProcessStartInfo -Start (Resolve-AzCliStart) -Arguments $Arguments
    try { $proc = [System.Diagnostics.Process]::Start($psi) }
    catch [System.ComponentModel.Win32Exception] { throw (New-Refusal 'az-cli-missing' "refused: the Azure CLI ('az') was not found on PATH ($($_.Exception.Message)). Get it with stamp tools -Get where that works (the page's Get them), or install it; then run stamp signin") }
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

function New-NotSignedInRefusal {
    # The one text for "the CLI has no sign-in for the stamp". az's own line says "run az login"; that one goes to another folder.
    param([Parameter(Mandatory)][string] $What, [Parameter(Mandatory)] $Result)
    return (New-Refusal 'operator-not-signed-in' "refused: the stamp is not signed in. Run stamp signin (the page's Sign in): the stamp keeps its own Azure CLI sign-in, and a plain az login does not reach it. $What exited $($Result.exit): $(Get-AzFirstErrorLine ([string] $Result.stderr))")
}

function ConvertFrom-AzOutput {
    param([AllowNull()][AllowEmptyString()][string] $Text, [Parameter(Mandatory)][string] $What)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    try { return ($Text | ConvertFrom-Json -Depth 32) } catch { throw (New-Refusal 'az-cli-output' "refused: $What returned output that is not JSON") }
}

function Invoke-AzAccountShow {
    # `az account show --output json` (Learn: az account): the signed-in tenantId, id and name. Nothing else is read from the CLI.
    param([Parameter(Mandatory)][scriptblock] $AzInvoker)
    $r = & $AzInvoker @([string[]] (Get-LiveClientRules).operator.account_show_arguments)
    if ([int] $r.exit -ne 0) { throw (New-NotSignedInRefusal -What 'az account show' -Result $r) }
    return (ConvertFrom-AzOutput -Text ([string] $r.stdout) -What 'az account show')
}

function Invoke-AzSignIn {
    <#
      .SYNOPSIS
      stamp signin: the ONE place the stamp starts a sign-in (data/live-clients.json operator.signin). `az login --tenant <tenant>`
      in the browser, then `az account set --subscription <subscription>`. Both ids are the values file's and are checked as
      GUIDs first; each call is an argument list (no shell). az's output names the account and its subscriptions, so it is
      dropped: only the exit code is read, and a failure is named by its step, never by az's text. The data environment
      (the subscription selector switched off: it would wait for a key press) is set for the two az processes and put back.
    #>
    param([Parameter(Mandatory)][scriptblock] $AzInvoker, [Parameter(Mandatory)][string] $TenantId, [Parameter(Mandatory)][string] $SubscriptionId)
    if (-not (Test-Guid $TenantId)) { throw (New-Refusal 'tenant-id-shape' 'refused: the values file''s tenant_id is not a GUID') }
    if (-not (Test-Guid $SubscriptionId)) { throw (New-Refusal 'subscription-id-shape' 'refused: the values file''s subscription_id is not a GUID') }
    $rules = (Get-LiveClientRules).operator.signin
    $fill = { param($list) @($list | ForEach-Object { ([string] $_).Replace('{tenant_id}', $TenantId).Replace('{subscription_id}', $SubscriptionId) }) }
    $saved = @{}
    foreach ($k in @($rules.environment.Keys)) { $saved[$k] = [Environment]::GetEnvironmentVariable([string] $k); [Environment]::SetEnvironmentVariable([string] $k, [string] $rules.environment[$k]) }
    try {
        $login = & $AzInvoker @([string[]] (& $fill $rules.login_arguments))
        if ([int] $login.exit -ne 0) { throw (New-Refusal 'signin-failed' "refused: az login exited $($login.exit); the sign-in did not finish. Its output is not shown: it can name accounts") }
        $set = & $AzInvoker @([string[]] (& $fill $rules.set_arguments))
        if ([int] $set.exit -ne 0) { throw (New-Refusal 'signin-subscription' "refused: az account set exited $($set.exit): the signed-in account cannot select the values file's subscription") }
    } finally {
        foreach ($k in @($saved.Keys)) { [Environment]::SetEnvironmentVariable([string] $k, $saved[$k]) }
    }
}

function Invoke-AzSignOut {
    # stamp signout: removes every sign-in from the stamp's own folder (data/live-clients.json operator.signout). az's text is dropped: it can name accounts.
    param([Parameter(Mandatory)][scriptblock] $AzInvoker)
    Assert-OwnAzureFolder
    $r = & $AzInvoker @([string[]] (Get-LiveClientRules).operator.signout.arguments)
    if ([int] $r.exit -ne 0) { throw (New-Refusal 'signout-failed' "refused: az account clear exited $($r.exit); the stamp may still be signed in") }
}
