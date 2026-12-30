# The MSI around a finished folder (data/folder.json installer). ONE list: the plan the folder was laid out from
# (build/Folder.ps1 Get-StampFolderPlan). New-StampInstallerFromPlan holds the folder against that plan ALWAYS, refuses a
# difference, and writes one File row for each row of the plan: no harvesting tool, no wildcard, no second list.
# Windows only: WiX 3, the C compiler and Windows Installer's own checks run there.
# Needs lib/Common.ps1, lib/clients/Tools.ps1 and build/Folder.ps1 loaded.
Set-StrictMode -Version Latest

function Get-StampInstallerName {
    # The MSI's file name. Signed is the folder's build file's word; false or missing puts the word UNSIGNED in.
    param([Parameter(Mandatory)][string] $Version, [bool] $Signed = $false)
    $rules = (Get-StampData 'folder').installer
    $part = if ($Signed) { '' } else { ([string] $rules.unsigned_part).Replace('{word}', [string] (Get-StampData 'ui').shell.unsigned.word) }
    return ([string] $rules.file).Replace('{version}', $Version).Replace('{unsigned}', $part)
}

function Save-StampInstallerWix {
    # WiX 3 as its makers ship it: the pinned ZIP in -Cache, fetched when it is not there, refused and deleted unless it has
    # the size and the sha256 of data, unpacked beside it. Returns the folder with candle.exe and light.exe. Never a WiX
    # this machine has already.
    param([Parameter(Mandatory)][string] $Cache)
    $rules = (Get-StampData 'folder').installer.wix
    $null = [System.IO.Directory]::CreateDirectory($Cache)
    $name = "wix-{0}-{1}" -f [string] $rules.version, ([string] $rules.sha256).Substring(0, 12)
    $zip = Join-Path $Cache "$name.zip"
    if (-not (Test-Path -LiteralPath $zip -PathType Leaf)) {
        $progress = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
        try { Invoke-WebRequest -Uri ([string] $rules.address) -OutFile $zip -UseBasicParsing } finally { $ProgressPreference = $progress }
    }
    $size = (Get-Item -LiteralPath $zip).Length
    $sha = Get-FileSha256 -Path $zip
    if ($size -ne [long] $rules.size -or $sha -cne [string] $rules.sha256) {
        Remove-Item -LiteralPath $zip -Force
        throw (New-Refusal 'installer-wix-sha256' "refused: installer-wix-sha256: WiX's archive has $size bytes and sha256 $sha, not the $($rules.size) bytes and $($rules.sha256) of data/folder.json. It was deleted and nothing of it was used")
    }
    $dir = Join-Path $Cache $name
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        $new = "$dir.new"
        if (Test-Path -LiteralPath $new) { Remove-Item -LiteralPath $new -Recurse -Force }
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $new)
        [System.IO.Directory]::Move($new, $dir)
    }
    foreach ($p in @($rules.programs)) { if (-not (Test-Path -LiteralPath (Join-Path $dir ([string] $p)) -PathType Leaf)) { throw (New-Refusal 'installer-wix-sha256' "refused: installer-wix-sha256: WiX's archive holds no $p") } }
    return $dir
}

function Invoke-StampInstallerTool {
    # One program of the build, run to its end. Returns @{ exit; said }.
    param([Parameter(Mandatory)][string] $File, [string[]] $Arguments = @(), [string] $In)
    $si = [System.Diagnostics.ProcessStartInfo]::new($File)
    $si.UseShellExecute = $false; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.CreateNoWindow = $true
    if ($In) { $si.WorkingDirectory = $In }
    foreach ($a in $Arguments) { $si.ArgumentList.Add($a) }
    $p = [System.Diagnostics.Process]::Start($si)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    return [pscustomobject]@{ exit = $p.ExitCode; said = ($o.Result + $e.Result).Trim() }
}

