# The Azure CLI process helpers (J9). The CLI is used for exactly two things, both under the operator's own `az login`:
# `az account get-access-token` (lib/clients/Tokens.ps1, the operator token provider) and `az account show` (the account
# guard, data/gates.json account_guard). No REST request runs through the CLI: every Graph, ARM and blob call goes through
# lib/clients/Http.ps1 Send-LiveRequest, the one transport. Every call here is an argument LIST (no shell), so nothing in
# an argument is re-parsed.
Set-StrictMode -Version Latest

function Invoke-AzCliProcess {
    # The default invoker: runs az with an argument list and returns exit code, stdout and stderr. Refused on Windows, where
    # az is a .cmd file and cmd.exe re-parses & and quotes inside an argument: the operator paths run from Linux or macOS.
    param([Parameter(Mandatory)][string[]] $Arguments)
    if ($IsWindows) { throw (New-Refusal 'az-cli-platform' 'refused: the Azure CLI is called from Linux or macOS only (cmd.exe re-parses arguments passed to az.cmd)') }
    $psi = [System.Diagnostics.ProcessStartInfo]::new('az')
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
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
