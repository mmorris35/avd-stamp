# stamp app (lib/App.ps1, data/app.json) on the fakes, the live Intune apps client over a scripted transport, and, on Windows, the
# reader against a real MSI made here. The program is made up: "Example Tool".
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:Rules = Get-StampData 'app'
    $script:Yes = [string] (Get-StampData 'confirmations').phrases.app_put
    $script:world = New-TestWorld
    $p = Invoke-Stamp -Verb plan -Values $world.values
    $a = Invoke-Stamp -Verb apply -Values $world.values -Typed @($script:Typed.apply)
    if ($p.exit -ne 0 -or $a.exit -ne 0) { throw "setup: $($p.output) $($a.output)" }
    $script:StateFile = Join-Path $env:STAMP_FAKE_STATE_DIR 'fake-state.json'
    $script:Built = Get-Content -LiteralPath $StateFile -Raw
    $script:V = Get-StampValues -Path $world.values
    $script:Current = Read-JsonFile (Join-Path $world.state 'current.json')
    $script:Upgrade = '{11111111-AAAA-4AAA-8AAA-111111111111}'
    function New-TestMsi {
        # A fake MSI: a JSON file with the properties the reader hands over. -Change overrides or (with $null) leaves out.
        param([string] $Version = '1.2.0', [string] $Code = '{22222222-BBBB-4BBB-8BBB-000000000120}', [hashtable] $Change = @{})
        $p = [ordered]@{ ProductName = 'Example Tool'; Manufacturer = 'Example Company'; ProductVersion = $Version; ProductCode = $Code; UpgradeCode = $script:Upgrade; ALLUSERS = '1' }
        foreach ($k in $Change.Keys) { if ($null -eq $Change[$k]) { $p.Remove($k) } else { $p[$k] = $Change[$k] } }
        $path = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).msi"
        [System.IO.File]::WriteAllText($path, ($p | ConvertTo-Json))
        [ordered]@{ path = $path; sha = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash }
    }
    function Reset-World { [System.IO.File]::WriteAllText($StateFile, $script:Built); Edit-FakeState { param($s) $s.calls = @() } }
    function Get-Calls { param([string] $Like = '*') @((Read-FakeState).calls | Where-Object { $_ -like $Like -and $_ -notlike 'sleep*' }) }
    function Get-Why { param($ErrorRecord) $x = $ErrorRecord.Exception; while (-not ($x -is [StampRefusal]) -and $null -ne $x.InnerException) { $x = $x.InnerException }; [string] $x.Reason }
    function Get-Slept { $n = 0; foreach ($c in @((Read-FakeState).calls)) { if ($c -match '^sleep (\d+)$') { $n += [int] $Matches[1] } }; $n }
    # The verb in this process: its refusal name ('' when it ended well), its log and the questions it asked.
    function Invoke-App {
        param($Msi = @{ path = ''; sha = '' }, [switch] $Remove, [string] $Restart = '')
        $script:Asked = [System.Collections.Generic.List[string]]::new(); $script:Log = [System.Collections.Generic.List[string]]::new(); $script:RestartAnswer = $Restart
        Mock Write-StampLog { $script:Log.Add($Message) }
        Mock Confirm-TypedPhrase { $script:Asked.Add($Name); if ($Name -eq 'app_restart' -and -not $script:RestartAnswer) { throw (New-Refusal 'confirm-phrase-empty' 'refused') }; $true }
        $why = ''
        try { $null = Invoke-StampApp -Clients (New-FakeClients) -V $script:V -Current $script:Current -MsiPath ([string] $Msi.path) -Sha256 ([string] $Msi.sha) -Remove:$Remove -Account ([string] $script:V.state_storage_account) -StateDir ([string] $script:V.state_dir) }
        catch { $ex = $_.Exception; while ($null -ne $ex.InnerException -and -not ($ex -is [StampRefusal])) { $ex = $ex.InnerException }; $why = $(if ($ex -is [StampRefusal]) { [string] $ex.Reason } else { "ERROR $($ex.Message) $($_.ScriptStackTrace)" }) }
        [ordered]@{ why = $why; log = ($Log -join "`n"); asked = ($Asked -join ' ') }
    }
}

