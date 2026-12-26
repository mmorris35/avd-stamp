# Values-file directory rule (J2-2): a directory the stamp writes must resolve outside the repo working tree. The
# singleton prior records themselves live in the state storage account (lib/Singletons.ps1, J6); there is one record path.
Set-StrictMode -Version Latest

function Resolve-PriorRecordsDir {
    # The directory comes from the values file and must resolve OUTSIDE the repo working tree [J2-2].
    param([Parameter(Mandatory)][string] $Dir, [string] $RepoRoot = (Get-RepoRoot))
    $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine((Get-Location).Path, $Dir))
    $repo = [System.IO.Path]::GetFullPath($RepoRoot)
    if (Test-PathInside -Path $full -Folder $repo) {
        throw (New-Refusal 'prior-dir-inside-repo' "refused: prior_records_dir '$Dir' resolves inside the repository working tree ($repo); prior records never live in the repo")
    }
    return $full
}
