# stamp app: one program, given as an MSI, onto the stamp's desktop through Intune; its update; and off again.
#   stamp app -Msi <path> -Sha256 <hash>   adds it, or updates the one that is there, and waits until it is on the desktop
#   stamp app -Remove                      takes it off the desktop, then out of Intune
#   stamp app                              looks: what is in Intune, and what is on the desktop
# Safe to run again after any stop: every step reads first. The version the desktop has keeps working until the new content is
# complete in Intune, because content, version and detection rule change in ONE request.
#
# "On the desktop" is read on the desktop itself (one fixed, read-only script, data/app.json look), never taken from Intune's
# word "assigned". The stamp identity does everything here: DeviceManagementApps.ReadWrite.All and the Contributor role on the
# stamp's resource group, both of which it holds already.
#
# What this file reads, and who can edit it (rule 7):
#   data/app.json, data/connect.json, data/confirmations.json, data/intune.json    reviewed pull request only
#   the MSI and its sha256 (the command line), device_group_id, resource_group_name    the operator
#   Graph (Intune apps, the device group's members), ARM (the desktop)    the tenant
Set-StrictMode -Version Latest

function Get-AppRules { return (Get-StampData 'app') }

function New-AppRefusal {
    # A refusal of stamp app with its text from data; -With fills in the text's {names}.
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][string] $Text, [hashtable] $With = @{})
    return (New-Refusal $Name (Format-AppText -Text ([string] (Get-AppRules).refusals[$Text]) -With $With))
}

function Format-AppText {
    param([Parameter(Mandatory)][string] $Text, [hashtable] $With = @{})
    foreach ($k in @($With.Keys)) { $Text = $Text.Replace("{$k}", [string] $With[$k]) }
    return $Text
}

function Write-AppStep {
    param([Parameter(Mandatory)][string] $Step)
    $row = (Get-AppRules).steps[$Step]
    Write-StampLog ([string] $row.line)
    Write-StampProgress -Kind ([string] (Get-StampData 'terraform').progress.stage_kind) -Id ([string] $row.id) -State started
}

function ConvertTo-AppVersion {
    # The three numbers Windows Installer compares; a fourth is ignored, as it does.
    param([Parameter(Mandatory)][string] $Text)
    return [version] (@($Text -split '\.')[0..2] -join '.')
}

function Read-AppMsi {
    <#
      .SYNOPSIS
      The MSI, held open against writing while it is read: its bytes (the ones whose sha256 was compared are the ones that are
      sent), and the few properties data names, each checked. Refuses by name. Nothing in the tenant is touched here.
    #>
    param([Parameter(Mandatory)] $Reader, [Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Sha256)
    $rules = Get-AppRules
    if ($Sha256 -notmatch '^[0-9A-Fa-f]{64}$') { throw (New-AppRefusal 'app-sha-shape' 'sha_shape') }
    $max = [long] $rules.msi.max_mb * 1MB
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf) -or (Get-Item -LiteralPath $Path).Length -gt $max -or (Get-Item -LiteralPath $Path).Length -eq 0) { throw (New-AppRefusal 'app-file' 'file' @{ max = $rules.msi.max_mb }) }
    $full = (Resolve-Path -LiteralPath $Path).ProviderPath
    $stream = [System.IO.File]::Open($full, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $bytes = [byte[]]::new($stream.Length)
        $stream.ReadExactly($bytes, 0, $bytes.Length)
        $sha = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        if ($sha -cne $Sha256.ToLowerInvariant()) { throw (New-AppRefusal 'app-sha' 'sha' @{ got = $sha }) }
        $p = $Reader.Read($full)
    } finally { $stream.Dispose() }
    foreach ($k in 'ProductName', 'Manufacturer') {
        if ([string]::IsNullOrWhiteSpace([string] $p[$k]) -or ([string] $p[$k]).Length -gt [int] $rules.msi.text_max -or [string] $p[$k] -match '\p{C}') { throw (New-AppRefusal 'app-msi-field' 'field' @{ field = $k }) }
    }
    foreach ($k in 'ProductCode', 'UpgradeCode') { if (-not (Test-Guid ([string] $p[$k]))) { throw (New-AppRefusal 'app-msi-field' 'field' @{ field = $k }) } }
    if ([string] $p['ProductVersion'] -notmatch [string] $rules.msi.version_pattern) { throw (New-AppRefusal 'app-msi-field' 'field' @{ field = 'ProductVersion' }) }
    if ([string] $p['ALLUSERS'] -cne '1' -or -not [string]::IsNullOrEmpty([string] $p['MSIINSTALLPERUSER'])) { throw (New-AppRefusal 'app-per-machine' 'per_machine') }
    return [ordered]@{
        name = [string] $p.ProductName; publisher = [string] $p.Manufacturer; version = [string] $p.ProductVersion
        product_code = ([guid] [string] $p.ProductCode).ToString('B').ToUpperInvariant(); upgrade_code = ([guid] [string] $p.UpgradeCode).ToString('B').ToUpperInvariant()
        sha256 = $sha; bytes = $bytes
    }
}