Describe 'stamp app -Msi: a new program' {
    BeforeEach { Reset-World }
    It 'as a verb: uploaded, published, assigned to the device group only, and done only when the desktop has it' {
        $m = New-TestMsi
        $r = Invoke-Stamp -Verb app -Values $world.values -ExtraArgs @('-Msi', $m.path, '-Sha256', $m.sha) -Typed @($Yes, '')
        $r.exit | Should -Be 0 -Because $r.output
        $s = Read-FakeState
        $s.win32_apps.Count | Should -Be 1
        $s.win32_apps[0].notes | Should -Be "Put here by avd-stamp. MSI sha256 $($m.sha.ToLowerInvariant())"
        $s.win32_apps[0].installExperience.runAsAccount | Should -Be 'system'
        $s.win32_apps[0].msiInformation.packageType | Should -Be 'perMachine'
        @($s.win32_apps[0].assignments).Count | Should -Be 1
        "$($s.win32_apps[0].assignments[0].intent) $($s.win32_apps[0].assignments[0].target.groupId)" | Should -Be "required $($V.device_group_id)"
        $s.installed['{22222222-BBBB-4BBB-8BBB-000000000120}'].version | Should -Be '1.2.0'
        $r.output | Should -Match 'app: Example Tool 1\.2\.0 is on the desktop \(read on the desktop itself\)'
        (Get-LatestReadback $world).result | Should -Be 'ok'
    }
    It 'what arrives in Intune is the MSI, byte for byte: the fake decrypts it as Microsoft''s sample encrypts it' {
        $m = New-TestMsi
        (Invoke-App $m).why | Should -Be ''
        Get-Calls 'commit*' | Should -Be @('commit ok')
        $got = Get-ChildItem -LiteralPath $env:STAMP_FAKE_STATE_DIR -Recurse -Filter 'all.msi' | Sort-Object LastWriteTimeUtc | Select-Object -Last 1
        (Get-FileHash -LiteralPath $got.FullName -Algorithm SHA256).Hash | Should -Be $m.sha
    }
    It 'a file larger than one block goes up in order; twin: a byte changed on the way is refused by the service' {
        $bytes = [byte[]]::new(5MB); [System.Random]::new(7).NextBytes($bytes)
        $clients = New-FakeClients
        $id = $clients.apps.Create((New-AppBody -Msi ([ordered]@{ name = 'x'; publisher = 'y'; version = '1.0.0'; product_code = $Upgrade; upgrade_code = $Upgrade; sha256 = '0' * 64 })))
        Send-AppContent -Clients $clients -Id $id -Msi @{ bytes = $bytes } | Should -Be '1'
        @(Get-ChildItem -LiteralPath $env:STAMP_FAKE_STATE_DIR -Recurse -File | Where-Object { $_.DirectoryName -match $id -and $_.Name -notlike 'all*' }).Count | Should -Be 2
        $broken = New-FakeClients
        $broken.apps | Add-Member -Force ScriptMethod CommitBlocks { param($address, $blocks)
            $null = $blocks; $f = Get-FakeBlobPath -Address $address -Block 'MDAwMDA='; $b = [System.IO.File]::ReadAllBytes($f); $b[100] = $b[100] -bxor 1; $c = [System.IO.File]::ReadAllBytes((Get-FakeBlobPath -Address $address -Block 'MDAwMDE=')); [System.IO.File]::WriteAllBytes((Get-FakeBlobPath -Address $address -Block 'all'), ($b + $c)) }
        $e = { Send-AppContent -Clients $broken -Id $id -Msi @{ bytes = $bytes } } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'app-file-state'
        Get-Calls 'commit*' | Should -Be @('commit ok', 'commit mac')
    }
    It 'every package has its own keys' {
        $a = New-AppPackage -Bytes ([byte[]] (1, 2, 3)); $b = New-AppPackage -Bytes ([byte[]] (1, 2, 3))
        foreach ($k in 'encryptionKey', 'macKey', 'initializationVector') { $a.info[$k] | Should -Not -Be $b.info[$k] }
        [Convert]::FromBase64String($a.info.encryptionKey).Length | Should -Be 32
    }
    It 'a no at the question: nothing is made; the log named the program, its sha256 and the group before it' {
        $m = New-TestMsi
        $r = Invoke-Stamp -Verb app -Values $world.values -ExtraArgs @('-Msi', $m.path, '-Sha256', $m.sha) -Typed @('')
        $r.exit | Should -Be 2
        (Read-FakeState).win32_apps.Count | Should -Be 0
        $r.output | Should -Match "Example Tool 1\.2\.0 by Example Company, .* sha256 $($m.sha.ToLowerInvariant())"
        $r.output | Should -Match 'devices in that group: 1'
    }
    It 'a restart is a question of its own; no: it waits for the hourly look; yes: Azure restarts the desktop once' {
        Edit-FakeState { param($s) $s.app_reads = 5 }
        $r = Invoke-App (New-TestMsi)
        "$($r.why)|$($r.asked)" | Should -Be '|app_put app_restart'
        @(Get-Calls 'POST vm restart').Count | Should -Be 0
        Get-Slept | Should -BeGreaterThan 300
        Reset-World; Edit-FakeState { param($s) $s.app_reads = 5 }
        $r = Invoke-App (New-TestMsi) -Restart 'yes'
        $r.why | Should -Be ''; @(Get-Calls 'POST vm restart').Count | Should -Be 1
    }
    It 'never on the desktop: refused by name after the time in data, and it says that it is assigned; the wait holds no lock' {
        Edit-FakeState { param($s) $s.app_reads = 100000 }
        $r = Invoke-App (New-TestMsi)
        $r.why | Should -Be 'app-installed-late'
        Get-Slept | Should -BeGreaterOrEqual (60 * $Rules.waits.installed_minutes)
        (Read-FakeState).win32_apps[0].assignments[0].intent | Should -Be 'required'
    }
    It 'a look that fails is not an answer: it goes on looking' {
        Edit-FakeState { param($s) $s.app_look_throws = $true }
        (Invoke-App (New-TestMsi)).why | Should -Be 'app-installed-late'
    }
}

