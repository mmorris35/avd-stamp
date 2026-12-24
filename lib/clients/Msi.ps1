# The MSI reader (stamp app): the properties data/app.json msi.properties names, and nothing else of the file. Windows only:
# Windows Installer itself opens the database, read-only.
Set-StrictMode -Version Latest

function New-LiveMsiReader {
    param([AllowNull()] $OnWindows = $null)
    if ($null -eq $OnWindows) { $OnWindows = [bool] $IsWindows }
    $msi = [pscustomobject]@{ kind = 'live'; name = 'Msi'; OnWindows = [bool] $OnWindows }
    # Returns an ordered map property -> value; a property the file does not hold is not in it.
    $msi | Add-Member ScriptMethod Read { param([string] $Path)
        $rules = Get-StampData 'app'
        if (-not $this.OnWindows) { throw (New-Refusal 'app-msi-windows' ([string] $rules.refusals.windows)) }
        $call = { param($Object, [string] $Name, [System.Reflection.BindingFlags] $Kind, [object[]] $Arguments)
            # COM takes the plain values only: a string PowerShell has wrapped (what Join-Path returns) is a type mismatch.
            $plain = [object[]]::new($Arguments.Count)
            for ($n = 0; $n -lt $plain.Count; $n++) { $plain[$n] = $Arguments[$n].PSObject.BaseObject }
            $Object.GetType().InvokeMember($Name, $Kind, $null, $Object, $plain) }
        $held = [System.Collections.Generic.List[object]]::new()
        $out = [ordered]@{}
        try {
            $installer = New-Object -ComObject WindowsInstaller.Installer; $held.Add($installer)
            $db = & $call $installer 'OpenDatabase' InvokeMethod @($Path, 0); $held.Add($db)   # 0: read-only
            $view = & $call $db 'OpenView' InvokeMethod @('SELECT `Property`, `Value` FROM `Property`'); $held.Add($view)
            $null = & $call $view 'Execute' InvokeMethod @()
            while ($true) {
                $row = & $call $view 'Fetch' InvokeMethod @()
                if ($null -eq $row) { break }
                $held.Add($row)
                $key = [string] (& $call $row 'StringData' GetProperty @(1))
                if (@($rules.msi.properties) -ccontains $key) { $out[$key] = [string] (& $call $row 'StringData' GetProperty @(2)) }
            }
            $null = & $call $view 'Close' InvokeMethod @()
        } catch { throw (New-Refusal 'app-msi-unreadable' ([string] $rules.refusals.unreadable)) }
        finally {
            # The database stays open until its objects are gone.
            for ($i = $held.Count - 1; $i -ge 0; $i--) { if ($null -ne $held[$i]) { $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($held[$i]) } }
        }
        $out }
    return $msi
}
