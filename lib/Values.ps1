# The run's values file: the operator's private per-run inputs. Never committed (.gitignore: *.tfvars.json, .stamp/).
Set-StrictMode -Version Latest

function Get-StampValues {
    # Loads the values file and checks profile and mode against data/profiles.json (rule 8: finite values are data).
    param([Parameter(Mandatory)][string] $Path)
    $values = Read-JsonFile $Path
    $profiles = Get-StampData 'profiles'
    $allowedProfiles = @($profiles.profiles.Keys)
    $allowedModes = @($profiles.modes)

    foreach ($key in 'profile', 'mode', 'prior_records_dir', 'state_dir', 'state_storage_account') {
        if (-not $values.ContainsKey($key) -or [string]::IsNullOrWhiteSpace([string] $values[$key])) {
            throw (New-Refusal 'values-missing-key' "values file $Path has no '$key' (design section 15.3: the profile is required)")
        }
    }
    if ($values.profile -cnotin $allowedProfiles) {
        throw (New-Refusal 'profile-not-allowed' "profile '$($values.profile)' is not one of: $($allowedProfiles -join ', ') (data/profiles.json)")
    }
    if ($values.mode -cnotin $allowedModes) {
        throw (New-Refusal 'mode-not-allowed' "mode '$($values.mode)' is not one of: $($allowedModes -join ', ') (data/profiles.json)")
    }
    $values['values_path'] = (Resolve-Path -LiteralPath $Path).Path
    return $values
}

function Get-ProfileSettings {
    # Returns the profile's row from data/profiles.json. The signer list in the row is J3's to read; J2 uses undo_extra_phrase only.
    param([Parameter(Mandatory)][string] $ProfileName)
    $profiles = Get-StampData 'profiles'
    if (-not $profiles.profiles.ContainsKey($ProfileName)) {
        throw (New-Refusal 'profile-not-allowed' "profile '$ProfileName' is not in data/profiles.json")
    }
    return $profiles.profiles[$ProfileName]
}

function Save-ValuesFileIds {
    <#
      .SYNOPSIS
      Writes the ids a verb created or found into the operator's values file, so nobody copies them by hand. Only a key that
      is absent or blank is written; a key that already holds another value is left alone and reported. The file as it was is
      kept beside it as <name>.bak. Returns @{ written; differs } (key names).
    #>
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)] $Ids)
    $doc = Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -Depth 32   # an object, so the key order stays
    $written = @(); $differs = @()
    foreach ($k in @($Ids.Keys)) {
        $have = if ($doc.PSObject.Properties[$k]) { [string] $doc.$k } else { '' }
        if ([string]::IsNullOrWhiteSpace($have)) { $doc | Add-Member -NotePropertyName $k -NotePropertyValue ([string] $Ids[$k]) -Force; $written += $k }
        elseif ($have -ine [string] $Ids[$k]) { $differs += $k }
    }
    if ($written.Count -gt 0) {
        Copy-Item -LiteralPath $Path -Destination "$Path.bak" -Force
        [System.IO.File]::WriteAllText("$Path.new", (($doc | ConvertTo-Json -Depth 32) + "`n"), [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath "$Path.new" -Destination $Path -Force
    }
    return [ordered]@{ written = $written; differs = $differs }
}

function Copy-FileAccessRights {
    <#
      .SYNOPSIS
      The copy beside the values file holds the same tenant ids, so it gets the same ACCESS RULES as the original: on Windows
      the discretionary access list with its protection from inheritance, on Unix the mode bits. Never the owner, the group
      or the audit rules: a file's owner can be one this user may not set (a values file made in an elevated window belongs to
      Administrators), and Set-Acl with a whole Get-Acl then fails for good. A new FileSecurity that is given the access
      section only is written with the access section only (.NET FileSystemSecurity persists the sections that changed).
      Copy-Item alone gives a new file the folder's rights.
    #>
    param([Parameter(Mandatory)][string] $From, [Parameter(Mandatory)][string] $To)
    if ($IsWindows) {
        $access = [System.Security.AccessControl.AccessControlSections]::Access
        $sddl = [System.IO.FileSystemAclExtensions]::GetAccessControl([System.IO.FileInfo]::new($From), $access).GetSecurityDescriptorSddlForm($access)
        $rules = [System.Security.AccessControl.FileSecurity]::new()
        $rules.SetSecurityDescriptorSddlForm($sddl, $access)
        [System.IO.FileSystemAclExtensions]::SetAccessControl([System.IO.FileInfo]::new($To), $rules)
    }
    else { [System.IO.File]::SetUnixFileMode($To, [System.IO.File]::GetUnixFileMode($From)) }
}