function New-AppPackage {
    <#
      .SYNOPSIS
      What Intune takes, made in memory: a zip with the MSI under data's fixed name, encrypted. Returns @{ content; size;
      info } where size is the zip's and info is the fileEncryptionInfo for the commit. Layout of content: HMAC-SHA256 (32
      bytes, over the IV and the cipher text), the IV (16 bytes), the AES-256-CBC cipher text.
    #>
    param([Parameter(Mandatory)][byte[]] $Bytes)
    $rules = (Get-AppRules).package
    $memory = [System.IO.MemoryStream]::new()
    $zip = [System.IO.Compression.ZipArchive]::new($memory, [System.IO.Compression.ZipArchiveMode]::Create, $true)
    try {
        $entry = $zip.CreateEntry([string] $rules.setup_file, [System.IO.Compression.CompressionLevel]::Fastest).Open()
        try { $entry.Write($Bytes, 0, $Bytes.Length) } finally { $entry.Dispose() }
    } finally { $zip.Dispose() }
    $plain = $memory.ToArray(); $memory.Dispose()
    $aes = [System.Security.Cryptography.Aes]::Create()
    try {
        $aes.KeySize = 256   # Create() made a random key and IV; this makes a new random key of 256 bits
        $macKey = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
        $cipher = $aes.EncryptCbc($plain, $aes.IV, [System.Security.Cryptography.PaddingMode]::PKCS7)
        $signed = [byte[]]::new(16 + $cipher.Length)
        [Buffer]::BlockCopy($aes.IV, 0, $signed, 0, 16); [Buffer]::BlockCopy($cipher, 0, $signed, 16, $cipher.Length)
        $mac = [System.Security.Cryptography.HMACSHA256]::HashData($macKey, $signed)
        $content = [byte[]]::new(32 + $signed.Length)
        [Buffer]::BlockCopy($mac, 0, $content, 0, 32); [Buffer]::BlockCopy($signed, 0, $content, 32, $signed.Length)
        $info = [ordered]@{
            '@odata.type' = 'microsoft.graph.fileEncryptionInfo'
            encryptionKey = [Convert]::ToBase64String($aes.Key); macKey = [Convert]::ToBase64String($macKey)
            initializationVector = [Convert]::ToBase64String($aes.IV); mac = [Convert]::ToBase64String($mac)
            profileIdentifier = [string] $rules.profile; fileDigest = [Convert]::ToBase64String([System.Security.Cryptography.SHA256]::HashData($plain)); fileDigestAlgorithm = [string] $rules.digest
        }
        return @{ content = $content; size = [long] $plain.Length; info = $info }
    } finally { $aes.Dispose() }
}

function Get-StampApps {
    # The programs the stamp put into Intune: those whose notes begin with its mark, each read in full. Callers wrap in @().
    param([Parameter(Mandatory)] $Apps)
    $mark = [string] (Get-AppRules).mark
    $marked = { param($App) ([string] (Get-ReadbackField -Object $App -Name 'notes')).StartsWith($mark, [System.StringComparison]::Ordinal) }
    # A row without notes may only be a short one: it is read in full too, or the stamp could miss its own app and add a second.
    $rows = @($Apps.List() | Where-Object { $null -ne $_ -and ($null -eq (Get-ReadbackField -Object $_ -Name 'notes') -or (& $marked $_)) })
    return @($rows | ForEach-Object { $Apps.Get([string] (Get-ReadbackField -Object $_ -Name 'id')) } | Where-Object { & $marked $_ })
}

