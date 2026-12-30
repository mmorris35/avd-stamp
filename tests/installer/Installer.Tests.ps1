# The MSI, on Windows: made by build/Installer.ps1 from the plan of the folder, read table by table, unpacked and held
# against that plan, and then installed, updated, refused and removed by Windows Installer itself, for the whole PC. A
# Windows user who is no administrator uses the installed copy, and is refused as an installer. tests/installer/Invoke-InstallerTests.ps1 lays the folder
# out, makes the real MSI and the user, and runs this file; it is not part of the suite's own list (tests/pester).
# The small MSIs come from the SAME function and the same WiX source around a plan of four files: they stand in where a
# test needs two versions. No tenant and no sign-in: practice mode and the folder's own fakes.
BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
    . (Join-Path $RepoRoot 'lib' 'Common.ps1')
    . (Join-Path $RepoRoot 'lib' 'clients' 'Tools.ps1')
    . (Join-Path $RepoRoot 'build' 'Folder.ps1')
    . (Join-Path $RepoRoot 'build' 'Installer.ps1')
    if (-not $env:STAMP_INSTALLER_INFO) { throw 'run tests/installer/Invoke-InstallerTests.ps1: it lays the folder out, makes the MSI and the Windows user these tests need' }
    $script:Info = Get-Content -LiteralPath $env:STAMP_INSTALLER_INFO -Raw | ConvertFrom-Json -AsHashtable
    $script:Rules = Get-StampData 'folder'
    $script:Ui = Get-StampData 'ui'
    $script:Out = [string] $Info.out
    $script:Stamp = Join-Path $Out ([string] $Rules.parts.stamp)
    $script:FolderPwsh = Join-Path $Out ([string] $Rules.parts.powershell) ([string] $Rules.powershell.program)
    $script:Mark = [string] $Rules.running.prefix + [string] $Rules.upgrade_code
    $script:Plan = Get-StampFolderPlan -Repo ([string] $Info.source) -Zip ([string] $Info.zip) -Published ([string] $Info.published)
    $script:Msiexec = Join-Path ([string] $env:SystemRoot) 'System32' 'msiexec.exe'
    $script:Logs = Join-Path ([string] $Info.home) 'logs'; $null = New-Item -ItemType Directory -Path $Logs -Force
    $script:Small = Join-Path ([string] $Info.root) 'small'; $null = New-Item -ItemType Directory -Path $Small -Force
    $script:LogNumber = 0
    $script:NoCommit = '0' * 40
    $script:Started = [System.Collections.Generic.List[object]]::new()
    try { Add-Type -AssemblyName 'System.Threading.AccessControl' } catch { Write-Verbose 'the type names find it by themselves' }

    function Invoke-Com {
        # COM takes plain values only (lib/clients/Msi.ps1).
        param($Object, [string] $Name, [string] $Kind = 'InvokeMethod', [object[]] $Arguments = @())
        $plain = [object[]]::new($Arguments.Count)
        for ($n = 0; $n -lt $plain.Count; $n++) { $plain[$n] = if ($null -eq $Arguments[$n]) { $null } else { $Arguments[$n].PSObject.BaseObject } }
        return $Object.GetType().InvokeMember($Name, [System.Reflection.BindingFlags] $Kind, $null, $Object, $plain)
    }
    function Invoke-MsiDatabase {
        # Opens an MSI with Windows Installer itself and gives the database to -Do; -Write opens it for changes and keeps them.
        param([Parameter(Mandatory)][string] $Msi, [Parameter(Mandatory)][scriptblock] $Do, [switch] $Write)
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $db = Invoke-Com $installer 'OpenDatabase' -Arguments @($Msi, $(if ($Write) { 1 } else { 0 }))
        try { & $Do $db; if ($Write) { $null = Invoke-Com $db 'Commit' } }
        finally { $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($db); $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer); [GC]::Collect(); [GC]::WaitForPendingFinalizers() }
    }
    function Get-MsiRows {
        # The rows of one query, each an array of texts, one after the other: wrap the call in @(). A table the MSI does not have gives no rows.
        param([Parameter(Mandatory)][string] $Msi, [Parameter(Mandatory)][string] $Sql)
        $rows = [System.Collections.Generic.List[object]]::new()
        $query = $Sql
        Invoke-MsiDatabase -Msi $Msi -Do { param($db)
            try { $view = Invoke-Com $db 'OpenView' -Arguments @($query) } catch { return }
            $null = Invoke-Com $view 'Execute'
            while ($true) {
                $row = Invoke-Com $view 'Fetch'
                if ($null -eq $row) { break }
                $count = [int] (Invoke-Com $row 'FieldCount' 'GetProperty')
                $rows.Add(@(foreach ($i in 1..$count) { [string] (Invoke-Com $row 'StringData' 'GetProperty' @($i)) }))
                $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($row)
            }
            $null = Invoke-Com $view 'Close'; $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
        }
        foreach ($r in $rows) { , $r }
    }
    function Edit-Msi {
        param([Parameter(Mandatory)][string] $Msi, [Parameter(Mandatory)][string[]] $Sql)
        $statements = @($Sql)
        Invoke-MsiDatabase -Msi $Msi -Write -Do { param($db)
            foreach ($s in $statements) { $view = Invoke-Com $db 'OpenView' -Arguments @($s); $null = Invoke-Com $view 'Execute'; $null = Invoke-Com $view 'Close'; $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($view) }
        }
    }
    function Get-MsiBinarySha256 {
        # The sha256 of each stream of the Binary table, by name. msiReadStreamBytes (1) gives one character for each byte.
        param([Parameter(Mandatory)][string] $Msi)
        $found = [ordered]@{}
        Invoke-MsiDatabase -Msi $Msi -Do { param($db)
            $view = Invoke-Com $db 'OpenView' -Arguments @('SELECT `Name`, `Data` FROM `Binary`'); $null = Invoke-Com $view 'Execute'
            while ($true) {
                $row = Invoke-Com $view 'Fetch'
                if ($null -eq $row) { break }
                $size = [int] (Invoke-Com $row 'DataSize' 'GetProperty' @(2))
                $text = [string] (Invoke-Com $row 'ReadStream' -Arguments @(2, $size, 1))
                $found[[string] (Invoke-Com $row 'StringData' 'GetProperty' @(1))] = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::Latin1.GetBytes($text))).ToLowerInvariant()
                $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($row)
            }
            $null = Invoke-Com $view 'Close'; $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
        }
        return $found
    }
    function Get-MsiWordCount {
        # The summary's Word Count (15): bit 3 (8) says that no elevation is needed. https://learn.microsoft.com/windows/win32/msi/word-count-summary
        param([Parameter(Mandatory)][string] $Msi)
        $script:WordCount = -1
        Invoke-MsiDatabase -Msi $Msi -Do { param($db) $summary = Invoke-Com $db 'SummaryInformation' 'GetProperty' @(0); $script:WordCount = [int] (Invoke-Com $summary 'Property' 'GetProperty' @(15)); $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($summary) }
        return $WordCount
    }
    function Find-InFile {
        param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Text)
        $all = [System.Text.Encoding]::Latin1.GetString([System.IO.File]::ReadAllBytes($Path))
        return ($all.IndexOf([System.Text.Encoding]::Latin1.GetString([System.Text.Encoding]::Unicode.GetBytes($Text)), [System.StringComparison]::Ordinal) -ge 0)
    }
    function Get-InstallerTableFaults {
        # What the brief's table test asks of a finished MSI, one line for each thing that is not so; none for a right one.
        param([Parameter(Mandatory)][string] $Msi, [Parameter(Mandatory)][string] $Library, [Parameter(Mandatory)][string] $MarkName, [Parameter(Mandatory)] $OfPlan)
        $check = $Rules.installer.check
        $binary = Get-MsiBinarySha256 -Msi $Msi
        if (@($binary.Keys).Count -ne 1) { "Binary: $(@($binary.Keys).Count) rows, not exactly one" }
        elseif ([string] @($binary.Values)[0] -cne (Get-FileSha256 -Path $Library)) { 'Binary: the DLL in the MSI is not the one that was just compiled' }
        if (-not (Find-InFile -Path $Library -Text $MarkName)) { "Binary: the compiled DLL does not hold the mark's name" }
        $actions = @(Get-MsiRows -Msi $Msi -Sql 'SELECT `Action`, `Type`, `Source`, `Target` FROM `CustomAction`')
        if ($actions.Count -ne 1) { "CustomAction: $($actions.Count) rows, not exactly one ($(@($actions | ForEach-Object { $_[0] }) -join ', '))" }
        foreach ($a in $actions) {
            if ($a[0] -cne [string] $check.action -or $a[3] -cne [string] $check.entry) { "CustomAction: $($a[0]) calls $($a[3])" }
            if ($a[1] -cne '1') { "CustomAction: $($a[0]) has type $($a[1]), not 1 (a DLL of the Binary table, immediate, not elevated)" }
        }
        $property = @{}; foreach ($p in @(Get-MsiRows -Msi $Msi -Sql 'SELECT `Property`, `Value` FROM `Property`')) { $property[$p[0]] = $p[1] }
        foreach ($want in @(@('ALLUSERS', '1'), @('MSIRESTARTMANAGERCONTROL', 'Disable'), @('UpgradeCode', [string] $Rules.upgrade_code), @('Manufacturer', [string] $Rules.publisher), @('ProductName', [string] $Rules.installer.product))) {
            if (-not $property.ContainsKey($want[0]) -or [string] $property[$want[0]] -cne $want[1]) { "Property: $($want[0]) is '$($property[$want[0]])', not '$($want[1])'" }
        }
        if ($property.ContainsKey('MSIINSTALLPERUSER')) { 'Property: MSIINSTALLPERUSER is a row: there is one kind only' }
        if ($property.ContainsKey('REINSTALLMODE')) { 'Property: REINSTALLMODE is a row (ICE40)' }
        if (((Get-MsiWordCount -Msi $Msi) -band 8) -ne 0) { 'Summary: the Word Count says that no elevation is needed, so Windows would not ask for the administrator' }
        $execute = @(Get-MsiRows -Msi $Msi -Sql 'SELECT `Action`, `Condition` FROM `InstallExecuteSequence`' | Where-Object { $_[0] -ceq [string] $check.action })
        if ($execute.Count -ne 1 -or $execute[0][1] -cne [string] $check.condition) { 'InstallExecuteSequence: the check is not there once with its condition' }
        foreach ($table in 'AdminExecuteSequence', 'AdminUISequence', 'AdvtExecuteSequence', 'InstallUISequence') {
            if (@(Get-MsiRows -Msi $Msi -Sql "SELECT ``Action`` FROM ``$table``" | Where-Object { $_[0] -ceq [string] $check.action }).Count -ne 0) { "${table}: the check stands in it" }
        }
        $version = [string] $property['ProductVersion']
        if (@(Get-MsiRows -Msi $Msi -Sql 'SELECT `VersionMin`, `VersionMax`, `Attributes` FROM `Upgrade`' | Where-Object { $_[0] -ceq $version -and $_[1] -ceq $version -and (([int] $_[2]) -band 2) -eq 2 }).Count -ne 1) { 'Upgrade: no row that only detects the same version' }
        $tables = @(Get-MsiRows -Msi $Msi -Sql 'SELECT `Name` FROM `_Tables`' | ForEach-Object { $_[0] })
        foreach ($table in 'ServiceInstall', 'ServiceControl', 'MsiAssembly', 'Environment') { if ($tables -ccontains $table) { "${table}: the MSI has this table" } }
        foreach ($r in @(Get-MsiRows -Msi $Msi -Sql 'SELECT `Registry`, `Root` FROM `Registry`')) { "Registry: the MSI writes $($r[0]) under root $($r[1])" }
        $files = @(Get-MsiRows -Msi $Msi -Sql 'SELECT `File` FROM `File`').Count
        if ($files -ne @($OfPlan.rows).Count) { "File: $files rows for $(@($OfPlan.rows).Count) rows of the plan" }
    }

    function Test-Mark {
        # What the installer asks: is the mark there? Only "it does not exist" means no.
        param([string] $Name = $Mark)
        $m = $null
        try { if ([System.Threading.MutexAcl]::TryOpenExisting($Name, [System.Security.AccessControl.MutexRights]::Synchronize, [ref] $m)) { $m.Dispose(); return $true }; return $false }
        catch [System.UnauthorizedAccessException] { return $true }
    }
    function Wait-Mark {
        param([bool] $There, [int] $Seconds = 60)
        $until = [datetime]::UtcNow.AddSeconds($Seconds)
        while ((Test-Mark) -ne $There -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 300 }
        Test-Mark | Should -Be $There -Because "the running mark should $(if ($There) { 'be there' } else { 'be gone' }) within $Seconds seconds"
    }
    function Set-AccountEnvironment {
        # Folders of its own for a program started here: temp, profile, and an Azure CLI folder that is empty.
        param([Parameter(Mandatory)] $StartInfo, [switch] $AsUser, [hashtable] $Environment = @{})
        $own = Join-Path ([string] $Info.home) $(if ($AsUser) { 'user' } else { 'runner' })
        $StartInfo.WorkingDirectory = $own
        foreach ($k in 'TEMP', 'TMP', 'LOCALAPPDATA', 'APPDATA', 'USERPROFILE', 'HOME') { $d = Join-Path $own $k.ToLowerInvariant(); $null = New-Item -ItemType Directory -Path $d -Force; $StartInfo.Environment[$k] = $d }
        $azure = Join-Path $own 'no-azure'; $null = New-Item -ItemType Directory -Path $azure -Force
        $StartInfo.Environment['AZURE_CONFIG_DIR'] = $azure
        foreach ($k in 'STAMP_FAKE_CLIENTS', 'STAMP_FAKE_STATE_DIR', 'STAMP_FAKE_CONSOLE', 'STAMP_INSTALLER_KEY', 'STAMP_FOLDER_KEY', 'STAMP_APP_PASSWORD', 'PSExecutionPolicyPreference', 'STAMP_APP_DATA') { $null = $StartInfo.Environment.Remove($k) }
        foreach ($k in @($Environment.Keys)) { $StartInfo.Environment[[string] $k] = [string] $Environment[$k] }
        if ($AsUser) { $StartInfo.UserName = [string] $Info.user; $StartInfo.PasswordInClearText = [string] $env:STAMP_INSTALLER_KEY; $StartInfo.LoadUserProfile = $true; $StartInfo.Environment['USERNAME'] = [string] $Info.user }
    }
    function Start-Program {
        # A program with pipes, as the ordinary user or under this account. It is ended in AfterAll if a test leaves it.
        param([Parameter(Mandatory)][string] $File, [string[]] $Arguments = @(), [switch] $AsUser, [hashtable] $Environment = @{})
        $si = [System.Diagnostics.ProcessStartInfo]::new($File)
        $si.UseShellExecute = $false; $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.CreateNoWindow = $true
        foreach ($a in $Arguments) { $si.ArgumentList.Add($a) }
        Set-AccountEnvironment -StartInfo $si -AsUser:$AsUser -Environment $Environment
        $p = [System.Diagnostics.Process]::Start($si)
        $Started.Add($p)
        return $p
    }
    function Start-Server {
        # A server of Stamp in practice mode (ui.ps1 -App -Offline) from -From, with pipes; waits for its address.
        param([string] $From = $Out, [switch] $AsUser, [hashtable] $Environment = @{})
        $program = Join-Path $From ([string] $Rules.parts.powershell) ([string] $Rules.powershell.program)
        $p = Start-Program -File $program -Arguments @('-NoProfile', '-NonInteractive', '-File', (Join-Path $From ([string] $Rules.parts.stamp) 'ui.ps1'), '-App', '-Offline') -AsUser:$AsUser -Environment $Environment
        $errors = $p.StandardError.ReadToEndAsync()
        $address = $null
        $until = [datetime]::UtcNow.AddSeconds(180)
        $pending = $p.StandardOutput.ReadLineAsync()
        while ($null -eq $address -and [datetime]::UtcNow -lt $until) {
            if (-not $pending.Wait(500)) { continue }
            $line = $pending.Result
            if ($null -eq $line) { break }
            if ($line -match '^http://127\.0\.0\.1:\d+/\?t=\S+$') { $address = $line } else { $pending = $p.StandardOutput.ReadLineAsync() }
        }
        if ($null -eq $address) { $null = $errors.Wait(5000); throw "the server gave no address. It said: $(if ($errors.IsCompleted) { $errors.Result })" }
        $handler = [System.Net.Http.HttpClientHandler]::new(); $handler.AllowAutoRedirect = $false; $handler.UseCookies = $false; $handler.UseProxy = $false
        $client = [System.Net.Http.HttpClient]::new($handler); $client.Timeout = [timespan]::FromSeconds(30)
        $u = [uri] $address
        $s = [pscustomobject]@{ Process = $p; Client = $client; Origin = "http://$($u.Host):$($u.Port)"; Cookie = $null; Rest = $p.StandardOutput.ReadToEndAsync() }
        $first = Send-Server -Server $s -Path $u.PathAndQuery
        $first.Status | Should -Be 303
        $s.Cookie = $first.SetCookie
        return $s
    }
    function Send-Server {
        param($Server, [string] $Method = 'GET', [Parameter(Mandatory)][string] $Path, [string] $Body)
        $m = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), "$($Server.Origin)$Path")
        if ($Server.Cookie) { $null = $m.Headers.TryAddWithoutValidation('Cookie', "$([string] $Ui.security.cookie_name)=$($Server.Cookie)") }
        if ($Method -ceq 'POST') { $null = $m.Headers.TryAddWithoutValidation('Origin', $Server.Origin); $m.Content = [System.Net.Http.StringContent]::new($Body, [Text.Encoding]::UTF8, 'application/json') }
        $r = $Server.Client.SendAsync($m).GetAwaiter().GetResult()
        $text = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $json = $null
        try { $json = $text | ConvertFrom-Json -AsHashtable } catch { $json = $null }
        $cookie = $null; $values = $null
        if ($r.Headers.TryGetValues('Set-Cookie', [ref] $values)) { $cookie = (([string] (@($values)[0])) -split ';')[0].Split('=', 2)[1] }
        return [pscustomobject]@{ Status = [int] $r.StatusCode; Text = $text; Json = $json; SetCookie = $cookie }
    }
    function Wait-ServerState {
        param($Server, [string[]] $State, [int] $Seconds = 300)
        $until = [datetime]::UtcNow.AddSeconds($Seconds); $s = $null
        while ([datetime]::UtcNow -lt $until) {
            $s = (Send-Server -Server $Server -Path '/api/state').Json
            if ([string] $s.state -in $State) { return $s }
            Start-Sleep -Milliseconds 150
        }
        throw "waited for $($State -join ', '); still $($s.state)"
    }
    function Stop-Server {
        # The polite end: the line close, as the app sends it.
        param($Server)
        if ($Server.Process.HasExited) { return }
        $Server.Process.StandardInput.WriteLine('close'); $Server.Process.StandardInput.Flush()
        if (-not $Server.Process.WaitForExit(120000)) { $Server.Process.Kill($true) }
    }
    function Get-ChildProcesses {
        param([Parameter(Mandatory)][int] $Of)
        return @(Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $Of" | ForEach-Object { [pscustomobject]@{ Id = [int] $_.ProcessId; Name = [string] $_.Name } })
    }

    function Invoke-Msi {
        # msiexec, silent, with a whole log, as the ordinary user or under this account. Returns exit, log (its text),
        # file (the log) and folder (INSTALLFOLDER as the log names it; '' when it names none).
        param([Parameter(Mandatory)][string] $Arguments, [switch] $AsUser, [int] $Seconds = 2400)
        $script:LogNumber++
        $log = Join-Path $Logs "msi-$LogNumber.log"
        $si = [System.Diagnostics.ProcessStartInfo]::new($Msiexec)
        $si.UseShellExecute = $false; $si.CreateNoWindow = $true
        $si.Arguments = "$Arguments /qn /norestart /l*v `"$log`""
        $si.WorkingDirectory = [string] $Info.home
        if ($AsUser) {
            $si.UserName = [string] $Info.user; $si.PasswordInClearText = [string] $env:STAMP_INSTALLER_KEY; $si.LoadUserProfile = $true
            $temp = Join-Path ([string] $Info.home) 'msi-temp'; $null = New-Item -ItemType Directory -Path $temp -Force
            $si.Environment['TEMP'] = $temp; $si.Environment['TMP'] = $temp
            foreach ($k in 'STAMP_INSTALLER_KEY', 'STAMP_FOLDER_KEY', 'LOCALAPPDATA', 'APPDATA', 'USERPROFILE', 'HOMEPATH', 'USERNAME') { $null = $si.Environment.Remove($k) }
        }
        $p = [System.Diagnostics.Process]::Start($si)
        if (-not $p.WaitForExit($Seconds * 1000)) { $p.Kill($true); throw "msiexec $Arguments did not end within $Seconds seconds" }
        $text = if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Raw } else { '' }
        $folder = [regex]::Match($text, '(?m)^Property\([SC]\): INSTALLFOLDER = (.+?)\s*$').Groups[1].Value
        Write-Host "installer: msiexec $Arguments$(if ($AsUser) { ' (as the user)' }) ended with $($p.ExitCode)$(if ($folder) { "; INSTALLFOLDER $folder" })"
        return [pscustomobject]@{ exit = $p.ExitCode; log = $text; file = $log; folder = $folder.TrimEnd('\') }
    }
    function Show-MsiLog {
        # The lines of an installer's log that say why: for a test that failed, or (-Print) for the run's own output.
        param($Run, [switch] $Print)
        $why = 'refused:|Error \d{4}|Return value 3|Note: 1: (1708|1709|1925|2318|1720|2738|2739)|PROPERTY CHANGE: (Adding|Deleting|Modifying) (ALLUSERS|MSIINSTALLPERUSER|STAMP[A-Z]+|REINSTALLMODE|Installed|UPGRADINGPRODUCTCODE)|Disallowing|Won''t Overwrite|Doing action: (RemoveExistingProducts|StampRunningCheck|LaunchConditions)|Rollback|Original package|forbidden|Product: .* -- |MainEngineThread is returning|Executing op: (Header|ProductPublish|ProductUnpublish|ProductRegister|ProductUnregister|CustomActionSchedule|CustomActionRollback)|is not installed|This action is only valid'
        $lines = @($Run.log -split "`r?`n" | Where-Object { $_ -cmatch $why } | Select-Object -First 70)
        $text = "msiexec ended with $($Run.exit). Its log ($($Run.file)) says:`n$($lines -join "`n")"
        if ($Print) { $text -split "`n" | ForEach-Object { Write-Host "installer|   $_" } } else { return $text }
    }
    function Show-MsiProducts {
        # What Windows Installer itself holds of our products, for every user and for the PC: code, version, state, where.
        $installer = New-Object -ComObject WindowsInstaller.Installer
        try {
            foreach ($one in @(Invoke-Com $installer 'ProductsEx' 'GetProperty' @('', 's-1-1-0', 7))) {
                $code = [string] (Invoke-Com $one 'ProductCode' 'GetProperty')
                $about = foreach ($name in 'ProductName', 'VersionString', 'InstallLocation', 'LocalPackage') { try { "$name=$(Invoke-Com $one 'InstallProperty' 'GetProperty' @($name))" } catch { "$name=?" } }
                Write-Host "installer|   product $code state $(Invoke-Com $one 'State' 'GetProperty') context $(Invoke-Com $one 'Context' 'GetProperty') user $(Invoke-Com $one 'UserSid' 'GetProperty') $($about -join ' ')"
            }
        } catch { Write-Host "installer|   the products could not be listed: $($_.Exception.Message)" }
        finally { $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer) }
    }
    function Show-MsiLogEnd {
        # The log from the first step that failed to its end, as it is: what the rollback did.
        param($Run, [int] $Most = 260)
        $lines = @($Run.log -split "`r?`n"); $at = 0
        for ($n = 0; $n -lt $lines.Count; $n++) { if ($lines[$n] -cmatch 'Error 1720|Return value 3') { $at = $n; break } }
        $lines[$at..([Math]::Min($lines.Count - 1, $at + $Most))] | Where-Object { $_ -cnotmatch '^Property\(|Note: 1: 2318 2:\s*$' } | ForEach-Object { Write-Host "installer|   $_" }
    }
    function Compare-Installed {
        param([Parameter(Mandatory)][string] $Folder, [Parameter(Mandatory)] $Of)
        return @(Compare-StampFolder -Folder $Folder -Plan $Of.plan -Zip $Of.zip -Version $Of.version -Commit $NoCommit)
    }

    function New-SmallInput {
        # A plan of the folder's shape with four files, its sources and a folder laid out from them: a program for the
        # Start menu entry and its picture, a text, and a library with a file version of its own.
        param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][string] $Version, [Parameter(Mandatory)][string] $Library)
        $dir = Join-Path $Small $Name; $source = Join-Path $dir 'source'; $folder = Join-Path $dir 'folder'
        $picture = "$([string] $Rules.parts.stamp)/$([string] $Rules.installer.icon)"
        $null = New-Item -ItemType Directory -Path (Join-Path $source 'stamp' 'data'), (Join-Path $source 'lib'), (Split-Path -Parent (Join-Path $source $picture)) -Force
        [System.IO.File]::Copy((Join-Path $Out $picture), (Join-Path $source $picture))
        [System.IO.File]::Copy((Join-Path $Out ([string] $Rules.app.program)), (Join-Path $source ([string] $Rules.app.program)))
        Set-Content -LiteralPath (Join-Path $source 'stamp' 'data' 'note.txt') -Value "small $Name $Version"
        [System.IO.File]::Copy($Library, (Join-Path $source 'lib' 'Versioned.dll'))
        $rows = @(foreach ($to in [string] $Rules.app.program, 'stamp/data/note.txt', $picture, 'lib/Versioned.dll') { [ordered]@{ to = $to; from = 'file'; source = (Join-Path $source $to.Replace('/', '\')) } })
        Copy-Item -LiteralPath $source -Destination $folder -Recurse
        $zip = Join-Path $dir 'empty.zip'
        [System.IO.Compression.ZipFile]::Open($zip, [System.IO.Compression.ZipArchiveMode]::Create).Dispose()
        return [pscustomobject]@{ name = $Name; dir = $dir; plan = [pscustomobject]@{ rows = $rows; licences = @() }; folder = $folder; zip = $zip; version = $Version; msi = (Join-Path $dir "$Name.msi"); library = ''; product_code = '' }
    }
    function New-SmallMsi {
        param([Parameter(Mandatory)] $Of, [string] $MarkName)
        $started = [datetime]::UtcNow
        $made = New-StampInstallerFromPlan -Plan $Of.plan -Folder $Of.folder -Zip $Of.zip -Version $Of.version -Commit $NoCommit -Repo $RepoRoot -Wix ([string] $Info.wix) -Work (Join-Path $Of.dir 'work') -Out $Of.msi -Mark $MarkName
        Write-Host "installer: small MSI $($Of.name) $($Of.version) made in $([int] ([datetime]::UtcNow - $started).TotalSeconds) s, product $($made.product_code)$(if ($made.said) { "; WiX said: $($made.said)" })"
        $Of.library = $made.library; $Of.product_code = $made.product_code
        return $Of
    }
    function Get-RefusalReason {
        param([scriptblock] $Do)
        try { & $Do | Out-Null } catch {
            $ex = $_.Exception
            while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if ($ex -is [StampRefusal]) { return [string] $ex.Reason }
            throw
        }
        return 'no refusal'
    }
    function New-PersonFiles {
        # What a person's Stamp keeps outside the program, by the names the code uses, each with a file in it: the app's
        # settings and log (app/Files.cs AppPaths.DataDir), the fetched tools (data/tools.json folder), the Azure
        # sign-in's own folder (data/live-clients.json operator.az_folder.path), and a values file with its state folder
        # and Terraform's own folder in it (data/terraform.json cli.data_dir). Returns the folders.
        param([Parameter(Mandatory)][string] $LocalAppData, [Parameter(Mandatory)][string] $Work)
        $app = Join-Path $LocalAppData 'avd-stamp' 'app'
        $tools = [System.IO.Path]::Combine([string[]] (@($LocalAppData) + @((Get-StampData 'tools').folder)))
        $azure = [System.IO.Path]::Combine([string[]] (@($LocalAppData) + @((Get-StampData 'live-clients').operator.az_folder.path)))
        $state = Join-Path $Work 'state'
        $data = Join-Path $state ([string] (Get-StampData 'terraform').cli.data_dir)
        foreach ($d in $app, (Join-Path $tools 'terraform-0.0.0'), $azure, $data) { $null = New-Item -ItemType Directory -Path $d -Force }
        Set-Content -LiteralPath (Join-Path $app 'settings.json') -Value '{ "Values": null }'
        Set-Content -LiteralPath (Join-Path $app 'app.log') -Value 'a line of the log'
        Set-Content -LiteralPath (Join-Path $tools 'terraform-0.0.0' 'tool.txt') -Value 'a fetched tool'
        Set-Content -LiteralPath (Join-Path $azure 'sign-in.txt') -Value 'the sign-in''s own file'
        Set-Content -LiteralPath (Join-Path $data 'provider.txt') -Value 'what terraform keeps'
        Set-Content -LiteralPath (Join-Path $state 'current.json') -Value '{ "state": "applied" }'
        Set-Content -LiteralPath (Join-Path $Work 'values.json') -Value '{ "state_dir": "state" }'
        return @($app, $tools, $azure, $Work)
    }
    function Get-PersonState { param([string[]] $Folders) return @(foreach ($f in $Folders) { Get-StampFolderState -Folder $f | ConvertTo-Json -Depth 5 -Compress }) -join "`n" }
    function Get-StartMenuEntry { return (Join-Path ([string] $env:ProgramData) 'Microsoft\Windows\Start Menu\Programs' "$([string] $Rules.installer.shortcut).lnk") }

    # Two libraries of the folder itself whose own file versions differ: the higher one goes into version n, the lower
    # one into n+1, at the same place.
    $versioned = @(Get-ChildItem -LiteralPath $Out -Filter '*.dll' -File | ForEach-Object { $v = $_.VersionInfo; if ($v.FileMajorPart -gt 0) { [pscustomobject]@{ path = $_.FullName; version = [version]::new($v.FileMajorPart, $v.FileMinorPart, $v.FileBuildPart, $v.FilePrivatePart) } } } | Sort-Object version)
    $script:Low = $versioned[0]; $script:High = $versioned[-1]
    Write-Host "installer: the library with the lower file version is $(Split-Path -Leaf $Low.path) $($Low.version), the higher one $(Split-Path -Leaf $High.path) $($High.version)"
    $script:TestMark = 'Global\stamp-installer-test-' + [guid]::NewGuid().ToString('N')
    $script:V1 = New-SmallMsi -Of (New-SmallInput -Name 'n' -Version '1.0.0' -Library $High.path)
    $script:V2 = New-SmallMsi -Of (New-SmallInput -Name 'n-plus-1' -Version '1.0.1' -Library $Low.path)
    $script:V1Again = New-SmallMsi -Of (New-SmallInput -Name 'n-again' -Version '1.0.0' -Library $High.path)
    $script:V1Stuck = New-SmallMsi -Of (New-SmallInput -Name 'n-stuck' -Version '1.0.0' -Library $High.path) -MarkName $TestMark
    # n+2 with a step that fails after its files are written: a program that ends with 1 (cmd.exe /c exit 1), deferred,
    # just before InstallFinalize, in the part Windows Installer rolls back. A build of its own (its own product and
    # package code), changed after it was made; only this test's file has the action. Type 1074: a program named by a
    # property, deferred. (A script action, type 1061 or 3109, runs inside Windows Installer's own service; after its
    # failure the rollback of a non-administrator's install was refused every row of the records, error 5.)
    $script:V3Fails = New-SmallMsi -Of (New-SmallInput -Name 'n-plus-2-fails' -Version '1.0.2' -Library $Low.path)
    $finalize = [int] (@(Get-MsiRows -Msi $V3Fails.msi -Sql 'SELECT `Action`, `Sequence` FROM `InstallExecuteSequence`' | Where-Object { $_[0] -ceq 'InstallFinalize' })[0][1])
    Edit-Msi -Msi $V3Fails.msi -Sql @("INSERT INTO ``Property`` (``Property``, ``Value``) VALUES ('StampTestProgram', '$([string] $env:ComSpec)')", "INSERT INTO ``CustomAction`` (``Action``, ``Type``, ``Source``, ``Target``) VALUES ('StampTestFails', 1074, 'StampTestProgram', '/c exit 1')", "INSERT INTO ``InstallExecuteSequence`` (``Action``, ``Sequence``) VALUES ('StampTestFails', $($finalize - 1))")
}

AfterAll {
    foreach ($p in $Started) { try { if (-not $p.HasExited) { $p.Kill($true) } } catch { Write-Verbose 'gone already' } }
}

Describe 'the MSI is made from the plan of the folder, and holds what the brief''s table test asks' {
    It 'its name says that it is not signed, with data''s word' {
        Split-Path -Leaf ([string] $Info.msi) | Should -BeExactly (Get-StampInstallerName -Version ([string] $Info.version) -Signed $false)
        Split-Path -Leaf ([string] $Info.msi) | Should -Match ([regex]::Escape([string] $Ui.shell.unsigned.word))
        Get-StampInstallerName -Version '1.2.3' -Signed $true | Should -BeExactly 'Stamp-1.2.3.msi' -Because 'a signed build has no such word'
        (Get-StampBuildFile -Root $Stamp)['signed'] | Should -BeFalse -Because 'the build file of the folder says that nothing is signed'
    }
    It 'the tables: one DLL in Binary, the one just compiled, with data''s mark in it; one action, type 1; ALLUSERS=1 and no other kind, the Restart Manager off; Windows asks for the administrator; the check in the execute sequence only; one File row for each row of the plan' {
        $faults = @(Get-InstallerTableFaults -Msi ([string] $Info.msi) -Library ([string] $Info.library) -MarkName $Mark -OfPlan $Plan)
        $faults | Should -BeNullOrEmpty
        @(Get-InstallerTableFaults -Msi $V1.msi -Library $V1.library -MarkName $Mark -OfPlan $V1.plan) | Should -BeNullOrEmpty -Because 'the small MSIs are made by the same function'
    }
    It 'twin: an MSI with one more action, an elevated one, fails the same test; so does one with the Restart Manager on' {
        $more = Join-Path $Small 'one-more-action.msi'
        [System.IO.File]::Copy($V1.msi, $more)
        Edit-Msi -Msi $more -Sql @("INSERT INTO ``CustomAction`` (``Action``, ``Type``, ``Source``, ``Target``) VALUES ('Another', 3073, 'StampRunning', 'StampRunningCheck')", "DELETE FROM ``Property`` WHERE ``Property`` = 'MSIRESTARTMANAGERCONTROL'")
        $faults = @(Get-InstallerTableFaults -Msi $more -Library $V1.library -MarkName $Mark -OfPlan $V1.plan)
        ($faults -join "`n") | Should -Match 'CustomAction: 2 rows'
        ($faults -join "`n") | Should -Match 'type 3073'
        ($faults -join "`n") | Should -Match 'MSIRESTARTMANAGERCONTROL'
        @(Get-InstallerTableFaults -Msi $V1Stuck.msi -Library $V1Stuck.library -MarkName $Mark -OfPlan $V1.plan) -join "`n" | Should -Match 'does not hold the mark''s name' -Because 'a DLL compiled with another name is not data''s'
        @(Get-InstallerTableFaults -Msi $V1.msi -Library $V1Stuck.library -MarkName $Mark -OfPlan $V1.plan) -join "`n" | Should -Match 'not the one that was just compiled'
    }
    It 'an administrative install (msiexec /a), with the running mark held, unpacks exactly the plan: byte for byte, both ways, and the one .msi more' {
        $held = Enter-StampRunning
        try {
            Test-Mark | Should -BeTrue
            $target = Join-Path ([string] $Info.root) 'unpacked'
            $run = Invoke-Msi -Arguments "/a `"$([string] $Info.msi)`" TARGETDIR=`"$target`""
            $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        } finally { $held.Dispose() }
        $program = @(Get-ChildItem -LiteralPath $target -Recurse -File -Filter ([string] $Rules.app.program))
        $program.Count | Should -Be 1
        $unpacked = $program[0].DirectoryName
        @(Compare-StampFolder -Folder $unpacked -Plan $Plan -Zip ([string] $Info.zip) -Version ([string] $Info.version) -Commit ([string] $Info.commit)) | Should -BeNullOrEmpty
        $beside = @(Get-ChildItem -LiteralPath $target -Recurse -File | Where-Object { -not $_.FullName.StartsWith($unpacked + '\', [System.StringComparison]::OrdinalIgnoreCase) })
        $beside.Count | Should -Be 1 -Because "only the .msi lies beside the files: $($beside.FullName -join ', ')"
        $beside[0].Extension | Should -Be '.msi'
        Write-Host "installer: msiexec /a unpacked $(@($Plan.rows).Count) files that are the plan, and one .msi beside them"
        Remove-Item -LiteralPath $target -Recurse -Force
    }
    It 'twin: a folder with <what> is refused by name and no MSI is made' -ForEach @(
        @{ what = 'one file more'; line = 'too many: stamp/data/more.txt' }
        @{ what = 'one file less'; line = 'too few: stamp/data/note.txt' }
        @{ what = 'one file changed'; line = 'differs: stamp/data/note.txt' }
    ) {
        $in = New-SmallInput -Name ('twin-' + $what.Replace(' ', '-')) -Version '1.0.0' -Library $High.path
        $note = Join-Path $in.folder 'stamp' 'data' 'note.txt'
        switch ($what) {
            'one file more' { Set-Content -LiteralPath (Join-Path $in.folder 'stamp' 'data' 'more.txt') -Value 'more' }
            'one file less' { Remove-Item -LiteralPath $note }
            'one file changed' { Add-Content -LiteralPath $note -Value 'changed' }
        }
        $said = ''
        try { $null = New-SmallMsi -Of $in } catch { $said = [string] $_.Exception.Message }
        $said | Should -Match 'refused: installer-folder-differs'
        $said | Should -Match ([regex]::Escape($line))
        Test-Path -LiteralPath $in.msi | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $in.dir 'work') | Should -BeFalse -Because 'the comparison comes before the compiler and before WiX'
    }
    It 'no C compiler on the machine: refused by name, and no MSI without the check' {
        $in = New-SmallInput -Name 'no-compiler' -Version '1.0.0' -Library $High.path
        $was = ${env:ProgramFiles(x86)}
        try {
            ${env:ProgramFiles(x86)} = Join-Path $Small 'no-such-folder'
            Get-RefusalReason { New-SmallMsi -Of $in } | Should -Be 'installer-no-compiler'
        } finally { ${env:ProgramFiles(x86)} = $was }
        Test-Path -LiteralPath $in.msi | Should -BeFalse
    }
    It 'the PowerShell in the folder carries its maker''s valid signature (twin: with one byte changed it does not)' {
        $signature = Get-AuthenticodeSignature -LiteralPath $FolderPwsh
        [string] $signature.Status | Should -Be 'Valid'
        [string] $signature.SignerCertificate.Subject | Should -Match 'O=Microsoft Corporation'
        $changed = Join-Path $Small 'pwsh-changed.exe'
        $bytes = [System.IO.File]::ReadAllBytes($FolderPwsh)
        $at = [int] ($bytes.Length / 2); $bytes[$at] = $bytes[$at] -bxor 1
        [System.IO.File]::WriteAllBytes($changed, $bytes)
        [string] (Get-AuthenticodeSignature -LiteralPath $changed).Status | Should -Not -Be 'Valid'
    }
}

Describe 'signing, with a test certificate of this machine''s own that this machine trusts and no other' {
    BeforeAll {
        $script:SignOn = [ordered]@{ on = $true; hash = 'SHA256'; timestamp = ''; scripts = '\.ps1$' }
        $script:SignDir = Join-Path ([string] $Info.root) 'signing'; $null = New-Item -ItemType Directory -Path $SignDir -Force
        function New-TestCertificate {
            # A code-signing certificate made here, with its key in this account's store; it goes again in AfterAll.
            # https://learn.microsoft.com/powershell/module/pki/new-selfsignedcertificate
            param([string] $Name)
            return (New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=$Name" -CertStoreLocation 'Cert:\CurrentUser\My' -KeyUsage DigitalSignature -NotAfter ([datetime]::Now.AddDays(1)))
        }
        function Copy-ToSign { param([string] $From, [string] $As) $to = Join-Path $SignDir $As; Copy-Item -LiteralPath $From -Destination $to -Force; return $to }
        $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $script:Trusted = New-TestCertificate -Name "stamp test $id trusted"
        $script:Stranger = New-TestCertificate -Name "stamp test $id stranger"
        # This machine trusts the first one, and only its public half goes there: the machine's own roots, which an
        # administrator may write without a window that asks.
        $script:Roots = [System.Security.Cryptography.X509Certificates.X509Store]::new('Root', 'LocalMachine')
        $Roots.Open('ReadWrite')
        $script:Public = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($Trusted.RawData)
        $Roots.Add($Public)
    }
    AfterAll {
        if ($null -ne $Roots) { try { $Roots.Remove($Public) } finally { $Roots.Close() } }
        foreach ($c in $Trusted, $Stranger) {
            if ($null -eq $c) { continue }
            Remove-Item -LiteralPath "Cert:\CurrentUser\My\$($c.Thumbprint)" -DeleteKey -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath "Cert:\CurrentUser\CA\$($c.Thumbprint)" -ErrorAction SilentlyContinue   # Windows puts a copy there
        }
    }
    It 'the program as dotnet publish wrote it carries no signature, and the switch in data is off: signed is false' {
        Test-StampSigned -Path (Join-Path ([string] $Info.published) ([string] $Rules.app.program)) | Should -BeFalse
        $Rules.signing.on | Should -BeFalse
        Invoke-StampSigning -Files @((Copy-ToSign (Join-Path ([string] $Info.published) ([string] $Rules.app.program)) 'off.exe')) -Certificate ([string] $Trusted.Thumbprint) | Should -BeFalse
        Test-StampSigned -Path (Join-Path $SignDir 'off.exe') | Should -BeFalse
    }
    It 'on, the program, its library and a script are signed with the trusted certificate: each signature is read back as valid, by that certificate, and the build file and the MSI''s name follow from what was read' {
        $program = Copy-ToSign (Join-Path ([string] $Info.published) ([string] $Rules.app.program)) 'Stamp.exe'
        $library = Copy-ToSign (Join-Path ([string] $Info.published) ([string] $Rules.app.program_library)) 'Stamp.dll'
        $ours = Copy-ToSign (Join-Path ([string] $Info.source) 'stamp.ps1') 'stamp.ps1'
        Invoke-StampSigning -Files @($program, $library, $ours) -Certificate ([string] $Trusted.Thumbprint) -Rules $SignOn | Should -BeTrue
        foreach ($f in $program, $library, $ours) {
            Test-StampSigned -Path $f | Should -BeTrue -Because $f
            (Get-AuthenticodeSignature -LiteralPath $f).SignerCertificate.Thumbprint | Should -Be $Trusted.Thumbprint
        }
        $signed = Test-StampSigned -Path $program
        (Get-StampFolderBuildText -Version '1.2.3' -Commit $NoCommit -Signed $signed | ConvertFrom-Json).signed | Should -BeTrue
        Get-StampInstallerName -Version '1.2.3' -Signed $signed | Should -BeExactly 'Stamp-1.2.3.msi'
        Get-FileSha256 -Path $program | Should -Not -Be (Get-FileSha256 -Path (Join-Path ([string] $Info.published) ([string] $Rules.app.program))) -Because 'the signed copy has other bytes, which is why the step stands before the plan'
    }
    It 'twin: signed with a certificate this machine does not trust, the switch on: refused, signing-not-valid; the signature is not valid, so signed is false and the name says UNSIGNED' {
        $program = Copy-ToSign (Join-Path ([string] $Info.published) ([string] $Rules.app.program)) 'stranger.exe'
        Get-RefusalReason { Invoke-StampSigning -Files @($program) -Certificate ([string] $Stranger.Thumbprint) -Rules $SignOn } | Should -Be 'signing-not-valid'
        (Get-AuthenticodeSignature -LiteralPath $program).SignerCertificate.Thumbprint | Should -Be $Stranger.Thumbprint -Because 'it carries a signature'
        Test-StampSigned -Path $program | Should -BeFalse -Because 'and this machine does not read it as valid'
        (Get-StampFolderBuildText -Version '1.2.3' -Commit $NoCommit -Signed (Test-StampSigned -Path $program) | ConvertFrom-Json).signed | Should -BeFalse
        Get-StampInstallerName -Version '1.2.3' -Signed (Test-StampSigned -Path $program) | Should -Match ([regex]::Escape([string] $Ui.shell.unsigned.word))
    }
    It 'every file is read back, not only the program: one that can''t carry a signature is refused, signing-not-valid; and a valid signature of another certificate is not ours' {
        $program = Copy-ToSign (Join-Path ([string] $Info.published) ([string] $Rules.app.program)) 'whole.exe'
        $text = Join-Path $SignDir 'no-place-for-one.txt'; Set-Content -LiteralPath $text -Value 'a text file has no place for a signature'
        Get-RefusalReason { Invoke-StampSigning -Files @($program, $text) -Certificate ([string] $Trusted.Thumbprint) -Rules $SignOn } | Should -Be 'signing-not-valid'
        Test-StampSigned -Path $program -Certificate ([string] $Trusted.Thumbprint) | Should -BeTrue -Because 'the program before it was signed'
        Test-StampSigned -Path $program -Certificate ([string] $Stranger.Thumbprint) | Should -BeFalse
    }
    It 'twin: a signed program that is changed afterwards is not signed any more' {
        $program = Copy-ToSign (Join-Path ([string] $Info.published) ([string] $Rules.app.program)) 'changed.exe'
        $null = Invoke-StampSigning -Files @($program) -Certificate ([string] $Trusted.Thumbprint) -Rules $SignOn
        Test-StampSigned -Path $program | Should -BeTrue
        $bytes = [System.IO.File]::ReadAllBytes($program); $bytes[1024] = $bytes[1024] -bxor 0xFF; [System.IO.File]::WriteAllBytes($program, $bytes)
        Test-StampSigned -Path $program | Should -BeFalse
    }
    It 'the second half: an MSI is signed by the same function, and Windows reads its signature as valid; twin: the MSI as it was made carries none' {
        Test-StampSigned -Path $V1.msi | Should -BeFalse
        $msi = Copy-ToSign $V1.msi 'n-signed.msi'
        Invoke-StampSigning -Files @($msi) -Certificate ([string] $Trusted.Thumbprint) -Rules $SignOn | Should -BeTrue
        Test-StampSigned -Path $msi | Should -BeTrue
        (Get-AuthenticodeSignature -LiteralPath $msi).SignerCertificate.Thumbprint | Should -Be $Trusted.Thumbprint
        @(Get-InstallerTableFaults -Msi $msi -Library $V1.library -MarkName $Mark -OfPlan $V1.plan) | Should -BeNullOrEmpty -Because 'signing changed no table'
    }
    It 'on, without a certificate, and with a thumbprint nobody holds: refused by name, and the file keeps its bytes' {
        $program = Copy-ToSign (Join-Path ([string] $Info.published) ([string] $Rules.app.program)) 'none.exe'
        $was = Get-FileSha256 -Path $program
        Get-RefusalReason { Invoke-StampSigning -Files @($program) -Rules $SignOn } | Should -Be 'signing-no-certificate'
        Get-RefusalReason { Invoke-StampSigning -Files @($program) -Certificate ('0' * 40) -Rules $SignOn } | Should -Be 'signing-no-certificate'
        Get-FileSha256 -Path $program | Should -Be $was
    }
}

Describe 'only an administrator installs Stamp, and only for the whole PC (small MSIs)' {
    BeforeAll {
        Wait-Mark -There $false
        $script:Folder = Join-Path ([string] $env:ProgramFiles) ([string] $Rules.installer.folder)
        # Windows' own words for it: 1925 "You do not have sufficient privileges to complete this installation for all users
        # of the machine", 1730 the same for an uninstall. https://learn.microsoft.com/windows/win32/msi/windows-installer-error-messages
        function Get-InstalledStamp { return @((New-Object -ComObject WindowsInstaller.Installer).RelatedProducts([string] $Rules.upgrade_code)) }
    }
    BeforeEach {
        # Each of these tests starts from nothing: with a copy still there Windows Installer only looks at that one again.
        foreach ($product in @(Get-InstalledStamp)) { $null = Invoke-Msi -Arguments "/x $product" }
        @(Get-InstalledStamp).Count | Should -Be 0 -Because 'no Stamp is installed before this test'
        Test-Path -LiteralPath $Folder | Should -BeFalse
    }
    It 'a Windows user who is no administrator: Windows Installer says why in words, and nothing is installed (twin: an administrator''s same command installs)' {
        @(& net.exe localgroup Administrators) -join "`n" | Should -Not -Match ([regex]::Escape([string] $Info.user)) -Because 'the user is no administrator'
        $run = Invoke-Msi -Arguments "/i `"$($V1.msi)`"" -AsUser
        Show-MsiLog $run -Print
        $run.exit | Should -Be 1603
        $run.log | Should -Match 'Error 1925\b' -Because (Show-MsiLog $run)
        Test-Path -LiteralPath $Folder | Should -BeFalse
        $run = Invoke-Msi -Arguments "/i `"$($V1.msi)`""
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        Compare-Installed -Folder $Folder -Of $V1 | Should -BeNullOrEmpty
    }
    It 'that user can''t remove or update the copy for the whole PC; it stays whole' {
        $run = Invoke-Msi -Arguments "/i `"$($V1.msi)`""
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        # An update removes the old version first, so it is refused as a removal too.
        foreach ($arguments in "/x $($V1.product_code)", "/i `"$($V2.msi)`"") {
            $run = Invoke-Msi -Arguments $arguments -AsUser
            Show-MsiLog $run -Print
            $run.exit | Should -Be 1603
            $run.log | Should -Match 'Error 1730\b' -Because (Show-MsiLog $run)
            Compare-Installed -Folder $Folder -Of $V1 | Should -BeNullOrEmpty
        }
    }
    It 'an install for one person, asked for on the command line (<extra>), is refused in our words' -ForEach @(
        @{ extra = 'ALLUSERS=2 MSIINSTALLPERUSER=1' }
        @{ extra = 'ALLUSERS=""' }
    ) {
        foreach ($asUser in $false, $true) {
            $run = Invoke-Msi -Arguments "/i `"$($V1.msi)`" $extra" -AsUser:$asUser
            $run.exit | Should -Be 1603 -Because (Show-MsiLog $run)
            $run.log | Should -Match ([regex]::Escape([string] $Rules.installer.words.whole_pc)) -Because (Show-MsiLog $run)
            Test-Path -LiteralPath $Folder | Should -BeFalse
        }
    }
    # 2 lets Windows Installer choose: it "always resets" the value to 1 (the whole PC) or to nothing (one person), by the
    # rights and by MSIINSTALLPERUSER, which is empty here. https://learn.microsoft.com/windows/win32/msi/allusers
    It 'ALLUSERS=2 alone, typed by an administrator, is an install for the whole PC and nothing else' {
        $run = Invoke-Msi -Arguments "/i `"$($V1.msi)`" ALLUSERS=2"
        Show-MsiLog $run -Print
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        $run.log | Should -Match 'Installation completed successfully' -Because 'it was an install, not another look at a copy that is there'
        Compare-Installed -Folder $Folder -Of $V1 | Should -BeNullOrEmpty
        $gone = Invoke-Msi -Arguments "/x $($V1.product_code)"
        $gone.exit | Should -Be 0 -Because (Show-MsiLog $gone)
        Test-Path -LiteralPath $Folder | Should -BeFalse
    }
}

Describe 'install, update and uninstall with small MSIs, for the whole PC' {
    BeforeAll { Wait-Mark -There $false }
    It 'version n installs: the folder is n''s plan both ways, in the right place, with a Start menu entry' {
        $run = Invoke-Msi -Arguments "/i `"$($V1.msi)`""
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        $script:Installed = $run.folder
        $Installed | Should -Be (Join-Path ([string] $env:ProgramFiles) ([string] $Rules.installer.folder))
        Compare-Installed -Folder $Installed -Of $V1 | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Get-StartMenuEntry) | Should -BeTrue -Because (Get-StartMenuEntry)
        $script:Person = New-PersonFiles -LocalAppData (Join-Path ([string] $Info.home) 'whole-pc-person') -Work (Join-Path ([string] $Info.home) 'person-pc')
        $script:PersonBefore = Get-PersonState -Folders $Person
    }
    It 'the same version again, from another build, is refused in words; nothing changes' {
        $run = Invoke-Msi -Arguments "/i `"$($V1Again.msi)`""
        $run.exit | Should -Be 1603 -Because (Show-MsiLog $run)
        $run.log | Should -Match ([regex]::Escape([string] $Rules.installer.words.same))
        Compare-Installed -Folder $Installed -Of $V1 | Should -BeNullOrEmpty
    }
    It 'twin: an update with Windows Installer''s own rule for file versions (REINSTALLMODE=omus) loses the library whose version went down' {
        $run = Invoke-Msi -Arguments "/i `"$($V2.msi)`" REINSTALLMODE=omus"
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        $different = Compare-Installed -Folder $Installed -Of $V2
        Write-Host "installer: with REINSTALLMODE=omus the updated folder differs from n+1's plan in: $($different -join '; ')"
        ($different -join "`n") | Should -Match 'lib/Versioned\.dll' -Because "without the setting the library is left out or stays the old one. $(Show-MsiLog $run)"
        $gone = Invoke-Msi -Arguments "/x $($V2.product_code)"
        $gone.exit | Should -Be 0 -Because (Show-MsiLog $gone)
        $back = Invoke-Msi -Arguments "/i `"$($V1.msi)`""
        $back.exit | Should -Be 0 -Because (Show-MsiLog $back)
        Compare-Installed -Folder $Installed -Of $V1 | Should -BeNullOrEmpty
    }
    It 'version n+1 replaces n: the INSTALLED folder is n+1''s plan both ways, with the library whose own version went down' {
        [version] $High.version | Should -BeGreaterThan ([version] $Low.version)
        $run = Invoke-Msi -Arguments "/i `"$($V2.msi)`""
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        Compare-Installed -Folder $Installed -Of $V2 | Should -BeNullOrEmpty -Because (Show-MsiLog $run)
        Test-Path -LiteralPath (Get-StartMenuEntry) | Should -BeTrue
    }
    It 'version n over n+1 is refused in words; n+1 stays whole' {
        $run = Invoke-Msi -Arguments "/i `"$($V1.msi)`""
        $run.exit | Should -Be 1603 -Because (Show-MsiLog $run)
        $run.log | Should -Match ([regex]::Escape([string] $Rules.installer.words.older))
        Compare-Installed -Folder $Installed -Of $V2 | Should -BeNullOrEmpty
    }
    It 'an update that fails half way (n+2, after its files are written) leaves version n+1 whole, and Windows Installer knows nothing of n+2' {
        $run = Invoke-Msi -Arguments "/i `"$($V3Fails.msi)`""
        Show-MsiLog $run -Print
        $run.exit | Should -Be 1603 -Because (Show-MsiLog $run)
        $run.log | Should -Match 'CustomActionSchedule\(Action=StampTestFails' -Because 'the step that fails was reached: the files of n+2 were written before it'
        $run.log | Should -Match 'Doing action: RemoveExistingProducts' -Because 'the old version was being removed inside the update that failed'
        Compare-Installed -Folder $Installed -Of $V2 | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Get-StartMenuEntry) | Should -BeTrue
        $after = Invoke-Msi -Arguments "/x $($V3Fails.product_code)"
        Show-MsiLog $after -Print
        if ($after.exit -ne 1605) { Show-MsiLogEnd $run; Show-MsiProducts }
        $after.exit | Should -Be 1605 -Because "1605 is Windows Installer's 'this product is not installed': n+2 was rolled back whole. $(Show-MsiLog $after)"
    }
    It 'uninstall removes the program and nothing of the person''s: settings and log, tools, the Azure sign-in''s folder, the values file and the state folder are byte for byte the same' {
        $run = Invoke-Msi -Arguments "/x $($V2.product_code)"
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        Test-Path -LiteralPath $Installed | Should -BeFalse -Because 'nothing of ours is left under Programs'
        Test-Path -LiteralPath (Get-StartMenuEntry) | Should -BeFalse
        Get-PersonState -Folders $Person | Should -BeExactly $PersonBefore
    }
}

Describe 'while Stamp runs, the installer refuses and changes nothing (small MSIs)' {
    BeforeAll {
        Wait-Mark -There $false
        function Assert-Refused {
            param($Run)
            $Run.exit | Should -Be 1603 -Because (Show-MsiLog $Run)
            $Run.log | Should -Match ([regex]::Escape([string] $Rules.installer.words.running)) -Because "the refusal is one named line in the log. $(Show-MsiLog $Run)"
        }
    }
    It 'the mark is held: a silent install is refused with 1603 and the named line, and nothing is installed (twin: with the mark gone the same command installs)' {
        $held = Enter-StampRunning
        try { $run = Invoke-Msi -Arguments "/i `"$($V1.msi)`"" } finally { $held.Dispose() }
        Assert-Refused $run
        Test-Path -LiteralPath (Join-Path ([string] $env:ProgramFiles) ([string] $Rules.installer.folder)) | Should -BeFalse -Because 'nothing was installed'
        Wait-Mark -There $false
        $run = Invoke-Msi -Arguments "/i `"$($V1.msi)`""
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        $script:Mine = $run.folder
        $Mine | Should -Be (Join-Path ([string] $env:ProgramFiles) ([string] $Rules.installer.folder))
        Compare-Installed -Folder $Mine -Of $V1 | Should -BeNullOrEmpty
    }
    It 'the mark is held: <what> is refused, and version n stays whole' -ForEach @(
        @{ what = 'an update'; arguments = '/i "{n+1}"' }
        @{ what = 'a repair (msiexec /f)'; arguments = '/f {n}' }
        @{ what = 'an uninstall'; arguments = '/x {n}' }
    ) {
        $held = Enter-StampRunning
        try { $run = Invoke-Msi -Arguments $arguments.Replace('{n+1}', $V2.msi).Replace('{n}', $V1.product_code) } finally { $held.Dispose() }
        Assert-Refused $run
        Compare-Installed -Folder $Mine -Of $V1 | Should -BeNullOrEmpty
    }
    It 'a mark that may not be opened counts as running' {
        Wait-Mark -There $false
        $security = [System.Security.AccessControl.MutexSecurity]::new()
        $security.SetAccessRuleProtection($true, $false)
        $security.AddAccessRule([System.Security.AccessControl.MutexAccessRule]::new([System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null), [System.Security.AccessControl.MutexRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow))
        $new = $false
        $shut = [System.Threading.MutexAcl]::Create($false, $Mark, [ref] $new, $security)
        try {
            $new | Should -BeTrue
            $found = $null
            { [System.Threading.MutexAcl]::TryOpenExisting($Mark, [System.Security.AccessControl.MutexRights]::Synchronize, [ref] $found) } | Should -Throw -Because 'this account may not open it: that is the case under test'
            $run = Invoke-Msi -Arguments "/x $($V1.product_code)"
        } finally { $shut.Dispose() }
        Assert-Refused $run
        Compare-Installed -Folder $Mine -Of $V1 | Should -BeNullOrEmpty
    }
    It 'the repair goes through when nothing runs, and leaves REINSTALLMODE as msiexec set it' {
        Wait-Mark -There $false
        Remove-Item -LiteralPath (Join-Path $Mine 'stamp' 'data' 'note.txt')
        $run = Invoke-Msi -Arguments "/f $($V1.product_code)"
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        Compare-Installed -Folder $Mine -Of $V1 | Should -BeNullOrEmpty
        $run.log | Should -Not -Match 'REINSTALLMODE = amus'
        $gone = Invoke-Msi -Arguments "/x $($V1.product_code)"
        $gone.exit | Should -Be 0 -Because (Show-MsiLog $gone)
        Test-Path -LiteralPath $Mine | Should -BeFalse
    }
    It 'version n with a check that always says "running": its own uninstall refuses, and n+1 still installs over it' {
        $run = Invoke-Msi -Arguments "/i `"$($V1Stuck.msi)`""
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        $folder = $run.folder
        $security = [System.Security.AccessControl.MutexSecurity]::new()
        $security.AddAccessRule([System.Security.AccessControl.MutexAccessRule]::new([System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::WorldSid, $null), [System.Security.AccessControl.MutexRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow))
        $new = $false
        $always = [System.Threading.MutexAcl]::Create($false, $TestMark, [ref] $new, $security)
        try {
            Test-Mark -Name $TestMark | Should -BeTrue
            Assert-Refused (Invoke-Msi -Arguments "/x $($V1Stuck.product_code)")
            Compare-Installed -Folder $folder -Of $V1Stuck | Should -BeNullOrEmpty
            $run = Invoke-Msi -Arguments "/i `"$($V2.msi)`""
            $run.exit | Should -Be 0 -Because "the old version's check does not run inside an update (UPGRADINGPRODUCTCODE). $(Show-MsiLog $run)"
            Compare-Installed -Folder $folder -Of $V2 | Should -BeNullOrEmpty
        } finally { $always.Dispose() }
        $script:Mine = $folder
    }
    It 'the first window of Stamp.exe is open and no server runs: refused. The window''s title says UNSIGNED' {
        Wait-Mark -There $false
        $data = Join-Path ([string] $Info.home) 'app-first'; $null = New-Item -ItemType Directory -Path $data -Force
        $app = Start-Program -File (Join-Path $Out ([string] $Rules.app.program)) -Environment @{ STAMP_APP_DATA = $data }
        try {
            Wait-Mark -There $true
            $until = [datetime]::UtcNow.AddSeconds(90); $title = ''
            while (-not $title -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 500; $app.Refresh(); $title = [string] $app.MainWindowTitle }
            $title | Should -BeExactly ([string] $Ui.shell.unsigned.title).Replace('{title}', [string] $Ui.title).Replace('{word}', [string] $Ui.shell.unsigned.word) -Because 'the folder has a build file that says signed: false'
            @(Get-ChildProcesses -Of $app.Id | Where-Object Name -eq ([string] $Rules.powershell.program)).Count | Should -Be 0 -Because 'with no values file known the app starts no server'
            Assert-Refused (Invoke-Msi -Arguments "/x $($V2.product_code)")
            Compare-Installed -Folder $Mine -Of $V2 | Should -BeNullOrEmpty
        } finally { $app.Kill($true); $null = $app.WaitForExit(30000) }
        Wait-Mark -There $false
    }
    It 'the mark is one, in two languages: made by Stamp.exe and opened by the scripts'' function, made by that function and opened by Stamp.exe, with the same rights on it' {
        function Get-MarkRights {
            $m = [System.Threading.MutexAcl]::OpenExisting($Mark, [System.Security.AccessControl.MutexRights]::ReadPermissions -bor [System.Security.AccessControl.MutexRights]::Synchronize)
            try { return [System.Threading.ThreadingAclExtensions]::GetAccessControl($m).GetSecurityDescriptorSddlForm([System.Security.AccessControl.AccessControlSections]::Access) } finally { $m.Dispose() }
        }
        Wait-Mark -There $false
        $data = Join-Path ([string] $Info.home) 'app-mark'; $null = New-Item -ItemType Directory -Path $data -Force
        $program = Join-Path $Out ([string] $Rules.app.program)
        # Made by Stamp.exe, opened by lib/Common.ps1 Enter-StampRunning.
        $app = Start-Program -File $program -Environment @{ STAMP_APP_DATA = $data }
        try {
            Wait-Mark -There $true
            $fromApp = Get-MarkRights
            $opened = Enter-StampRunning
            $opened | Should -Not -BeNullOrEmpty
            $app.Kill($true); $null = $app.WaitForExit(30000)
            Test-Mark | Should -BeTrue -Because 'the scripts'' function opened the mark the app made, and holds it alone now'
            $opened.Dispose()
        } finally { if (-not $app.HasExited) { $app.Kill($true); $null = $app.WaitForExit(30000) } }
        Wait-Mark -There $false
        # Made by Enter-StampRunning, opened by Stamp.exe.
        $made = Enter-StampRunning
        $app = $null
        try {
            $fromScript = Get-MarkRights
            $fromApp | Should -BeExactly $fromScript -Because 'whoever makes it has every right, everybody else SYNCHRONIZE, and nothing is inherited: the same in both languages'
            $fromScript | Should -Match '^D:P' -Because 'nothing inherited'
            $fromScript | Should -Match '\(A;;0x100000;;;WD\)' -Because 'everybody: SYNCHRONIZE and no more'
            Remove-Item -LiteralPath (Join-Path $data 'app.log') -ErrorAction SilentlyContinue
            $app = Start-Program -File $program -Environment @{ STAMP_APP_DATA = $data }
            $until = [datetime]::UtcNow.AddSeconds(120); $log = ''
            while ($log -notmatch 'window shown' -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 500; $log = if (Test-Path -LiteralPath (Join-Path $data 'app.log')) { Get-Content -LiteralPath (Join-Path $data 'app.log') -Raw } else { '' } }
            $log | Should -Match 'window shown' -Because "the app starts beside a mark somebody else made. Its log: $log"
            $made.Dispose(); $made = $null
            Test-Mark | Should -BeTrue -Because 'the app opened the mark the function made, and holds it alone now'
        } finally { if ($null -ne $made) { $made.Dispose() }; if ($null -ne $app -and -not $app.HasExited) { $app.Kill($true); $null = $app.WaitForExit(30000) } }
        Wait-Mark -There $false
    }
    It 'the mark''s name is taken by something that is no mutex: Stamp.exe says so and does not start, the scripts refuse by name, and the installer counts it as running' {
        Wait-Mark -There $false
        $data = Join-Path ([string] $Info.home) 'app-shut'; $null = New-Item -ItemType Directory -Path $data -Force
        $other = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::ManualReset, $Mark)
        $app = $null
        try {
            Get-RefusalReason { Enter-StampRunning } | Should -Be 'stamp-running-mark'
            $app = Start-Program -File (Join-Path $Out ([string] $Rules.app.program)) -Environment @{ STAMP_APP_DATA = $data }
            $until = [datetime]::UtcNow.AddSeconds(90); $log = ''
            while ($log -notmatch 'running mark refused' -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 500; $log = if (Test-Path -LiteralPath (Join-Path $data 'app.log')) { Get-Content -LiteralPath (Join-Path $data 'app.log') -Raw } else { '' } }
            $log | Should -Match 'running mark refused' -Because "the app's log: $log"
            Start-Sleep -Seconds 3
            (Get-Content -LiteralPath (Join-Path $data 'app.log') -Raw) | Should -Not -Match 'started|window shown' -Because 'the app does not start'
            @(Get-ChildProcesses -Of $app.Id | Where-Object Name -eq ([string] $Rules.powershell.program)).Count | Should -Be 0
            Assert-Refused (Invoke-Msi -Arguments "/x $($V2.product_code)")
        } finally { $other.Dispose(); if ($null -ne $app -and -not $app.HasExited) { $app.Kill($true); $null = $app.WaitForExit(30000) } }
        Wait-Mark -There $false
    }
    It 'the server has ended and the window is still there: refused' {
        $data = Join-Path ([string] $Info.home) 'app-ended'; $null = New-Item -ItemType Directory -Path $data -Force
        # A values file whose state_dir is no whole path: under -App the server refuses it by name and ends (the README's "Not there yet").
        $values = Join-Path $data 'values.json'
        [ordered]@{ profile = 'personal-research'; mode = 'CMMC'; state_storage_account = 'ststampexample'; tenant_id = '11111111-2222-3333-4444-555555555555'; subscription_id = '44444444-4444-4444-4444-444444444444'
            stamp_admin_group_id = '22222222-2222-2222-2222-222222222222'; operator_user_object_id = '77777777-7777-7777-7777-777777777777'; device_group_id = '33333333-3333-3333-3333-333333333333'; resource_group_name = 'rg-stamp-example'
            state_resource_group_name = 'rg-stamp-state-example'; location = 'eastus'; prior_records_dir = 'prior'; state_dir = 'state' } | ConvertTo-Json | Set-Content -LiteralPath $values -Encoding utf8
        @{ Values = $values } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $data 'settings.json')
        $app = Start-Program -File (Join-Path $Out ([string] $Rules.app.program)) -Environment @{ STAMP_APP_DATA = $data }
        try {
            $until = [datetime]::UtcNow.AddSeconds(180); $log = ''
            while ($log -notmatch 'server ended' -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 500; $log = if (Test-Path -LiteralPath (Join-Path $data 'app.log')) { Get-Content -LiteralPath (Join-Path $data 'app.log') -Raw } else { '' } }
            $log | Should -Match 'server ended' -Because "the app's log: $log"
            $until = [datetime]::UtcNow.AddSeconds(30)
            while (@(Get-ChildProcesses -Of $app.Id | Where-Object Name -eq ([string] $Rules.powershell.program)).Count -gt 0 -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 500 }
            @(Get-ChildProcesses -Of $app.Id | Where-Object Name -eq ([string] $Rules.powershell.program)).Count | Should -Be 0
            $app.HasExited | Should -BeFalse -Because 'the window stays'
            Test-Mark | Should -BeTrue -Because 'the app itself holds the mark'
            Assert-Refused (Invoke-Msi -Arguments "/x $($V2.product_code)")
        } finally { $app.Kill($true); $null = $app.WaitForExit(30000) }
        Wait-Mark -There $false
    }
    It 'the server was killed and its verb still runs: refused; the run then finishes' {
        $s = Start-Server -Environment @{ STAMP_FAKE_EVENT_DELAY_MS = '600' }
        $state = Wait-ServerState -Server $s -State 'sign_in_first', 'nothing_built', 'problem'
        if ([string] $state.state -ceq 'sign_in_first') {
            (Send-Server -Server $s -Method POST -Path '/api/run' -Body '{"action":"signin"}').Status | Should -BeIn 202, 409
        }
        (Wait-ServerState -Server $s -State 'nothing_built', 'problem').state | Should -Be 'nothing_built'
        $until = [datetime]::UtcNow.AddSeconds(120)
        do { $r = Send-Server -Server $s -Method POST -Path '/api/run' -Body '{"action":"plan"}'; if ($r.Status -ne 202) { Start-Sleep -Milliseconds 500 } } while ($r.Status -ne 202 -and [datetime]::UtcNow -lt $until)
        (Wait-ServerState -Server $s -State 'planned', 'problem').state | Should -Be 'planned'
        (Send-Server -Server $s -Method POST -Path '/api/run' -Body '{"action":"apply"}').Status | Should -Be 202
        (Wait-ServerState -Server $s -State 'confirm', 'problem').state | Should -Be 'confirm'
        (Send-Server -Server $s -Method POST -Path '/api/confirm' -Body '{}').Status | Should -Be 200
        $null = Wait-ServerState -Server $s -State 'building', 'problem'
        $verbs = @(Get-ChildProcesses -Of $s.Process.Id | Where-Object Name -eq ([string] $Rules.powershell.program))
        $verbs.Count | Should -BeGreaterThan 0 -Because 'the build is a process below the server'
        $verb = [System.Diagnostics.Process]::GetProcessById($verbs[0].Id)
        $s.Process.Kill()   # the server alone, not what it started
        $null = $s.Process.WaitForExit(30000)
        $run = Invoke-Msi -Arguments "/x $($V2.product_code)"
        $verb.HasExited | Should -BeFalse -Because 'the verb was still running when the installer answered; else this test saw nothing'
        Assert-Refused $run
        Compare-Installed -Folder $Mine -Of $V2 | Should -BeNullOrEmpty
        $verb.WaitForExit(900000) | Should -BeTrue -Because 'the run finishes by itself'
        Wait-Mark -There $false
    }
    It 'a verb in a terminal, by another Windows user: refused' {
        $world = Join-Path ([string] $Info.home) 'user' 'world'
        $make = Start-Program -File $FolderPwsh -Arguments @('-NoProfile', '-NonInteractive', '-File', (Join-Path $Stamp 'tests' 'pester' 'fakes' 'New-PracticeWorld.ps1'), '-Root', $world) -AsUser
        $said = $make.StandardOutput.ReadToEndAsync(); $make.StandardInput.Close(); $null = $make.WaitForExit(300000)
        $make.ExitCode | Should -Be 0
        $w = (@($said.Result.Trim() -split "`n" | Where-Object { $_.Trim().StartsWith('{') })[-1]) | ConvertFrom-Json -AsHashtable
        $fakes = Join-Path $Stamp 'tests' 'pester' 'fakes' 'Clients.ps1'
        $on = @{ STAMP_FAKE_CLIENTS = $fakes; STAMP_FAKE_STATE_DIR = [string] $w.fake_dir }
        $plan = Start-Program -File $FolderPwsh -Arguments @('-NoProfile', '-NonInteractive', '-File', (Join-Path $Stamp 'stamp.ps1'), 'plan', '-Values', [string] $w.values) -AsUser -Environment $on
        $planSaid = $plan.StandardOutput.ReadToEndAsync(); $plan.StandardInput.Close(); $null = $plan.WaitForExit(600000)
        $plan.ExitCode | Should -Be 0 -Because $planSaid.Result
        Wait-Mark -There $false
        # stamp.ps1 apply asks for a typed word and waits for it for as long as its input is open: a verb in a terminal
        # that a person has left at its question.
        $verb = Start-Program -File $FolderPwsh -Arguments @('-NoProfile', '-NonInteractive', '-File', (Join-Path $Stamp 'stamp.ps1'), 'apply', '-Values', [string] $w.values) -AsUser -Environment $on
        $out = $verb.StandardOutput.ReadToEndAsync(); $err = $verb.StandardError.ReadToEndAsync()
        try {
            Wait-Mark -There $true -Seconds 120
            $run = Invoke-Msi -Arguments "/x $($V2.product_code)"
            $verb.HasExited | Should -BeFalse -Because "the user's verb was still running when the installer answered; else this test saw nothing. It said: $(if ($out.IsCompleted) { $out.Result }) $(if ($err.IsCompleted) { $err.Result })"
            Assert-Refused $run
            $verb.StandardInput.Close()   # nobody answers: the verb refuses by itself and ends
            $verb.WaitForExit(120000) | Should -BeTrue
            $verb.ExitCode | Should -Be 2 -Because 'no word was typed, so nothing was built'
        } finally { if (-not $verb.HasExited) { $verb.Kill($true) }; $null = $verb.WaitForExit(30000) }
        Wait-Mark -There $false
        $gone = Invoke-Msi -Arguments "/x $($V2.product_code)"
        $gone.exit | Should -Be 0 -Because (Show-MsiLog $gone)
        Test-Path -LiteralPath $Mine | Should -BeFalse
    }
}

Describe 'the whole MSI, with the real folder, is installed by an administrator, used by somebody who is none, and removed' {
    BeforeAll { Wait-Mark -There $false }
    It 'it installs, and the INSTALLED folder is the plan: every file byte for byte, and nothing else' {
        $run = Invoke-Msi -Arguments "/i `"$([string] $Info.msi)`""
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        $script:Whole = $run.folder
        $Whole | Should -Be (Join-Path ([string] $env:ProgramFiles) ([string] $Rules.installer.folder))
        @(Compare-StampFolder -Folder $Whole -Plan $Plan -Zip ([string] $Info.zip) -Version ([string] $Info.version) -Commit ([string] $Info.commit)) | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Get-StartMenuEntry) | Should -BeTrue
        $script:WholeBefore = Get-StampFolderState -Folder $Whole
    }
    It 'Stamp starts from the installed copy for a Windows user who is no administrator, with the installed PowerShell; while it runs an administrator''s uninstall is refused; it ends, and the folder is as it was installed' {
        $s = Start-Server -From $Whole -AsUser
        try {
            (Get-Process -Id $s.Process.Id).Path | Should -Be (Join-Path $Whole ([string] $Rules.parts.powershell) ([string] $Rules.powershell.program))
            $state = Wait-ServerState -Server $s -State 'sign_in_first', 'nothing_built', 'problem'
            [string] $state.banner | Should -BeExactly ([string] $Ui.practice.banner)
            [string] $state.version | Should -Match ([regex]::Escape([string] $Info.version)) -Because 'the page names the build file''s version'
            $run = Invoke-Msi -Arguments "/x $([string] $Info.product_code)"
            $run.exit | Should -Be 1603 -Because (Show-MsiLog $run)
            $run.log | Should -Match ([regex]::Escape([string] $Rules.installer.words.running))
            $s.Process.HasExited | Should -BeFalse -Because 'Stamp is never ended by the installer'
        } finally { Stop-Server -Server $s }
        $s.Process.ExitCode | Should -Be 0
        Wait-Mark -There $false
        @(Compare-StampFolderState -Before $WholeBefore -Now (Get-StampFolderState -Folder $Whole)) | Should -BeNullOrEmpty -Because 'the program never writes into its own folder (R5b)'
    }
    It 'it is removed: nothing of ours is left under Programs or in the Start menu' {
        $run = Invoke-Msi -Arguments "/x $([string] $Info.product_code)"
        $run.exit | Should -Be 0 -Because (Show-MsiLog $run)
        Test-Path -LiteralPath $Whole | Should -BeFalse
        Test-Path -LiteralPath (Get-StartMenuEntry) | Should -BeFalse
    }
}