function New-FileWithAccessOf {
    # Create, set the access rules, THEN write: the content never lies in a file that still has the folder's rights. A file
    # of that name that is there already is removed first, so that its content does not wait under its old rights either.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $AccessFrom, [Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)
    if (Test-Path -LiteralPath $Path -PathType Leaf) { Remove-Item -LiteralPath $Path -Force }
    [System.IO.File]::WriteAllBytes($Path, [byte[]]::new(0))
    Copy-FileAccessRights -From $AccessFrom -To $Path
    [System.IO.File]::WriteAllBytes($Path, $Bytes)
}

function Set-ValuesFileKeys {
    <#
      .SYNOPSIS
      The ONE function that overwrites keys of the operator's values file (Save-ValuesFileIds never overwrites, on purpose):
      exactly the named ones, each as text. The file as it was is kept beside it as <name>.bak with the SAME access rules as
      the original (it holds the same tenant ids). The new file is read back and compared before it takes the original's
      place: every other key is what it was, the named ones are the new values. When the file holds all the values already
      (a run that stopped after this and is run again), NOTHING is written: a copy made then would be a copy of the new
      file, and the file as it was would be gone. Anything that fails throws. Returns @{ copy (the path of the copy); changed }.
    #>
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][System.Collections.IDictionary] $Keys)
    $original = [System.IO.File]::ReadAllBytes($Path)
    $raw = [System.Text.UTF8Encoding]::new($false).GetString($original)
    $doc = $raw | ConvertFrom-Json -Depth 32   # an object, so the key order stays
    $before = $raw | ConvertFrom-Json -AsHashtable -Depth 32
    $names = @($Keys.Keys | ForEach-Object { [string] $_ })
    $copy = "$Path.bak"
    if (@($names | Where-Object { -not $before.ContainsKey($_) -or [string] $before[$_] -cne [string] $Keys[$_] }).Count -eq 0) { return [ordered]@{ copy = $copy; changed = $false } }
    foreach ($k in $names) {
        # A key that is there keeps its place in the file; one that is missing goes to the end.
        if ($doc.PSObject.Properties[$k]) { $doc.$k = [string] $Keys[$k] } else { $doc | Add-Member -NotePropertyName $k -NotePropertyValue ([string] $Keys[$k]) }
    }
    New-FileWithAccessOf -Path $copy -AccessFrom $Path -Bytes $original
    $new = "$Path.new"
    New-FileWithAccessOf -Path $new -AccessFrom $Path -Bytes ([System.Text.UTF8Encoding]::new($false).GetBytes((($doc | ConvertTo-Json -Depth 32) + "`n")))
    $after = Get-Content -LiteralPath $new -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable -Depth 32
    $problem = $null
    foreach ($k in @(@($before.Keys) + @($after.Keys) + $names | Sort-Object -Unique)) {
        if ($k -cin $names) { if (-not $after.ContainsKey($k) -or [string] $after[$k] -cne [string] $Keys[$k]) { $problem = "the key '$k' was not written" }; continue }
        if (-not $before.ContainsKey($k) -or -not $after.ContainsKey($k) -or (ConvertTo-Json -InputObject $before[$k] -Depth 32 -Compress) -cne (ConvertTo-Json -InputObject $after[$k] -Depth 32 -Compress)) { $problem = "the key '$k' would change" }
    }
    if ($problem) { Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue; throw "refused: values-readback: $problem; the values file was left as it is" }
    Move-Item -LiteralPath $new -Destination $Path -Force
    return [ordered]@{ copy = $copy; changed = $true }
}

function Set-ValuesFileSigner {
    # stamp key, step 4: EXACTLY the two keys 'signer' and 'signer_thumbprint', checked for their shape, through the one writer.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Signer, [Parameter(Mandatory)][string] $Thumbprint)
    if ($Signer -cnotmatch '^[a-z]+$') { throw "refused: values-signer-shape: '$Signer' is not a signer name" }
    if ($Thumbprint -notmatch '^[0-9A-Fa-f]{40}$') { throw "refused: values-thumbprint-shape: not a certificate thumbprint" }
    return (Set-ValuesFileKeys -Path $Path -Keys ([ordered]@{ signer = $Signer; signer_thumbprint = $Thumbprint.ToUpperInvariant() }))
}

function Update-ValuesFile {
    # Save-ValuesFileIds with its log lines. The ids are already printed, so a file that cannot be written is a warning, not a failure.
    param([Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Ids)
    try { $r = Save-ValuesFileIds -Path ([string] $V.values_path) -Ids $Ids }
    catch { Write-StampLog "WARNING: the values file could not be written ($($_.Exception.Message)); copy the ids above into it by hand"; return }
    foreach ($k in $r.differs) { Write-StampLog "WARNING: values file: $k holds another id than the one above; it was left as it is. Fix it before stamp plan" }
    Write-StampLog "values file: $(if ($r.written.Count -gt 0) { "$($r.written -join ', ') written into it (the file as it was: .bak beside it)" } else { 'nothing to write' })"
}