function Get-AppFacts {
    # What Intune holds about one of them, in one shape.
    param([Parameter(Mandatory)] $App)
    $msi = Get-ReadbackField -Object $App -Name 'msiInformation'
    $get = { param([string] $Name) if ($null -eq $msi) { '' } else { [string] (Get-ReadbackField -Object $msi -Name $Name) } }
    return [ordered]@{
        id = [string] (Get-ReadbackField -Object $App -Name 'id'); name = [string] (Get-ReadbackField -Object $App -Name 'displayName')
        version = (& $get 'productVersion'); product_code = (& $get 'productCode'); upgrade_code = (& $get 'upgradeCode')
        sha256 = $(if ([string] (Get-ReadbackField -Object $App -Name 'notes') -match 'sha256 ([0-9a-f]{64})') { $Matches[1] } else { '' })
        complete = -not [string]::IsNullOrEmpty([string] (Get-ReadbackField -Object $App -Name 'committedContentVersion'))
        changed = $(ConvertTo-AppTime (Get-ReadbackField -Object $App -Name 'lastModifiedDateTime'))
        published = ([string] (Get-ReadbackField -Object $App -Name 'publishingState') -ceq [string] (Get-AppRules).app.published)
    }
}

function ConvertTo-AppTime {
    # Graph's time, as text in UTC: JSON gives it as a date already or as a string.
    param([AllowNull()] $Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('o') }
    return [string] $Value
}

function New-AppBody {
    # The win32LobApp body: data's fixed parts and what the MSI says. -Content: the content version that goes live with it.
    param([Parameter(Mandatory)] $Msi, [string] $Content)
    $rules = Get-AppRules
    $a = $rules.app
    $body = [ordered]@{
        '@odata.type' = [string] $a.odata_type; displayName = $Msi.name; publisher = $Msi.publisher; description = [string] $a.description
        notes = (Format-AppText -Text ([string] $rules.notes) -With @{ mark = $rules.mark; sha256 = $Msi.sha256 })
        fileName = [string] $rules.package.file_name; setupFilePath = [string] $rules.package.setup_file
        installCommandLine = (Format-AppText -Text ([string] $a.install) -With @{ setup_file = $rules.package.setup_file })
        uninstallCommandLine = (Format-AppText -Text ([string] $a.uninstall) -With @{ product_code = $Msi.product_code })
        applicableArchitectures = [string] $a.architectures; minimumSupportedWindowsRelease = [string] $a.minimum_windows
        installExperience = [ordered]@{ '@odata.type' = 'microsoft.graph.win32LobAppInstallExperience'; runAsAccount = [string] $a.run_as; deviceRestartBehavior = [string] $a.restart }
        returnCodes = @($a.return_codes | ForEach-Object { [ordered]@{ '@odata.type' = 'microsoft.graph.win32LobAppReturnCode'; returnCode = [int] $_.returnCode; type = [string] $_.type } })
        rules = @([ordered]@{ '@odata.type' = '#microsoft.graph.win32LobAppProductCodeRule'; ruleType = 'detection'; productCode = $Msi.product_code; productVersionOperator = 'equal'; productVersion = $Msi.version })
        msiInformation = [ordered]@{ '@odata.type' = 'microsoft.graph.win32LobAppMsiInformation'; productCode = $Msi.product_code; productVersion = $Msi.version; upgradeCode = $Msi.upgrade_code; requiresReboot = $false; packageType = 'perMachine'; productName = $Msi.name; publisher = $Msi.publisher }
    }
    if ($Content) { $body['committedContentVersion'] = $Content }
    return $body
}

function Wait-AppFile {
    # Until Intune says that the file is in -State; any word but that and its waiting word is refused with the word.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][string] $Id, [Parameter(Mandatory)][string] $Version, [Parameter(Mandatory)][string] $File, [Parameter(Mandatory)][ValidateSet('address', 'commit')][string] $State)
    $rules = Get-AppRules
    $what = $(if ($State -eq 'address') { 'being announced' } else { 'being checked' })
    for ($waited = 0; ; $waited += [int] $rules.waits.poll_seconds) {
        $f = $Clients.apps.GetFile($Id, $Version, $File)
        if ([string] $f.state -ieq [string] $rules.file_states[$State]) { return $f }
        if ([string] $f.state -ine [string] $rules.file_states["${State}_wait"]) { throw (New-AppRefusal 'app-file-state' 'file_state' @{ state = $f.state; what = $what }) }
        if ($waited -ge 60 * [int] $rules.waits.file_minutes) { throw (New-AppRefusal 'app-file-late' 'file_late' @{ minutes = $rules.waits.file_minutes; what = $what }) }
        $Clients.clock.Sleep([int] $rules.waits.poll_seconds)
    }
}