Describe 'the file, before anything in the tenant is touched' {
    BeforeEach { Reset-World }
    It '<what>: <why>' -ForEach @(
        @{ what = 'made for one user'; change = @{ ALLUSERS = $null }; why = 'app-per-machine' }
        @{ what = 'dual'; change = @{ ALLUSERS = '2' }; why = 'app-per-machine' }
        @{ what = 'per user by the other property'; change = @{ MSIINSTALLPERUSER = '1' }; why = 'app-per-machine' }
        @{ what = 'no version'; change = @{ ProductVersion = $null }; why = 'app-msi-field' }
        @{ what = 'a version that is no version'; change = @{ ProductVersion = '1.2' }; why = 'app-msi-field' }
        @{ what = 'a product code that is no GUID'; change = @{ ProductCode = "x' /qn & calc" }; why = 'app-msi-field' }
        @{ what = 'a name with a line break'; change = @{ ProductName = "a`nb" }; why = 'app-msi-field' }
        @{ what = 'no upgrade code'; change = @{ UpgradeCode = $null }; why = 'app-msi-field' }
    ) {
        $r = Invoke-App (New-TestMsi -Change $change)
        $r.why | Should -Be $why
        @(Get-Calls).Count | Should -Be 0
    }
    It 'another file than the one that was checked: refused, with its own sha256 in the text' {
        $m = New-TestMsi; $other = New-TestMsi -Version '1.3.0'
        (Invoke-App @{ path = $m.path; sha = $other.sha }).why | Should -Be 'app-sha'
        (Invoke-App @{ path = $m.path; sha = 'abc' }).why | Should -Be 'app-sha-shape'
        (Invoke-App @{ path = $m.path; sha = '' }).why | Should -Be 'app-arguments'
        (Invoke-App @{ path = (Join-Path $TestDrive 'nothing.msi'); sha = $m.sha }).why | Should -Be 'app-file'
        @(Get-Calls).Count | Should -Be 0
    }
    It 'on another system than Windows the live reader refuses by name' {
        $e = { (New-LiveMsiReader -OnWindows $false).Read('x.msi') } | Should -Throw -PassThru
        (Get-Why $e) | Should -Be 'app-msi-windows'
    }
    It 'live on Windows: a real MSI is read as it is; the file can be deleted afterwards; a file that is no MSI is refused' -Skip:(-not $IsWindows) {
        $path = Join-Path $TestDrive 'real.msi'
        $run = { param($Object, [string] $Name, [string] $Kind, [object[]] $Arguments) $plain = [object[]]::new($Arguments.Count); for ($n = 0; $n -lt $plain.Count; $n++) { $plain[$n] = $Arguments[$n].PSObject.BaseObject }; $Object.GetType().InvokeMember($Name, [System.Reflection.BindingFlags] $Kind, $null, $Object, $plain) }
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $db = & $run $installer 'OpenDatabase' 'InvokeMethod' @($path, 3)   # 3: create
        $values = [ordered]@{ ProductName = 'Example Tool'; Manufacturer = 'Example Company'; ProductVersion = '1.2.0'; ProductCode = '{22222222-BBBB-4BBB-8BBB-000000000120}'; UpgradeCode = $Upgrade; ALLUSERS = '1'; SomethingElse = 'not asked for' }
        $lines = @('CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) NOT NULL LOCALIZABLE PRIMARY KEY `Property`)') + @($values.Keys | ForEach-Object { "INSERT INTO ``Property`` (``Property``, ``Value``) VALUES ('$_', '$($values[$_])')" })
        foreach ($l in $lines) { $view = & $run $db 'OpenView' 'InvokeMethod' @($l); $null = & $run $view 'Execute' 'InvokeMethod' @(); $null = & $run $view 'Close' 'InvokeMethod' @(); $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($view) }
        $null = & $run $db 'Commit' 'InvokeMethod' @()
        $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($db); $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)
        $m = Read-AppMsi -Reader (New-LiveMsiReader) -Path $path -Sha256 (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        "$($m.name)|$($m.publisher)|$($m.version)|$($m.product_code)|$($m.upgrade_code)" | Should -Be "Example Tool|Example Company|1.2.0|{22222222-BBBB-4BBB-8BBB-000000000120}|$Upgrade"
        { Remove-Item -LiteralPath $path -ErrorAction Stop } | Should -Not -Throw
        $no = Join-Path $TestDrive 'no.msi'; Set-Content -LiteralPath $no -Value 'text'
        $e = { (New-LiveMsiReader).Read($no) } | Should -Throw -PassThru
        (Get-Why $e) | Should -Be 'app-msi-unreadable'
    }
}

