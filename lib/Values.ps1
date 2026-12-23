# The run's values file: the operator's private per-run inputs. Never committed (.gitignore: *.tfvars.json, .stamp/).
Set-StrictMode -Version Latest

function Get-StampValues {
    # Loads the values file and checks profile and mode against data/profiles.json (rule 8: finite values are data).
    param([Parameter(Mandatory)][string] $Path)
    $values = Read-JsonFile $Path
    $profiles = Get-StampData 'profiles'
    $allowedProfiles = @($profiles.profiles.Keys)
    $allowedModes = @($profiles.modes)

    # J11: the old local prior-records key is gone (the singleton records live in the state storage account; no reader was left).
    foreach ($key in 'profile', 'mode', 'state_dir', 'state_storage_account') {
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

function Update-ValuesFile {
    # Save-ValuesFileIds with its log lines. The ids are already printed, so a file that cannot be written is a warning, not a failure.
    param([Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Ids)
    try { $r = Save-ValuesFileIds -Path ([string] $V.values_path) -Ids $Ids }
    catch { Write-StampLog "WARNING: the values file could not be written ($($_.Exception.Message)); copy the ids above into it by hand"; return }
    foreach ($k in $r.differs) { Write-StampLog "WARNING: values file: $k holds another id than the one above; it was left as it is. Fix it before stamp plan" }
    Write-StampLog "values file: $(if ($r.written.Count -gt 0) { "$($r.written -join ', ') written into it (the file as it was: .bak beside it)" } else { 'nothing to write' })"
}