function Send-AppContent {
    # The MSI as a new content version of the app. Returns the version's id; nothing is live yet.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][string] $Id, [Parameter(Mandatory)] $Msi)
    $rules = Get-AppRules
    $package = New-AppPackage -Bytes $Msi.bytes
    $version = $Clients.apps.CreateVersion($Id)
    $file = $Clients.apps.CreateFile($Id, $version, [ordered]@{ '@odata.type' = '#microsoft.graph.mobileAppContentFile'; name = [string] $rules.package.file_name; size = $package.size; sizeEncrypted = [long] $package.content.Length; manifest = $null; isDependency = $false })
    $address = [string] (Wait-AppFile -Clients $Clients -Id $Id -Version $version -File $file -State address).address
    $size = [int] $rules.package.block_mb * 1MB
    $blocks = [System.Collections.Generic.List[string]]::new()
    for ($at = 0; $at -lt $package.content.Length; $at += $size) {
        $block = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($blocks.Count.ToString('00000')))
        $part = [byte[]]::new([math]::Min($size, $package.content.Length - $at))
        [Buffer]::BlockCopy($package.content, $at, $part, 0, $part.Length)
        $Clients.apps.UploadBlock($address, $block, $part)
        $blocks.Add($block)
    }
    $Clients.apps.CommitBlocks($address, $blocks.ToArray())
    $Clients.apps.CommitFile($Id, $version, $file, [ordered]@{ fileEncryptionInfo = $package.info })
    $null = Wait-AppFile -Clients $Clients -Id $Id -Version $version -File $file -State commit
    return $version
}

function Get-AppAssignment {
    # What the app is assigned to: 'none', or the intent when it is exactly one assignment to the device group; anything else is refused.
    param([Parameter(Mandatory)] $Apps, [Parameter(Mandatory)][string] $Id, [Parameter(Mandatory)][string] $GroupId)
    $rows = @($Apps.ListAssignments($Id) | Where-Object { $null -ne $_ })
    if ($rows.Count -eq 0) { return 'none' }
    $target = Get-ReadbackField -Object $rows[0] -Name 'target'
    $type = ([string] (Get-ReadbackField -Object $target -Name '@odata.type')).TrimStart('#')
    if ($rows.Count -ne 1 -or $type -cne ([string] (Get-StampData 'intune').assignment.target_type).TrimStart('#') -or [string] (Get-ReadbackField -Object $target -Name 'groupId') -ine $GroupId) { throw (New-AppRefusal 'app-assignment-foreign' 'foreign_assignment') }
    return [string] (Get-ReadbackField -Object $rows[0] -Name 'intent')
}

function Set-AppAssignment {
    # The one assignment, to the stamp's device group, with -Intent; read back.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][string] $Id, [Parameter(Mandatory)][string] $GroupId, [Parameter(Mandatory)][string] $Intent)
    if ((Get-AppAssignment -Apps $Clients.apps -Id $Id -GroupId $GroupId) -cne $Intent) {
        $Clients.apps.Assign($Id, [ordered]@{ mobileAppAssignments = @([ordered]@{ '@odata.type' = '#microsoft.graph.mobileAppAssignment'; intent = $Intent; target = (New-DeviceGroupTarget -GroupId $GroupId) }) })
        if ((Get-AppAssignment -Apps $Clients.apps -Id $Id -GroupId $GroupId) -cne $Intent) { throw (New-AppRefusal 'app-assign-readback' 'assign_readback') }
    }
}

function Assert-AppDesktop {
    # The desktop a program can be put on or taken off now: one tagged machine, running. Returns its ARM id.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [AllowNull()] $Current)
    $ids = Get-DesktopIds -Clients $Clients -V $V -Current $Current
    $word = Get-DesktopPower -Arm $Clients.arm -VmId $ids.virtual_machine
    if (@((Get-PowerRules).on) -cnotcontains $word) { throw (New-AppRefusal 'app-desktop-off' 'off' @{ value = $(if ($word) { $word } else { 'not known' }) }) }
    return [string] $ids.virtual_machine
}