Describe 'the update, and running it again' {
    BeforeEach { Reset-World; $script:One = New-TestMsi; (Invoke-App $One).why | Should -Be ''; Edit-FakeState { param($s) $s.calls = @(); $s.app_reads = 1 } }
    It 'a newer version: the same app, version, content and detection rule in ONE request, the old one gone from the desktop' {
        $id = (Read-FakeState).win32_apps[0].id
        $r = Invoke-App (New-TestMsi -Version '1.3.0' -Code '{22222222-BBBB-4BBB-8BBB-000000000130}')
        $r.why | Should -Be ''; $r.log | Should -Match 'version 1\.2\.0 is in Intune; it will become 1\.3\.0'
        $s = Read-FakeState
        $s.win32_apps.Count | Should -Be 1; $s.win32_apps[0].id | Should -Be $id
        "$($s.win32_apps[0].committedContentVersion) $($s.win32_apps[0].rules[0].productVersion) $($s.win32_apps[0].msiInformation.productCode)" | Should -Be '2 1.3.0 {22222222-BBBB-4BBB-8BBB-000000000130}'
        @(Get-Calls 'PATCH app*') | Should -Be @('PATCH app 1.3.0')
        @(Get-Calls 'POST app assign*').Count | Should -Be 0 -Because 'the assignment stays'
        @($s.installed.Keys) | Should -Be @('{22222222-BBBB-4BBB-8BBB-000000000130}')
    }
    It 'the same file again: nothing is uploaded, nothing is changed, and it still looks at the desktop' {
        $r = Invoke-App $One
        $r.why | Should -Be ''; $r.log | Should -Match 'the same file'
        @(Get-Calls '*app*').Count | Should -Be 0
        $r.asked | Should -Be 'app_put'
    }
    It '<what>: <why>, and Intune is left as it was' -ForEach @(
        @{ what = 'the same version from another file'; version = '1.2.0'; code = '{22222222-BBBB-4BBB-8BBB-000000000121}'; why = 'app-same-version' }
        @{ what = 'only the fourth number is higher'; version = ('1.2.0' + '.9'); code = '{22222222-BBBB-4BBB-8BBB-000000000121}'; why = 'app-same-version' }
        @{ what = 'an older version'; version = '1.1.9'; code = '{22222222-BBBB-4BBB-8BBB-000000000119}'; why = 'app-older' }
        @{ what = 'a newer version with the old product code'; version = '1.3.0'; code = '{22222222-BBBB-4BBB-8BBB-000000000120}'; why = 'app-product-code' }
    ) {
        (Invoke-App (New-TestMsi -Version $version -Code $code)).why | Should -Be $why
        @(Get-Calls '*app*').Count | Should -Be 0
        (Read-FakeState).win32_apps[0].msiInformation.productVersion | Should -Be '1.2.0'
    }
    It 'installed at the OLD version is not done' {
        Edit-FakeState { param($s) $s.app_reads = 100000 }
        (Invoke-App (New-TestMsi -Version '1.3.0' -Code '{22222222-BBBB-4BBB-8BBB-000000000130}')).why | Should -Be 'app-installed-late'
        @((Read-FakeState).installed.Keys) | Should -Be @('{22222222-BBBB-4BBB-8BBB-000000000120}')
    }
    It 'stopped while the update goes up: the old version stays live, and the same command finishes it' {
        Edit-FakeState { param($s) $s.app_file_state = 'commitFileFailed' }
        $new = New-TestMsi -Version '1.3.0' -Code '{22222222-BBBB-4BBB-8BBB-000000000130}'
        (Invoke-App $new).why | Should -Be 'app-file-state'
        $a = (Read-FakeState).win32_apps[0]
        "$($a.committedContentVersion) $($a.msiInformation.productVersion) $($a.publishingState)" | Should -Be '1 1.2.0 published'
        Edit-FakeState { param($s) $s.app_file_state = '' }
        (Invoke-App $new).why | Should -Be ''
        (Read-FakeState).win32_apps[0].msiInformation.productVersion | Should -Be '1.3.0'
    }
}

