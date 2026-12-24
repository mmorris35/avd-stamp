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
    # The copy beside the values file holds the same tenant ids, so it gets the same access rights as the original: the
    # Windows access list (owner and rules), or the Unix mode bits. Copy-Item alone gives a new file the folder's rights.
    param([Parameter(Mandatory)][string] $From, [Parameter(Mandatory)][string] $To)
    if ($IsWindows) { Set-Acl -LiteralPath $To -AclObject (Get-Acl -LiteralPath $From) }
    else { [System.IO.File]::SetUnixFileMode($To, [System.IO.File]::GetUnixFileMode($From)) }
}

function Set-ValuesFileSigner {
    <#
      .SYNOPSIS
      stamp key, step 4: writes EXACTLY the two keys 'signer' and 'signer_thumbprint' into the operator's values file, and
      may overwrite them (Save-ValuesFileIds never overwrites, on purpose; this is the one function that may, and only these
      two). The file as it was is kept beside it as <name>.bak with the SAME access rights as the original (it holds the
      same tenant ids). The new file is read back and compared: every other key is what it was, the two are the new values.
      Anything that fails throws, and the caller leaves the old key in use. Returns @{ copy } (the path of the copy).
    #>
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Signer, [Parameter(Mandatory)][string] $Thumbprint)
    if ($Signer -cnotmatch '^[a-z]+$') { throw "refused: values-signer-shape: '$Signer' is not a signer name" }
    if ($Thumbprint -notmatch '^[0-9A-Fa-f]{40}$') { throw "refused: values-thumbprint-shape: not a certificate thumbprint" }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding utf8
    $doc = $raw | ConvertFrom-Json -Depth 32   # an object, so the key order stays
    $before = $raw | ConvertFrom-Json -AsHashtable -Depth 32
    foreach ($pair in @(@('signer', $Signer), @('signer_thumbprint', $Thumbprint.ToUpperInvariant()))) {
        # A key that is there keeps its place in the file; one that is missing goes to the end.
        if ($doc.PSObject.Properties[$pair[0]]) { $doc.($pair[0]) = $pair[1] } else { $doc | Add-Member -NotePropertyName $pair[0] -NotePropertyValue $pair[1] }
    }
    $copy = "$Path.bak"
    Copy-Item -LiteralPath $Path -Destination $copy -Force
    Copy-FileAccessRights -From $Path -To $copy
    $new = "$Path.new"
    [System.IO.File]::WriteAllText($new, (($doc | ConvertTo-Json -Depth 32) + "`n"), [System.Text.UTF8Encoding]::new($false))
    Copy-FileAccessRights -From $Path -To $new
    # Read back BEFORE it takes the original's place: two keys changed, nothing else.
    $after = Get-Content -LiteralPath $new -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable -Depth 32
    $problem = $null
    if ([string] $after['signer'] -cne $Signer -or [string] $after['signer_thumbprint'] -cne $Thumbprint.ToUpperInvariant()) { $problem = 'the two keys were not written' }
    foreach ($k in @(@($before.Keys) + @($after.Keys) | Sort-Object -Unique)) {
        if ($k -in 'signer', 'signer_thumbprint') { continue }
        if (-not $before.ContainsKey($k) -or -not $after.ContainsKey($k) -or (ConvertTo-Json -InputObject $before[$k] -Depth 32 -Compress) -cne (ConvertTo-Json -InputObject $after[$k] -Depth 32 -Compress)) { $problem = "the key '$k' would change" }
    }
    if ($problem) { Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue; throw "refused: values-readback: $problem; the values file was left as it is" }
    Move-Item -LiteralPath $new -Destination $Path -Force
    return [ordered]@{ copy = $copy }
}

function Update-ValuesFile {
    # Save-ValuesFileIds with its log lines. The ids are already printed, so a file that cannot be written is a warning, not a failure.
    param([Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Ids)
    try { $r = Save-ValuesFileIds -Path ([string] $V.values_path) -Ids $Ids }
    catch { Write-StampLog "WARNING: the values file could not be written ($($_.Exception.Message)); copy the ids above into it by hand"; return }
    foreach ($k in $r.differs) { Write-StampLog "WARNING: values file: $k holds another id than the one above; it was left as it is. Fix it before stamp plan" }
    Write-StampLog "values file: $(if ($r.written.Count -gt 0) { "$($r.written -join ', ') written into it (the file as it was: .bak beside it)" } else { 'nothing to write' })"
}