function ConvertTo-StampInstallerC {
    # A text as a wide string of C.
    param([Parameter(Mandatory)][string] $Text)
    return 'L"' + $Text.Replace('\', '\\').Replace('"', '\"') + '"'
}

function New-StampInstallerCheck {
    # Compiles the one custom action (installer.check.source) into -Work with this machine's own C compiler, the mark's name
    # compiled in. Returns the DLL's path. No compiler: refused by name; there is never an MSI without the check.
    param([Parameter(Mandatory)][string] $Repo, [Parameter(Mandatory)][string] $Work, [Parameter(Mandatory)][string] $Mark)
    $rules = (Get-StampData 'folder').installer.check
    $vswhere = Join-Path ([string] ${env:ProgramFiles(x86)}) ([string] $rules.vswhere)
    if (-not (Test-Path -LiteralPath $vswhere -PathType Leaf)) { throw (New-Refusal 'installer-no-compiler' "refused: installer-no-compiler: this machine has no Visual Studio C compiler ($vswhere is not there), so the check for a running Stamp can't be compiled. No MSI was made") }
    $found = Invoke-StampInstallerTool -File $vswhere -Arguments @($rules.vswhere_arguments | ForEach-Object { [string] $_ })
    $studio = [string] (@($found.said -split "`r?`n" | Where-Object { $_.Trim() })[0])
    $environment = if ($studio) { Join-Path $studio.Trim() ([string] $rules.environment) } else { '' }
    if (-not $environment -or -not (Test-Path -LiteralPath $environment -PathType Leaf)) { throw (New-Refusal 'installer-no-compiler' "refused: installer-no-compiler: Visual Studio's installer names no C compiler for 64-bit programs on this machine, so the check for a running Stamp can't be compiled. No MSI was made") }
    $dir = Join-Path $Work 'check'
    if (Test-Path -LiteralPath $dir) { throw (New-Refusal 'folder-not-empty' "refused: folder-not-empty: $dir is there already") }
    $null = [System.IO.Directory]::CreateDirectory($dir)
    $plain = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::Copy((Join-Path $Repo ([string] $rules.source).Replace('/', [System.IO.Path]::DirectorySeparatorChar)), (Join-Path $dir 'running.c'))
    [System.IO.File]::WriteAllText((Join-Path $dir 'mark.h'), "#define STAMP_MARK $(ConvertTo-StampInstallerC -Text $Mark)`r`n#define STAMP_ERROR $([int] $rules.error)`r`n#define STAMP_FILES $(ConvertTo-StampInstallerC -Text ([string] $rules.files))`r`n", $plain)
    $compile = ([string] $rules.compile).Replace('{library}', [string] $rules.library).Replace('{entry}', [string] $rules.entry)
    [System.IO.File]::WriteAllText((Join-Path $dir 'compile.cmd'), "@echo off`r`ncall `"$environment`" >nul`r`nif errorlevel 1 exit /b 90`r`n$compile`r`nexit /b %errorlevel%`r`n", $plain)
    $ran = Invoke-StampInstallerTool -File (Join-Path ([string] $env:SystemRoot) 'System32' 'cmd.exe') -Arguments @('/d', '/c', 'compile.cmd') -In $dir
    $library = Join-Path $dir ([string] $rules.library)
    if ($ran.exit -ne 0 -or -not (Test-Path -LiteralPath $library -PathType Leaf)) { throw (New-Refusal 'installer-no-compiler' "refused: installer-no-compiler: the check for a running Stamp did not compile (exit $($ran.exit)). No MSI was made. The compiler said:`n$($ran.said)") }
    return $library
}

function New-StampInstallerIcon {
    # The page's own picture as an .ico for the Start menu entry: the PNG as it is behind the six bytes of an icon file's
    # head and the sixteen of its one entry. Windows reads a PNG inside an .ico at 256 by 256, and the picture is that.
    # https://learn.microsoft.com/windows/win32/uxguide/vis-icons (256x256 icons are PNG-compressed)
    param([Parameter(Mandatory)][string] $Png, [Parameter(Mandatory)][string] $Out)
    $bytes = [System.IO.File]::ReadAllBytes($Png)
    $isPng = $bytes.Length -gt 24 -and $bytes[0] -eq 0x89 -and $bytes[1] -eq 0x50 -and $bytes[2] -eq 0x4E -and $bytes[3] -eq 0x47
    if (-not $isPng -or $bytes[18] -ne 1 -or $bytes[19] -ne 0 -or $bytes[22] -ne 1 -or $bytes[23] -ne 0) { throw (New-Refusal 'installer-plan' "refused: installer-plan: $Png is not a PNG of 256 by 256, so it can't be the Start menu entry's picture") }
    $head = [byte[]] @(0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 1, 0, 32, 0) + [System.BitConverter]::GetBytes([uint32] $bytes.Length) + [System.BitConverter]::GetBytes([uint32] 22)
    [System.IO.File]::WriteAllBytes($Out, [byte[]] ($head + $bytes))
}

function Get-StampInstallerGuid {
    # A GUID that is the same for the same text, for the one component that has no file (the registry value).
    param([Parameter(Mandatory)][string] $Text)
    $sha = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text))
    return [guid]::new([byte[]] $sha[0..15]).ToString('B').ToUpperInvariant()
}