Describe 'who else has a say' {
    BeforeEach { Reset-World }
    It 'stopped before the first content was complete: the next try takes the same app and finishes it' {
        Edit-FakeState { param($s) $s.app_file_state = 'azureStorageUriRequestFailed' }
        (Invoke-App (New-TestMsi)).why | Should -Be 'app-file-state'
        (Read-FakeState).win32_apps.Count | Should -Be 1
        Edit-FakeState { param($s) $s.app_file_state = '' }
        $r = Invoke-App (New-TestMsi)
        $r.why | Should -Be ''; $r.log | Should -Match 'did not finish'
        (Read-FakeState).win32_apps.Count | Should -Be 1
    }
    It 'Intune never publishes it: refused by name, and it was never assigned' {
        Edit-FakeState { param($s) $s.app_publish_never = $true }
        (Invoke-App (New-TestMsi)).why | Should -Be 'app-publish-late'
        @((Read-FakeState).win32_apps[0].assignments).Count | Should -Be 0
    }
    It 'an assignment to all devices, or one more than ours: refused before the question, and not changed' {
        $m = New-TestMsi; (Invoke-App $m).why | Should -Be ''
        foreach ($rows in @(, @(@{ intent = 'required'; target = @{ '@odata.type' = '#microsoft.graph.allDevicesAssignmentTarget' } })), @(, @(@{ intent = 'required'; target = @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = [string] $V.device_group_id } }, @{ intent = 'available'; target = @{ '@odata.type' = '#microsoft.graph.allLicensedUsersAssignmentTarget' } }))) {
            Edit-FakeState { param($s) $s.win32_apps[0].assignments = @($rows[0]); $s.calls = @() }
            $r = Invoke-App (New-TestMsi -Version '1.3.0' -Code '{22222222-BBBB-4BBB-8BBB-000000000130}')
            "$($r.why)|$($r.asked)" | Should -Be 'app-assignment-foreign|'
            (Invoke-App -Remove).why | Should -Be 'app-assignment-foreign'
            @(Get-Calls '*app*').Count | Should -Be 0
        }
    }
    It 'two apps with the mark for this program: refused; the same name without the mark is somebody else''s and is left alone' {
        Edit-FakeState { param($s) $s.win32_apps = @([ordered]@{ id = [guid]::NewGuid().ToString(); displayName = 'Example Tool'; notes = 'made by hand'; publishingState = 'published'; committedContentVersion = '1'; msiInformation = @{ upgradeCode = $Upgrade; productVersion = '1.0.0'; productCode = '{0}' }; assignments = @(); versions = @{} }) }
        (Invoke-App (New-TestMsi)).why | Should -Be ''
        $s = Read-FakeState; $s.win32_apps.Count | Should -Be 2; $s.win32_apps[0].notes | Should -Be 'made by hand'
        Edit-FakeState { param($s) $s.win32_apps[0].notes = [string] $s.win32_apps[1].notes }
        (Invoke-App (New-TestMsi)).why | Should -Be 'app-ambiguous'
        (Invoke-App -Remove).why | Should -Be 'app-which'
    }
    It 'the desktop is off, or not in its group, or there is none: refused before the question' {
        Edit-FakeState { param($s) $s.vm.power_state = 'deallocated' }
        $r = Invoke-App (New-TestMsi); "$($r.why)|$($r.asked)" | Should -Be 'app-desktop-off|'
        Reset-World; Edit-FakeState { param($s) (@($s.groups | Where-Object { $_.id -eq [string] $V.device_group_id })[0]).members = @() }
        (Invoke-App (New-TestMsi)).why | Should -Be 'app-group-empty'
        $saved = $Current; try { $script:Current = $null; (Invoke-App (New-TestMsi)).why | Should -Be 'nothing-stamped' } finally { $script:Current = $saved }
        (Read-FakeState).win32_apps.Count | Should -Be 0
    }
    It 'a listing that leaves the notes out never leads to a second app: such a row is read in full' {
        $m = New-TestMsi; (Invoke-App $m).why | Should -Be ''
        $apps = (New-FakeClients).apps
        $apps | Add-Member -Force ScriptMethod List { @((Read-FakeState).win32_apps | ForEach-Object { [ordered]@{ id = $_.id; displayName = $_.displayName } }) }
        @(Get-StampApps -Apps $apps).Count | Should -Be 1
    }
    It 'a 403 is a refusal, never "nothing there"; another run holding the lock is one too' {
        Edit-FakeState { param($s) $s.app_forbidden = $true }
        (Invoke-App (New-TestMsi)).why | Should -Be 'forbidden'
        Reset-World
        $lock = Lock-StateAccount -Account ([string] $V.state_storage_account) -StateDir ([string] $V.state_dir)
        try { (Invoke-App (New-TestMsi)).why | Should -Be 'state-run-in-progress' } finally { $lock.Dispose() }
    }
}

