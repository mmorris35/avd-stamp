# The launcher client (stamp connect): opens the desktop's address on this machine. The address holds a user name, so
# nothing here logs it. Rules: data/connect.json launcher (the two allowed address shapes, the opener per system).
Set-StrictMode -Version Latest

function New-LiveLauncher {
    <#
      .SYNOPSIS
      The launcher client: HasHandler(scheme) and Open(address). Open starts only an address that begins with one of the two
      data prefixes (data/connect.json launcher.allowed_prefixes), without a command interpreter: on Windows the
      shell-execute API hands it to the registered handler or the default browser; elsewhere the data program gets the
      address as its one argument. Nothing is logged here. -Starter exists for tests: it receives the ProcessStartInfo.
    #>
    param([scriptblock] $Starter, [scriptblock] $HandlerProbe, [AllowNull()] $OnWindows = $null, [AllowNull()] $OnMacOS = $null)
    if ($null -eq $OnWindows) { $OnWindows = [bool] $IsWindows }
    if ($null -eq $OnMacOS) { $OnMacOS = [bool] $IsMacOS }
    if (-not $Starter) { $Starter = { param($StartInfo) $null = [System.Diagnostics.Process]::Start($StartInfo) } }
    if (-not $HandlerProbe) {
        # A URL protocol handler is a key under HKEY_CLASSES_ROOT named for the scheme, carrying the value "URL Protocol".
        $HandlerProbe = { param([string] $Scheme) $key = "Registry::HKEY_CLASSES_ROOT\$Scheme"; return ((Test-Path -LiteralPath $key) -and $null -ne (Get-ItemProperty -LiteralPath $key -Name 'URL Protocol' -ErrorAction SilentlyContinue)) }
    }
    $launcher = [pscustomobject]@{ kind = 'live'; name = 'Launcher'; Starter = $Starter; HandlerProbe = $HandlerProbe; OnWindows = [bool] $OnWindows; OnMacOS = [bool] $OnMacOS }
    $launcher | Add-Member -MemberType ScriptMethod -Name HasHandler -Value {
        param([string] $Scheme)
        if (-not $this.OnWindows) { return $false }
        if ($Scheme -notmatch '^[a-z][a-z0-9+.\-]*$') { return $false }
        try { return [bool] (& $this.HandlerProbe $Scheme) } catch { return $false }
    }
    $launcher | Add-Member -MemberType ScriptMethod -Name Open -Value {
        param([string] $Address)
        $rules = (Get-StampData 'connect').launcher
        $ok = $false
        foreach ($p in @($rules.allowed_prefixes)) { if ($Address.StartsWith([string] $p, [System.StringComparison]::Ordinal)) { $ok = $true } }
        if (-not $ok -or $Address -match '[\s"<>]') { throw (New-Refusal 'connect-address-shape' 'refused: the address to open is not one of the two shapes stamp connect builds') }
        if ($this.OnWindows) {
            $psi = [System.Diagnostics.ProcessStartInfo]::new($Address)
            $psi.UseShellExecute = $true   # the shell-execute API (the registered handler), not a command interpreter
        } else {
            $psi = [System.Diagnostics.ProcessStartInfo]::new([string] $(if ($this.OnMacOS) { $rules.openers.macos } else { $rules.openers.linux }))
            $psi.ArgumentList.Add($Address)
            $psi.UseShellExecute = $false
        }
        try { & $this.Starter $psi } catch { throw (New-Refusal 'connect-open-failed' "refused: the desktop could not be opened on this machine ($($_.Exception.GetType().Name))") }
    }
    return $launcher
}