function Get-StampInstallerSource {
    # The WiX source: one Component with one File for each row of the plan, in the plan's order, and nothing found by
    # looking into a folder. How WiX 3 writes a package for one person or the whole PC (Learn, "Single Package
    # Authoring", https://learn.microsoft.com/windows/win32/msi/single-package-authoring): InstallPrivileges limited and
    # NO InstallScope, ALLUSERS=2 and MSIINSTALLPERUSER=1 by hand, ProgramFiles64Folder, the registry's root HKMU (-1).
    # The Start menu entry is an advertised shortcut that belongs to the program's own file, so no component lies in a
    # person's profile (ICE38, https://learn.microsoft.com/windows/win32/msi/ice38).
    # An update removes the old version inside the new one's own transaction (RemoveExistingProducts after
    # InstallInitialize, https://learn.microsoft.com/windows/win32/msi/removeexistingproducts-action): an update that fails
    # puts the old version back. The same version again is found by an Upgrade row that only detects (ICE61,
    # https://learn.microsoft.com/windows/win32/msi/ice61) and refused in words, as a newer one is.
    param([Parameter(Mandatory)] $Plan, [Parameter(Mandatory)][string] $Folder, [Parameter(Mandatory)][string] $Version, [Parameter(Mandatory)][string] $Library, [Parameter(Mandatory)][string] $Icon, [Parameter(Mandatory)][string] $ProductCode)
    $all = Get-StampData 'folder'
    $rules = $all.installer
    $x = { param([string] $t) [System.Security.SecurityElement]::Escape($t) }
    $program = [string] $all.app.program
    if (@($Plan.rows | Where-Object { [string] $_.to -ceq $program }).Count -ne 1) { throw (New-Refusal 'installer-plan' "refused: installer-plan: the plan holds no $program, which the Start menu entry starts") }
    # The folders of the plan, each once, parents first.
    $tree = [ordered]@{ '' = @{ id = 'INSTALLFOLDER'; children = [System.Collections.Generic.List[string]]::new(); files = [System.Collections.Generic.List[string]]::new() } }
    $refs = [System.Collections.Generic.List[string]]::new()
    $n = 0
    foreach ($row in @($Plan.rows)) {
        $n++
        $to = [string] $row.to
        $parts = $to.Split('/')
        $at = ''
        for ($i = 0; $i -lt $parts.Count - 1; $i++) {
            $next = if ($at) { "$at/$($parts[$i])" } else { $parts[$i] }
            if (-not $tree.Contains($next)) { $tree[$next] = @{ id = "d$($tree.Count)"; name = $parts[$i]; children = [System.Collections.Generic.List[string]]::new(); files = [System.Collections.Generic.List[string]]::new() }; $tree[$at].children.Add($next) }
            $at = $next
        }
        $source = Join-Path $Folder $to.Replace('/', [System.IO.Path]::DirectorySeparatorChar)
        $inside = if ($to -ceq $program) { ">`n<Shortcut Id=`"StampShortcut`" Directory=`"ProgramMenuFolder`" Name=`"$(& $x ([string] $rules.shortcut))`" Advertise=`"yes`" Icon=`"StampIcon.exe`" WorkingDirectory=`"INSTALLFOLDER`" />`n</File>" } else { ' />' }
        $tree[$at].files.Add("<Component Id=`"c$n`" Guid=`"*`"><File Id=`"f$n`" Name=`"$(& $x $parts[-1])`" Source=`"$(& $x $source)`" KeyPath=`"yes`"$inside</Component>")
        $refs.Add("<ComponentRef Id=`"c$n`" />")
    }
    $write = $null
    $write = { param([string] $key)
        $node = $tree[$key]
        foreach ($f in $node.files) { $f }
        foreach ($c in $node.children) { "<Directory Id=`"$($tree[$c].id)`" Name=`"$(& $x ([string] $tree[$c].name))`">"; & $write $c; '</Directory>' }
    }
    $code = [string] $all.upgrade_code
    # An install for one person beside the copy for the whole PC: the registry value under HKLM is there, and this install
    # is not for the whole PC (ALLUSERS is 1, or still 2 with MSIINSTALLPERUSER taken away). Then that one refusal speaks,
    # and the two about versions keep quiet. https://learn.microsoft.com/windows/win32/msi/allusers
    $beside = 'STAMPWHOLEPC AND NOT (ALLUSERS=1 OR (ALLUSERS=2 AND NOT MSIINSTALLPERUSER))'
    $registry = "<Component Id=`"StampPlace`" Guid=`"$(Get-StampInstallerGuid -Text "$code registry")`"><RegistryValue Root=`"HKMU`" Key=`"$(& $x ([string] $rules.registry.key))`" Name=`"$(& $x ([string] $rules.registry.name))`" Type=`"string`" Value=`"[INSTALLFOLDER]`" KeyPath=`"yes`" /></Component>"
    $lines = @(
        '<?xml version="1.0" encoding="utf-8"?>'
        '<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">'
        "<Product Id=`"$ProductCode`" Name=`"$(& $x ([string] $rules.product))`" Language=`"1033`" Version=`"$Version`" Manufacturer=`"$(& $x ([string] $all.publisher))`" UpgradeCode=`"$code`">"
        "<Package InstallerVersion=`"500`" Compressed=`"yes`" InstallPrivileges=`"limited`" Platform=`"x64`" Description=`"$(& $x ([string] $rules.product)) $Version`" />"
        '<MediaTemplate EmbedCab="yes" CompressionLevel="high" />'
        '<Property Id="ALLUSERS" Value="2" />'
        '<Property Id="MSIINSTALLPERUSER" Value="1" />'
        '<Property Id="MSIRESTARTMANAGERCONTROL" Value="Disable" />'
        '<Property Id="ARPNOMODIFY" Value="1" />'
        '<Property Id="ARPPRODUCTICON" Value="StampIcon.exe" />'
        "<Property Id=`"STAMPWHOLEPC`"><RegistrySearch Id=`"StampWholePc`" Root=`"HKLM`" Key=`"$(& $x ([string] $rules.registry.key))`" Name=`"$(& $x ([string] $rules.registry.name))`" Type=`"raw`" Win64=`"yes`" /></Property>"
        "<Upgrade Id=`"$code`">"
        "<UpgradeVersion Property=`"STAMPOLDER`" Minimum=`"0.0.0`" IncludeMinimum=`"yes`" Maximum=`"$Version`" IncludeMaximum=`"no`" MigrateFeatures=`"yes`" />"
        "<UpgradeVersion Property=`"STAMPSAME`" Minimum=`"$Version`" IncludeMinimum=`"yes`" Maximum=`"$Version`" IncludeMaximum=`"yes`" OnlyDetect=`"yes`" />"
        "<UpgradeVersion Property=`"STAMPNEWER`" Minimum=`"$Version`" IncludeMinimum=`"no`" OnlyDetect=`"yes`" />"
        '</Upgrade>'
        "<Condition Message=`"$(& $x ([string] $rules.words.older))`">Installed OR NOT STAMPNEWER OR ($beside)</Condition>"
        "<Condition Message=`"$(& $x ([string] $rules.words.same))`">Installed OR NOT STAMPSAME OR ($beside)</Condition>"
        "<Condition Message=`"$(& $x ([string] $rules.words.whole_pc))`">Installed OR NOT ($beside)</Condition>"
        "<UI><Error Id=`"$([int] $rules.check.error)`">$(& $x ([string] $rules.words.running))</Error></UI>"
        "<Binary Id=`"StampRunning`" SourceFile=`"$(& $x $Library)`" />"
        "<CustomAction Id=`"$([string] $rules.check.action)`" BinaryKey=`"StampRunning`" DllEntry=`"$([string] $rules.check.entry)`" Execute=`"immediate`" Return=`"check`" />"
        '<InstallExecuteSequence>'
        "<Custom Action=`"$([string] $rules.check.action)`" After=`"LaunchConditions`">$(& $x ([string] $rules.check.condition))</Custom>"
        '<RemoveExistingProducts After="InstallInitialize" />'
        '</InstallExecuteSequence>'
        "<Icon Id=`"StampIcon.exe`" SourceFile=`"$(& $x $Icon)`" />"
        '<Directory Id="TARGETDIR" Name="SourceDir">'
        '<Directory Id="ProgramFiles64Folder">'
        "<Directory Id=`"INSTALLFOLDER`" Name=`"$(& $x ([string] $rules.folder))`">"
        $registry
        (& $write '')
        '</Directory>'
        '</Directory>'
        '<Directory Id="ProgramMenuFolder" />'
        '</Directory>'
        "<Feature Id=`"Stamp`" Title=`"$(& $x ([string] $rules.product))`" Level=`"1`" Absent=`"disallow`">"
        '<ComponentRef Id="StampPlace" />'
        $refs
        '</Feature>'
        '</Product>'
        '</Wix>'
    )
    return (@($lines | ForEach-Object { $_ }) -join "`r`n") + "`r`n"
}

function New-StampInstallerFromPlan {
    # The MSI from a plan and a folder. The folder is held against the plan first, always, both ways and byte for byte
    # (Compare-StampFolder): a difference is refused and nothing is made. Then the check is compiled, and candle.exe and
    # light.exe of -Wix run with every check of Windows Installer on (no -sice, no -sval) and a warning as an error (-wx).
    # -Mark: the name the check looks for; the script gives data's, a test may give its own for an MSI whose check always
    # says "running". Returns msi, library (the compiled DLL), source (the WiX source), product_code and said.
    param([Parameter(Mandatory)] $Plan, [Parameter(Mandatory)][string] $Folder, [Parameter(Mandatory)][string] $Zip, [Parameter(Mandatory)][string] $Version, [Parameter(Mandatory)][string] $Commit,
        [Parameter(Mandatory)][string] $Repo, [Parameter(Mandatory)][string] $Wix, [Parameter(Mandatory)][string] $Work, [Parameter(Mandatory)][string] $Out, [string] $Mark)
    $all = Get-StampData 'folder'
    if ($Version -cnotmatch [string] $all.build.version_pattern) { throw (New-Refusal 'folder-version' "refused: folder-version: $Version is not three numbers") }
    $different = @(Compare-StampFolder -Folder $Folder -Plan $Plan -Zip $Zip -Version $Version -Commit $Commit)
    if ($different.Count -gt 0) { throw (New-Refusal 'installer-folder-differs' "refused: installer-folder-differs: the folder $Folder is not its plan in $($different.Count) place(s), so no MSI was made. The first: $(@($different | Select-Object -First 5) -join '; ')") }
    if (-not $IsWindows) { throw (New-Refusal 'installer-windows' 'refused: installer-windows: an MSI can only be made on Windows') }
    foreach ($p in @($all.installer.wix.programs)) { if (-not (Test-Path -LiteralPath (Join-Path $Wix ([string] $p)) -PathType Leaf)) { throw (New-Refusal 'installer-wix' "refused: installer-wix: there is no $p in $Wix. No MSI was made") } }
    if (Test-Path -LiteralPath $Out) { throw (New-Refusal 'folder-not-empty' "refused: folder-not-empty: $Out is there already") }
    if (-not $Mark) { $Mark = [string] $all.running.prefix + [string] $all.upgrade_code }
    $null = [System.IO.Directory]::CreateDirectory($Work)
    $Work = (Resolve-Path -LiteralPath $Work).Path
    $Folder = (Resolve-Path -LiteralPath $Folder).Path
    $picture = "$([string] $all.parts.stamp)/$([string] $all.installer.icon)"
    if (@($Plan.rows | Where-Object { [string] $_.to -ceq $picture }).Count -ne 1) { throw (New-Refusal 'installer-plan' "refused: installer-plan: the plan holds no $picture, the Start menu entry's picture") }
    $icon = Join-Path $Work 'StampIcon.ico'
    New-StampInstallerIcon -Png (Join-Path $Folder $picture.Replace('/', [System.IO.Path]::DirectorySeparatorChar)) -Out $icon
    $library = New-StampInstallerCheck -Repo $Repo -Work $Work -Mark $Mark
    $productCode = [guid]::NewGuid().ToString('B').ToUpperInvariant()
    $source = Join-Path $Work 'stamp.wxs'
    [System.IO.File]::WriteAllText($source, (Get-StampInstallerSource -Plan $Plan -Folder $Folder -Version $Version -Library $library -Icon $icon -ProductCode $productCode), [System.Text.UTF8Encoding]::new($false))
    $object = Join-Path $Work 'stamp.wixobj'
    $candle = Invoke-StampInstallerTool -File (Join-Path $Wix ([string] $all.installer.wix.programs[0])) -Arguments @('-nologo', '-wx', '-arch', 'x64', '-out', $object, $source) -In $Work
    if ($candle.exit -ne 0) { throw (New-Refusal 'installer-wix' "refused: installer-wix: candle.exe ended with $($candle.exit). No MSI was made. It said:`n$($candle.said)") }
    $made = Join-Path $Work 'stamp.msi'
    $light = Invoke-StampInstallerTool -File (Join-Path $Wix ([string] $all.installer.wix.programs[1])) -Arguments @('-nologo', '-wx', '-spdb', '-out', $made, $object) -In $Work
    if ($light.exit -ne 0 -or -not (Test-Path -LiteralPath $made -PathType Leaf)) {
        if (Test-Path -LiteralPath $made) { Remove-Item -LiteralPath $made -Force }
        throw (New-Refusal 'installer-wix' "refused: installer-wix: light.exe ended with $($light.exit): Windows Installer's own checks, or a warning, which is an error here. No MSI was made. It said:`n$($light.said)")
    }
    $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent ([System.IO.Path]::GetFullPath($Out))))
    [System.IO.File]::Move($made, $Out)
    return [pscustomobject]@{ msi = (Resolve-Path -LiteralPath $Out).Path; library = $library; source = $source; product_code = $productCode; said = (@($candle.said, $light.said) -join "`n").Trim() }
}