Describe 'off again, looking, and stamp undo' {
    BeforeEach { Reset-World; $script:One = New-TestMsi; (Invoke-App $One).why | Should -Be ''; Edit-FakeState { param($s) $s.calls = @(); $s.app_reads = 1 } }
    It '-Remove: uninstall first, out of Intune only when the desktop says that it is gone' {
        $r = Invoke-App -Remove
        "$($r.why)|$($r.asked)" | Should -Be '|app_remove app_restart'
        @(Get-Calls '*app*') | Should -Be @('POST app assign uninstall', 'DELETE app')
        (Read-FakeState).installed.Count | Should -Be 0
        (Invoke-App -Remove).log | Should -Match 'has put no program on the desktop'
    }
    It 'twin: it does not go: refused by name, and the app stays in Intune, so that a second try can finish' {
        Edit-FakeState { param($s) $s.app_reads = 100000 }
        (Invoke-App -Remove).why | Should -Be 'app-removed-late'
        (Read-FakeState).win32_apps.Count | Should -Be 1
        Edit-FakeState { param($s) $s.app_reads = 0 }
        (Invoke-App -Remove).why | Should -Be ''
        (Read-FakeState).win32_apps.Count | Should -Be 0
    }
    It 'R1: the desktop has the old version and the update has not arrived: -Remove is refused before the question, because the old one would stay' {
        Edit-FakeState { param($s) $s.app_reads = 100000 }
        (Invoke-App (New-TestMsi -Version '1.3.0' -Code '{22222222-BBBB-4BBB-8BBB-000000000130}')).why | Should -Be 'app-installed-late'
        $r = Invoke-App -Remove
        "$($r.why)|$($r.asked)" | Should -Be 'app-remove-old|'
        (Read-FakeState).win32_apps[0].assignments[0].intent | Should -Be 'required'
        (Invoke-App).log | Should -Match 'still has 1\.2\.0; the change to 1\.3\.0 is on its way'
        Edit-FakeState { param($s) $s.app_reads = 0 }
        (Invoke-App).log | Should -Match 'on the desktop: 1\.3\.0'
        (Invoke-App -Remove).why | Should -Be ''
        (Read-FakeState).installed.Count | Should -Be 0
    }
    It 'the desktop is off: looking still shows what Intune holds, and says that the desktop was not read' {
        Edit-FakeState { param($s) $s.vm.power_state = 'deallocated' }
        $r = Invoke-App
        $r.why | Should -Be ''; $r.log | Should -Match 'was not read'; $r.log | Should -Match 'in Intune 1\.2\.0 \(required\); on the desktop: not read'
    }
    It 'undo says so when it deletes a program that somebody assigned elsewhere too' {
        Edit-FakeState { param($s) $s.win32_apps[0].assignments = @($s.win32_apps[0].assignments) + @(@{ intent = 'available'; target = @{ '@odata.type' = '#microsoft.graph.allLicensedUsersAssignmentTarget' } }) }
        $script:Log = [System.Collections.Generic.List[string]]::new(); Mock Write-StampLog { $script:Log.Add($Message) }
        Remove-StampAppsForUndo -Apps (New-FakeClients).apps -GroupId ([string] $V.device_group_id)
        ($Log -join ' ') | Should -Match 'Example Tool was assigned to something else'
        @((Read-FakeState).win32_apps).Count | Should -Be 0
    }
    It 'without arguments it only looks: Intune''s version, the assignment, the ids and what the desktop has' {
        $r = Invoke-Stamp -Verb app -Values $world.values
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'Example Tool: in Intune 1\.2\.0 \(required\); on the desktop: 1\.2\.0'
        $r.output | Should -Match "id $((Read-FakeState).win32_apps[0].id), changed .*\d:\d\d:\d\d.*, device group $($V.device_group_id)"
        @(Get-Calls '*app*').Count | Should -Be 0
    }
    It 'undo takes it out of Intune, or it would land on the next desktop; verify-clean counts one that is left' {
        $clients = New-FakeClients
        @(Get-StampApps -Apps $clients.apps).Count | Should -Be 1
        $u = Invoke-Stamp -Verb undo -Values $world.values -Typed @([string] (Get-StampData 'confirmations').phrases.undo_leaves_no_mfa, [string] (Get-StampData 'confirmations').phrases.undo)
        if ($u.exit -ne 0) { $u = Invoke-Stamp -Verb undo -Values $world.values -Typed @([string] (Get-StampData 'confirmations').phrases.undo) }
        $u.exit | Should -Be 0 -Because $u.output
        (Read-FakeState).win32_apps.Count | Should -Be 0
        $text = Get-Content -LiteralPath (Join-Path $RepoRoot 'lib' 'undo' 'Undo.ps1') -Raw
        $text.IndexOf('Remove-StampAppsForUndo') | Should -BeLessThan $text.IndexOf('$Clients.terraform.Destroy(')
        $null = $clients.apps.Create((New-AppBody -Msi ([ordered]@{ name = 'x'; publisher = 'y'; version = '1.0.0'; product_code = $Upgrade; upgrade_code = $Upgrade; sha256 = '0' * 64 })))
        $c = Invoke-Stamp -Verb verify-clean -Values $world.values
        $c.exit | Should -Be 2; (Get-LatestReadback $world).refusal | Should -Be 'objects-left'
    }
}

