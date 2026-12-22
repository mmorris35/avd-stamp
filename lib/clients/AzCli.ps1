# The Azure CLI process helpers (J9). The CLI is used for exactly two things, both under the operator's own `az login`:
# `az account get-access-token` (lib/clients/Tokens.ps1, the operator token provider) and `az account show` (the account
# guard, data/gates.json account_guard). No REST request runs through the CLI: every Graph, ARM and blob call goes through
# lib/clients/Http.ps1 Send-LiveRequest, the one transport. Every call here is an argument LIST (no shell), so nothing in
# an argument is re-parsed.
Set-StrictMode -Version Latest

function Resolve-AzCliStart {
    # What to start for one az call, without a shell. On Linux and macOS `az` is a script started directly. On Windows `az`
    # is az.cmd, and starting a .cmd runs cmd.exe, which re-parses & | and quotes inside an argument; so on Windows the CLI's
    # own Python entry point is started instead, with the same arguments az.cmd passes it (az.cmd is one line:
    # "%~dp0\..\python.exe" -IBm azure.cli %*). The python path comes from az.cmd's own location and its content is checked,
    # so a CLI laid out differently refuses by name instead of guessing.
    param([string] $AzCmdPath, [bool] $OnWindows = [bool] $IsWindows)
    if (-not $OnWindows) { return [pscustomobject]@{ file = 'az'; prefix = @(); env = @{} } }
    if (-not $AzCmdPath) {
        $cmd = @(Get-Command -Name 'az.cmd' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($cmd.Count -lt 1) { throw (New-Refusal 'az-cli-missing' "refused: the Azure CLI (az.cmd) was not found on PATH. The operator installs it and signs in with az login first; the stamp never starts a sign-in") }
        $AzCmdPath = [string] $cmd[0].Source
    }
    $text = Get-Content -LiteralPath $AzCmdPath -Raw -ErrorAction Stop
    if ($text -notmatch '\\\.\.\\python\.exe"?\s+-IBm\s+azure\.cli') { throw (New-Refusal 'az-cli-layout' "refused: $AzCmdPath does not start ..\python.exe -IBm azure.cli as expected, so the CLI's entry point can't be resolved safely") }
    $python = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($AzCmdPath), '..', 'python.exe'))
    if (-not (Test-Path -LiteralPath $python -PathType Leaf)) { throw (New-Refusal 'az-cli-layout' "refused: the Azure CLI's python ($python) next to $AzCmdPath is missing") }
    return [pscustomobject]@{ file = $python; prefix = @('-IBm', 'azure.cli'); env = @{ AZ_INSTALLER = 'MSI' } }
}

function Invoke-AzCliProcess {
    # The default invoker: runs az with an argument list (no shell on any OS; see Resolve-AzCliStart) and returns exit code,
    # stdout and stderr.
    param([Parameter(Mandatory)][string[]] $Arguments)
    $start = Resolve-AzCliStart
    $psi = [System.Diagnostics.ProcessStartInfo]::new([string] $start.file)
    foreach ($a in @($start.prefix) + $Arguments) { $psi.ArgumentList.Add([string] $a) }
    foreach ($k in @($start.env.Keys)) { $psi.Environment[[string] $k] = [string] $start.env[$k] }   # what az.cmd sets before it starts python
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try { $proc = [System.Diagnostics.Process]::Start($psi) }
    catch [System.ComponentModel.Win32Exception] { throw (New-Refusal 'az-cli-missing' "refused: the Azure CLI ('az') was not found on PATH ($($_.Exception.Message)). The operator installs it and signs in with az login first; the stamp never starts a sign-in") }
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
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    try { return ($Text | ConvertFrom-Json -Depth 32) } catch { throw (New-Refusal 'az-cli-output' "refused: $What returned output that is not JSON") }
}

function Invoke-AzAccountShow {
    # `az account show --output json` (Learn: az account): the signed-in tenantId, id and name. Nothing else is read from the CLI.
    param([Parameter(Mandatory)][scriptblock] $AzInvoker)
    $r = & $AzInvoker @([string[]] (Get-LiveClientRules).operator.account_show_arguments)
    if ([int] $r.exit -ne 0) { throw (New-Refusal 'operator-not-signed-in' "refused: az account show exited $($r.exit): $(Get-AzFirstErrorLine ([string] $r.stderr)). The operator signs in with az login first; the stamp never starts a sign-in") }
    return (ConvertFrom-AzOutput -Text ([string] $r.stdout) -What 'az account show')
}