function Wait-AppOnDesktop {
    # Looks at the desktop until what it has of the program is -Want and nothing else ('none' for a removal). A look that fails
    # is not an answer: it is logged and the next one is tried.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][string] $VmId, [Parameter(Mandatory)][string] $UpgradeCode, [Parameter(Mandatory)][string] $Want, [Parameter(Mandatory)][string] $Late, [Parameter(Mandatory)][string] $LateText)
    $rules = Get-AppRules
    $started = [datetime] $Clients.clock.Now()
    while ($true) {
        $got = $null
        try { $got = [string] $Clients.arm.ReadInstalledVersion($VmId, $UpgradeCode) } catch { Write-StampLog "app: $(Get-ReadFailure -ErrorRecord $_)" }
        if ($null -ne $got -and $got -ceq $Want) { return }
        $minutes = [int] [math]::Floor((([datetime] $Clients.clock.Now()) - $started).TotalMinutes)
        if ($minutes -ge [int] $rules.waits.installed_minutes) { throw (New-AppRefusal $Late $LateText @{ minutes = $rules.waits.installed_minutes }) }
        Write-StampLog (Format-AppText -Text ([string] $rules.lines.not_yet) -With @{ value = $(if ($null -eq $got) { 'not read' } else { $got }); minutes = $minutes; cap = $rules.waits.installed_minutes })
        $Clients.clock.Sleep([int] $rules.waits.look_seconds)
    }
}

function Invoke-AppRestart {
    # Offered once, with a question of its own. An empty answer is "wait instead", never a stop of the run.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][string] $VmId)
    try { Confirm-TypedPhrase -Name 'app_restart' | Out-Null }
    catch {
        if (-not ($_.Exception -is [StampRefusal])) { throw }
        Write-StampLog ([string] (Get-AppRules).lines.no_restart)
        return
    }
    Write-AppStep -Step 'restarting'
    Invoke-PowerAction -Arm $Clients.arm -Action RestartVirtualMachine -VmId $VmId
}

function Install-StampApp {
    <#
      .SYNOPSIS
      stamp app -Msi -Sha256. The file first, then everything that can refuse is read before the question, then the changes
      under the run lock, then the wait without it: the wait holds nothing.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [AllowNull()] $Current, [Parameter(Mandatory)] $Msi, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir)
    $rules = Get-AppRules
    $say = { param([string] $Line, [hashtable] $With = @{}) Write-StampLog (Format-AppText -Text ([string] $rules.lines[$Line]) -With $With) }
    $groupId = Get-RequiredValue -V $V -Key 'device_group_id'
    $lock = Lock-StateAccount -Account $Account -StateDir $StateDir
    try {
        $vmId = Assert-AppDesktop -Clients $Clients -V $V -Current $Current
        $devices = @($Clients.graph.ListGroupMembers($groupId) | Where-Object { $null -ne $_ }).Count
        if ($devices -eq 0) { throw (New-AppRefusal 'app-group-empty' 'group_empty') }
        $ours = @(Get-StampApps -Apps $Clients.apps | ForEach-Object { Get-AppFacts -App $_ } | Where-Object { $_.upgrade_code -ieq $Msi.upgrade_code })
        if ($ours.Count -gt 1) { throw (New-AppRefusal 'app-ambiguous' 'ambiguous' @{ count = $ours.Count }) }
        $there = $(if ($ours.Count -eq 1) { $ours[0] } else { $null })
        $same = $false
        & $say 'msi' @{ name = $Msi.name; version = $Msi.version; publisher = $Msi.publisher; mb = [math]::Round($Msi.bytes.Length / 1MB, 1); sha256 = $Msi.sha256 }
        if ($null -eq $there) { & $say 'new' }
        else {
            $null = Get-AppAssignment -Apps $Clients.apps -Id $there.id -GroupId $groupId   # a foreign assignment is refused before anything changes
            if (-not $there.complete) { & $say 'unfinished' }
            else {
                $order = (ConvertTo-AppVersion $Msi.version).CompareTo((ConvertTo-AppVersion $there.version))
                if ($order -lt 0) { throw (New-AppRefusal 'app-older' 'older' @{ old = $there.version; version = $Msi.version }) }
                if ($order -eq 0 -and $there.sha256 -cne $Msi.sha256) { throw (New-AppRefusal 'app-same-version' 'same_version' @{ version = $Msi.version }) }
                if ($order -gt 0 -and $there.product_code -ieq $Msi.product_code) { throw (New-AppRefusal 'app-product-code' 'product_code') }
                $same = ($order -eq 0)
                if ($same) { & $say 'same' } else { & $say 'update' @{ old = $there.version; version = $Msi.version } }
            }
        }
        & $say 'group' @{ count = $devices }
        Confirm-TypedPhrase -Name 'app_put' | Out-Null
        if (-not $same) {
            Write-AppStep -Step 'uploading'
            $id = $(if ($null -eq $there) { $Clients.apps.Create((New-AppBody -Msi $Msi)) } else { $there.id })
            $content = Send-AppContent -Clients $Clients -Id $id -Msi $Msi
            $Clients.apps.Update($id, (New-AppBody -Msi $Msi -Content $content))   # content, version and detection rule in one step
        } else { $id = $there.id }
        for ($waited = 0; ; $waited += [int] $rules.waits.poll_seconds) {
            $now = Get-AppFacts -App $Clients.apps.Get($id)
            if ($now.published -and $now.complete -and $now.version -ceq $Msi.version) { break }
            if ($waited -ge 60 * [int] $rules.waits.publish_minutes) { throw (New-AppRefusal 'app-publish-late' 'publish_late' @{ minutes = $rules.waits.publish_minutes }) }
            $Clients.clock.Sleep([int] $rules.waits.poll_seconds)
        }
        Write-AppStep -Step 'assigning'
        Set-AppAssignment -Clients $Clients -Id $id -GroupId $groupId -Intent ([string] $rules.app.intent)
        & $say 'assigned'
    } finally { $lock.Dispose() }
    $first = $null
    try { $first = [string] $Clients.arm.ReadInstalledVersion($vmId, $Msi.upgrade_code) } catch { Write-StampLog "app: $(Get-ReadFailure -ErrorRecord $_)" }
    if ($first -cne $Msi.version) {
        Invoke-AppRestart -Clients $Clients -VmId $vmId
        Write-AppStep -Step 'installing'
        Wait-AppOnDesktop -Clients $Clients -VmId $vmId -UpgradeCode $Msi.upgrade_code -Want $Msi.version -Late 'app-installed-late' -LateText 'installed_late'
    }
    & $say 'installed' @{ name = $Msi.name; version = $Msi.version }
}

