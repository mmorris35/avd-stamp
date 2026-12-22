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
