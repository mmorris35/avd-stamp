# Values-file directory rule (J2-2): a directory the stamp writes (state_dir) must resolve outside the repo working tree. The
# singleton prior records live in the state storage account (lib/Singletons.ps1, J6); J11 dropped the old local records key.
Set-StrictMode -Version Latest

function Resolve-PriorRecordsDir {
    # The directory comes from the values file and must resolve OUTSIDE the repo working tree [J2-2].
    param([Parameter(Mandatory)][string] $Dir, [string] $RepoRoot = (Get-RepoRoot))
    $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine((Get-Location).Path, $Dir))
    $repo = [System.IO.Path]::GetFullPath($RepoRoot)
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $repoPrefix = $repo.TrimEnd($sep) + $sep
    $cmp = if ($IsWindows -or $IsMacOS) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    if ($full.TrimEnd($sep).Equals($repo.TrimEnd($sep), $cmp) -or $full.StartsWith($repoPrefix, $cmp)) {
        throw (New-Refusal 'prior-dir-inside-repo' "refused: the values directory '$Dir' resolves inside the repository working tree ($repo); the stamp's state never lives in the repo")
    }
    return $full
}