function Uninstall-StampApp {
    # stamp app -Remove: the assignment becomes "uninstall" first; the app leaves Intune only when the desktop says that the
    # program is gone, because deleting it before that would leave the program where it is.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [AllowNull()] $Current, [AllowNull()] $Msi, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir)
    $rules = Get-AppRules
    $groupId = Get-RequiredValue -V $V -Key 'device_group_id'
    $lock = Lock-StateAccount -Account $Account -StateDir $StateDir
    try {
        $ours = @(Get-StampApps -Apps $Clients.apps | ForEach-Object { Get-AppFacts -App $_ })
        if ($null -ne $Msi) { $ours = @($ours | Where-Object { $_.upgrade_code -ieq $Msi.upgrade_code }) }
        if ($ours.Count -eq 0) { Write-StampLog ([string] $rules.lines.none); return }
        if ($ours.Count -gt 1) { throw (New-AppRefusal 'app-which' 'which' @{ count = $ours.Count }) }
        $app = $ours[0]
        $null = Get-AppAssignment -Apps $Clients.apps -Id $app.id -GroupId $groupId
        $vmId = Assert-AppDesktop -Clients $Clients -V $V -Current $Current
        Write-StampLog "app: $($app.name) $($app.version)"
        # Intune takes away the version it knows. Another one that is still there would stay for ever: refused, before the question.
        $here = $(if (Test-Guid $app.upgrade_code) { [string] $Clients.arm.ReadInstalledVersion($vmId, $app.upgrade_code) } else { [string] $rules.look.none })
        if ($here -cne [string] $rules.look.none -and $here -cne $app.version) { throw (New-AppRefusal 'app-remove-old' 'remove_old' @{ old = $here; version = $app.version }) }
        Confirm-TypedPhrase -Name 'app_remove' | Out-Null
        if ($app.published) { Set-AppAssignment -Clients $Clients -Id $app.id -GroupId $groupId -Intent ([string] $rules.app.uninstall_intent) }
    } finally { $lock.Dispose() }
    if (Test-Guid $app.upgrade_code) {
        # Also when it was not there a moment ago: an install that was on its way may just have ended.
        if ($here -cne [string] $rules.look.none) { Invoke-AppRestart -Clients $Clients -VmId $vmId }
        Write-AppStep -Step 'removing'
        Wait-AppOnDesktop -Clients $Clients -VmId $vmId -UpgradeCode $app.upgrade_code -Want ([string] $rules.look.none) -Late 'app-removed-late' -LateText 'removed_late'
    }
    $Clients.apps.Delete($app.id)
    Write-StampLog (Format-AppText -Text ([string] $rules.lines.removed) -With @{ name = $app.name })
}