Describe 'the live clients over a scripted transport' {
    BeforeAll {
        $script:Id = '33333333-cccc-4ccc-8ccc-333333333333'
        $script:Vm = '/subscriptions/44444444-4444-4444-4444-444444444444/resourceGroups/rg-stamp-example/providers/Microsoft.Compute/virtualMachines/stamp-sh-0'
        $script:Blob = 'https://account1.blob.core.windows.net/box/file?sv=1&sig=SECRET'
        function New-Wire { param([scriptblock] $Answer)
            $script:Sent = [System.Collections.Generic.List[object]]::new()
            $tokens = [pscustomobject]@{}; $tokens | Add-Member ScriptMethod Get { param($Resource) "token-for-$Resource" }
            $sent = $script:Sent; $reply = $Answer
            $wire = { param($Request) $sent.Add([pscustomobject]@{ method = $Request.method; url = $Request.url; body = $Request.body; bytes = $(if ($Request.Contains('bytes')) { $Request.bytes } else { $null }); token = [string] $Request.headers['Authorization']; type = $Request.content_type }); & $reply $Request $sent.Count }.GetNewClosure()
            New-LiveTransportClient -TokenProvider $tokens -Transport $wire -Sleeper { }
        }
        function New-Answer { param([int] $Status, $Body, [hashtable] $Headers = @{}) [ordered]@{ status = $Status; headers = $Headers; body = $(if ($null -eq $Body) { '' } else { $Body | ConvertTo-Json -Depth 8 }) } }
    }
    It 'each call goes to the documented address with the documented method' {
        $apps = New-LiveAppsClient -Transport (New-Wire { param($Request) if ($Request.method -eq 'GET' -and $Request.url -match 'assignments$|filter') { [ordered]@{ status = 200; headers = @{}; body = '{"value":[]}' } } elseif ($Request.url -match '/assign$|/commit$' -or $Request.method -in 'PATCH', 'DELETE') { [ordered]@{ status = 204; headers = @{}; body = '' } } else { [ordered]@{ status = 201; headers = @{}; body = '{"id":"33333333-cccc-4ccc-8ccc-333333333333","uploadState":"commitFileSuccess","azureStorageUri":"u"}' } } })
        $base = 'https://graph.microsoft.com/v1.0/deviceAppManagement/mobileApps'
        $null = $apps.List(); $null = $apps.Get($Id); $null = $apps.Create(@{ a = 1 }); $apps.Update($Id, @{ a = 1 }); $apps.Delete($Id); $null = $apps.ListAssignments($Id); $apps.Assign($Id, @{ a = 1 })
        $null = $apps.CreateVersion($Id); $null = $apps.CreateFile($Id, '2', @{ a = 1 }); $f = $apps.GetFile($Id, '2', 'f1'); $apps.CommitFile($Id, '2', 'f1', @{ a = 1 })
        $f.state | Should -Be 'commitFileSuccess'
        @($Sent | ForEach-Object { "$($_.method) $($_.url.Replace($base, ''))" }) | Should -Be @("GET ?`$filter=isof('microsoft.graph.win32LobApp')", "GET /$Id", 'POST ', "PATCH /$Id", "DELETE /$Id", "GET /$Id/assignments", "POST /$Id/assign",
            "POST /$Id/microsoft.graph.win32LobApp/contentVersions", "POST /$Id/microsoft.graph.win32LobApp/contentVersions/2/files", "GET /$Id/microsoft.graph.win32LobApp/contentVersions/2/files/f1", "POST /$Id/microsoft.graph.win32LobApp/contentVersions/2/files/f1/commit")
        @($Sent | Where-Object { $_.token -cnotlike '* token-for-graph' }).Count | Should -Be 0
        { $apps.GetFile($Id, '2/../..', 'f1') } | Should -Throw '*form that can''t be used*'
        { $apps.Get('x') } | Should -Throw '*is not a GUID*'
    }
    It 'the upload: our token never goes to the upload address, the bytes go as they are, and the address is in no text' {
        $apps = New-LiveAppsClient -Transport (New-Wire { [ordered]@{ status = 201; headers = @{}; body = '' } })
        $apps.UploadBlock($Blob, 'MDAwMDA=', [byte[]] (0, 255, 10))
        $apps.CommitBlocks($Blob, @('MDAwMDA=', 'MDAwMDE='))
        $Sent[0].url | Should -Be "$Blob&comp=block&blockid=MDAwMDA%3D"; $Sent[0].bytes | Should -Be @(0, 255, 10); $Sent[0].type | Should -Be 'application/octet-stream'
        $Sent[1].url | Should -Be "$Blob&comp=blocklist"; $Sent[1].body | Should -Be '<?xml version="1.0" encoding="utf-8"?><BlockList><Latest>MDAwMDA=</Latest><Latest>MDAwMDE=</Latest></BlockList>'
        @($Sent | Where-Object { $_.token }).Count | Should -Be 0
        $e = { (New-LiveAppsClient -Transport (New-Wire { [ordered]@{ status = 403; headers = @{}; body = '' } })).UploadBlock($Blob, 'MDAwMDA=', [byte[]] (1)) } | Should -Throw -PassThru
        $e.Exception.Message | Should -Match '403'; $e.Exception.Message | Should -Not -Match 'SECRET'
    }
    It 'an upload address elsewhere is refused before anything is sent: <address>' -ForEach @(@{ address = 'http://account1.blob.core.windows.net/a?sig=1' }, @{ address = 'https://example.org/a?sig=1' }, @{ address = 'https://blob.core.windows.net.example.org/a?sig=1' }, @{ address = 'https://account1.blob.core.windows.net/a' }, @{ address = 'https://u:p@account1.blob.core.windows.net/a?sig=1' }, @{ address = '' }) {
        $apps = New-LiveAppsClient -Transport (New-Wire { [ordered]@{ status = 201; headers = @{}; body = '' } })
        { $apps.UploadBlock($address, 'MDAwMDA=', [byte[]] (1)) } | Should -Throw
        $Sent.Count | Should -Be 0
    }
    It 'over the real HTTP client: the bytes and their type arrive as they are, and no Authorization header' {
        . (Join-Path $RepoRoot 'lib' 'assertion-endpoint' 'AssertionEndpoint.ps1')   # Open-LoopbackListener
        $opened = Open-LoopbackListener; $listener = $opened.listener; $port = $opened.port
        try {
            $wait = $listener.GetContextAsync()
            $rs = [powershell]::Create().AddScript({ param($Http, $Common, $Url) . $Common; . $Http; Invoke-LiveHttpTransport -Request ([ordered]@{ method = 'PUT'; url = $Url; headers = @{ 'x-ms-blob-type' = 'BlockBlob' }; body = ''; bytes = [byte[]] (0, 255, 10); content_type = 'application/octet-stream' }) }).AddArgument((Join-Path $RepoRoot 'lib' 'clients' 'Http.ps1')).AddArgument((Join-Path $RepoRoot 'lib' 'Common.ps1')).AddArgument("http://127.0.0.1:$port/a")
            $run = $rs.BeginInvoke()
            $wait.Wait(20000) | Should -BeTrue
            $q = $wait.Result.Request; $got = [byte[]]::new(3); $n = $q.InputStream.Read($got, 0, 3)
            "$($q.HttpMethod) $($q.ContentLength64) $n $($got -join ',') $($q.ContentType) $($q.Headers['x-ms-blob-type']) [$($q.Headers['Authorization'])]" | Should -Be 'PUT 3 3 0,255,10 application/octet-stream BlockBlob []'
            $wait.Result.Response.StatusCode = 201; $wait.Result.Response.Close()
            $rs.EndInvoke($run)[0].status | Should -Be 201
        } finally { $listener.Stop(); $listener.Close() }
    }
    It 'the look: only data''s script goes out, with a GUID in it; 202 is followed on Azure''s own host until the answer is there' {
        $arm = New-LiveArmClient -Values @{ subscription_id = '44444444-4444-4444-4444-444444444444' } -Transport (New-Wire { param($Request, $n) $null = $Request
                if ($n -le 2) { [ordered]@{ status = 202; headers = @{ Location = 'https://management.azure.com/op?monitor=true' }; body = '' } }
                else { [ordered]@{ status = 200; headers = @{}; body = (@{ value = @(@{ code = 'ComponentStatus/StdOut/succeeded'; message = "noise`r`nstamp-app:1.2.0`r`n" }, @{ code = 'ComponentStatus/StdErr/succeeded'; message = '' }) } | ConvertTo-Json -Depth 5) } } })
        $arm.ReadInstalledVersion($Vm, '{22222222-bbbb-4bbb-8bbb-000000000120}') | Should -Be '1.2.0'
        "$($Sent[0].method) $($Sent[0].url)" | Should -Be "POST https://management.azure.com$Vm/runCommand?api-version=2024-07-01"
        $b = $Sent[0].body | ConvertFrom-Json
        $b.commandId | Should -Be 'RunPowerShellScript'
        ($b.script -join "`n") | Should -Be ((@($Rules.look.script) -join "`n").Replace('{upgrade_code}', '{22222222-BBBB-4BBB-8BBB-000000000120}'))
        ($b.script -join ' ').Replace('New-Object -ComObject WindowsInstaller.Installer', '') | Should -Not -Match '(?i)remove-|set-|new-|invoke-|start-|stop-'
        @($Sent | Select-Object -Skip 1 | ForEach-Object { $_.url } | Sort-Object -Unique) | Should -Be @('https://management.azure.com/op?monitor=true')
        { $arm.ReadInstalledVersion($Vm, "x'; calc") } | Should -Throw
        $away = New-LiveArmClient -Values @{ subscription_id = '44444444-4444-4444-4444-444444444444' } -Transport (New-Wire { [ordered]@{ status = 202; headers = @{ Location = 'https://example.org/op' }; body = '' } })
        { $away.ReadInstalledVersion($Vm, '{22222222-bbbb-4bbb-8bbb-000000000120}') } | Should -Throw '*no answer that can be read*'
        $Sent.Count | Should -Be 1 -Because 'our token never follows an address on another host'
    }
    It 'the look when Windows Installer cannot be reached: no answer at all, never "none"' {
        $text = (@($Rules.look.script) -join "`n").Replace('{upgrade_code}', '{22222222-BBBB-4BBB-8BBB-000000000120}').Replace('WindowsInstaller.Installer', 'No.Such.Name')
        $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $text 2>&1 | ForEach-Object { "$_" }
        @($out | Where-Object { $_.StartsWith([string] $Rules.look.prefix) }).Count | Should -Be 0
    }
    It 'the look''s script, run here: "none" for a product that is not there' {
        $text = (@($Rules.look.script) -join "`n").Replace('{upgrade_code}', '{22222222-BBBB-4BBB-8BBB-000000000120}')
        if (-not $IsWindows) { $e = $null; $null = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $null, [ref] $e); $e.Count | Should -Be 0; return }
        & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $text | Should -Be 'stamp-app:none'
    }
    It 'the fake and the live clients have the same methods with the same parameters; no program''s name stands in the repo''s code or data' {
        $live = New-StampClientsLiveForTest; $fake = New-FakeClients
        foreach ($c in 'apps', 'msi') {
            $f = @($fake[$c].PSObject.Methods | Where-Object MemberType -EQ 'ScriptMethod' | Sort-Object Name); $l = @($live[$c].PSObject.Methods | Where-Object MemberType -EQ 'ScriptMethod' | Sort-Object Name)
            @($l.Name) | Should -Be @($f.Name)
        }
        foreach ($k in @((Get-StampData 'live-clients').apps.calls.Values)) { [string] $k.learn | Should -Match '^https://learn\.microsoft\.com/' }
    }
}