function Show-StampApp {
    # stamp app without arguments: reads only. Each program of the stamp, as Intune holds it and as the desktop has it.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [AllowNull()] $Current)
    $rules = Get-AppRules
    $ours = @(Get-StampApps -Apps $Clients.apps | ForEach-Object { Get-AppFacts -App $_ })
    if ($ours.Count -eq 0) { Write-StampLog ([string] $rules.lines.none); return }
    $vmId = $null
    try { $vmId = Assert-AppDesktop -Clients $Clients -V $V -Current $Current }
    catch { if (-not ($_.Exception -is [StampRefusal]) -or [string] $_.Exception.Reason -cne 'app-desktop-off') { throw }; Write-StampLog ([string] $rules.lines.desktop_off) }
    $groupId = Get-RequiredValue -V $V -Key 'device_group_id'
    foreach ($app in $ours) {
        $intent = Get-AppAssignment -Apps $Clients.apps -Id $app.id -GroupId $groupId
        $got = $(if ($null -eq $vmId) { 'not read' } else { [string] $Clients.arm.ReadInstalledVersion($vmId, $app.upgrade_code) })
        Write-StampLog "app: $($app.name): in Intune $($app.version) ($intent$(if (-not $app.published) { ', not published yet' })); on the desktop: $got"
        if ($null -ne $vmId -and $got -cne $app.version -and $got -cne [string] $rules.look.none) { Write-StampLog (Format-AppText -Text ([string] $rules.lines.on_the_way) -With @{ old = $got; version = $app.version }) }
        Write-StampLog "app: id $($app.id), changed $($app.changed), device group $groupId"
    }
}

function Remove-StampAppsForUndo {
    # stamp undo, before the desktop goes: every program of the stamp out of Intune. The device group stays, so one that stayed
    # assigned would land on the next desktop.
    param([Parameter(Mandatory)] $Apps, [Parameter(Mandatory)][string] $GroupId)
    $ours = @(Get-StampApps -Apps $Apps)
    foreach ($a in $ours) {
        $id = [string] (Get-ReadbackField -Object $a -Name 'id')
        try { $null = Get-AppAssignment -Apps $Apps -Id $id -GroupId $GroupId }
        catch { if (-not ($_.Exception -is [StampRefusal]) -or [string] $_.Exception.Reason -cne 'app-assignment-foreign') { throw }; Write-StampLog (Format-AppText -Text ([string] (Get-AppRules).lines.undo_elsewhere) -With @{ name = [string] (Get-ReadbackField -Object $a -Name 'displayName') }) }
        $Apps.Delete($id)
    }
    if ($ours.Count -gt 0) { Write-StampLog (Format-AppText -Text ([string] (Get-AppRules).lines.undo) -With @{ count = $ours.Count }) }
}

function Invoke-StampApp {
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [AllowNull()] $Current, [AllowEmptyString()][string] $MsiPath, [AllowEmptyString()][string] $Sha256, [switch] $Remove, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $StateDir)
    if ([bool] $MsiPath -ne [bool] $Sha256) { throw (New-AppRefusal 'app-arguments' 'arguments') }
    $msi = $(if ($MsiPath) { Read-AppMsi -Reader $Clients.msi -Path $MsiPath -Sha256 $Sha256 } else { $null })
    # The account and the tenant are the operator's, checked like in every verb that changes something, before any change.
    Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $Clients.bootstrap) -V $V | Out-Null
    $tenant = Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $Clients.bootstrap) -TenantId ([string] $V['tenant_id'])
    if ($Remove) { Uninstall-StampApp -Clients $Clients -V $V -Current $Current -Msi $msi -Account $Account -StateDir $StateDir }
    elseif ($null -ne $msi) { Install-StampApp -Clients $Clients -V $V -Current $Current -Msi $msi -Account $Account -StateDir $StateDir }
    else { Show-StampApp -Clients $Clients -V $V -Current $Current }
    return $tenant.tenant_id
}
