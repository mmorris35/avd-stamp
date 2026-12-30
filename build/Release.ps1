# A release (data/folder.json release): what the release workflow does, as functions with tests of their own
# (tests/release), so that .github/workflows/release.yml only calls build/New-StampRelease.ps1. Three things: whether this
# run may make a release at all (Get-StampReleasePlan: the tag, the version, the branch); the files of a release and their
# SHA256SUMS; and the DRAFT on GitHub (Find-StampRelease, New-StampReleaseDraft), through the one transport
# (lib/clients/Http.ps1), with the token of the one step that has it. A release that is there is never written over, and
# nothing here publishes: a person does (docs/release-checklist.md).
# Needs lib/Common.ps1 and lib/clients/Http.ps1 loaded.
Set-StrictMode -Version Latest

function Get-StampReleasePlan {
    # Whether this run may go on, and whether it publishes. -By, -RefType and -RefName are what GitHub says started the
    # run (github.event_name, github.ref_type, github.ref_name); they reach this function as text, never as code.
    # A tag (event push): the tag is exactly data's tag with data/version.json's version, the version is one Windows
    # Installer can hold (data/folder.json build.version_pattern, the one the MSI's build reads), the tag names the commit
    # that is checked out, and that commit is on the branch: publish is true. By hand (workflow_dispatch): the branch
    # itself, at its own head: publish is false, the run makes and tests everything and then nothing.
    # Refusals: release-version, release-event, release-tag-version, release-tag-commit, release-not-on-main, release-not-main.
    param([Parameter(Mandatory)][string] $Repo, [AllowEmptyString()][string] $By, [AllowEmptyString()][string] $RefType, [AllowEmptyString()][string] $RefName)
    $all = Get-StampData 'folder'
    $rules = $all.release
    $branch = [string] $rules.branch
    $version = [string] (Read-JsonFile (Join-Path $Repo 'data' 'version.json')).version
    if ($version -cnotmatch [string] $all.build.version_pattern) { throw (New-Refusal 'release-version' 'refused: release-version: data/version.json does not hold three numbers that Windows Installer takes (at most 255.255.65535). Nothing was made') }
    $head = [string] (& git -C $Repo rev-parse --verify 'HEAD^{commit}' 2>$null)
    if ($LASTEXITCODE -ne 0 -or $head -cnotmatch [string] $all.build.commit_pattern) { throw (New-Refusal 'folder-no-clone' "refused: folder-no-clone: git names no commit for $Repo") }
    $main = [string] (& git -C $Repo rev-parse --verify "refs/remotes/$([string] $rules.remote)/$branch^{commit}" 2>$null)
    if ($LASTEXITCODE -ne 0) { throw (New-Refusal 'release-not-on-main' "refused: release-not-on-main: this clone does not know the branch $branch of $($rules.remote), so nobody can say whether the commit is on it. Nothing was made") }
    $tag = ([string] $rules.tag).Replace('{version}', $version)
    $publish = $false
    switch -CaseSensitive ($By) {
        'push' {
            if ($RefType -cne 'tag') { throw (New-Refusal 'release-event' 'refused: release-event: a release is made from a tag, or tried by hand from the branch; this run was started by neither. Nothing was made') }
            if ($RefName -cne $tag) { throw (New-Refusal 'release-tag-version' "refused: release-tag-version: the tag is not $tag, and data/version.json says $version. The tag and the version say the same, or nothing is made") }
            $tagged = [string] (& git -C $Repo rev-parse --verify "refs/tags/$tag^{commit}" 2>$null)
            if ($LASTEXITCODE -ne 0 -or $tagged -cne $head) { throw (New-Refusal 'release-tag-commit' "refused: release-tag-commit: the tag $tag does not name the commit that is checked out ($head). Nothing was made") }
            $null = & git -C $Repo merge-base --is-ancestor $head $main 2>&1
            if ($LASTEXITCODE -ne 0) { throw (New-Refusal 'release-not-on-main' "refused: release-not-on-main: the commit of the tag $tag ($head) is not on the branch $branch. A release is made only from what was merged. Nothing was made") }
            $publish = $true
        }
        'workflow_dispatch' {
            if ($RefType -cne 'branch' -or $RefName -cne $branch -or $head -cne $main) { throw (New-Refusal 'release-not-main' "refused: release-not-main: a run by hand is from the branch $branch only, at its own head. Nothing was made") }
        }
        default { throw (New-Refusal 'release-event' 'refused: release-event: a release is made from a tag, or tried by hand from the branch; this run was started by neither. Nothing was made') }
    }
    return [ordered]@{ publish = $publish; tag = $tag; version = $version; commit = $head }
}

function Save-StampReleaseFiles {
    # The files of a release, into a folder that is not there or is empty: the MSI that the tests have just used, and the
    # list of contents of the folder it was made from, under the name data gives it beside the MSI. Nothing else.
    # -Sha256: what build/New-StampInstaller.ps1 said of the MSI when it was made; another sum now is refused
    # (release-msi-changed): the MSI that is handed on is the one that was built.
    param([Parameter(Mandatory)][string] $Msi, [Parameter(Mandatory)][string] $Sha256, [Parameter(Mandatory)][string] $Folder, [Parameter(Mandatory)][string] $Version, [Parameter(Mandatory)][string] $To)
    $all = Get-StampData 'folder'
    if ((Test-Path -LiteralPath $To) -and @(Get-ChildItem -LiteralPath $To -Force).Count -gt 0) { throw (New-Refusal 'folder-not-empty' "refused: folder-not-empty: $To is not empty; the files of a release go into an empty folder") }
    $contents = Join-Path $Folder ([string] $all.parts.licences) ([string] $all.licences.contents)
    foreach ($f in $Msi, $contents) { if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw (New-Refusal 'folder-file-missing' "refused: folder-file-missing: $f is not there, so it can't be a file of the release") } }
    $now = Get-FileSha256 -Path $Msi
    if ($now -cne $Sha256) { throw (New-Refusal 'release-msi-changed' "refused: release-msi-changed: $(Split-Path -Leaf $Msi) has sha256 $now, and it had $Sha256 when it was made. Nothing was kept") }
    $null = [System.IO.Directory]::CreateDirectory($To)
    [System.IO.File]::Copy($Msi, (Join-Path $To (Split-Path -Leaf $Msi)), $false)
    [System.IO.File]::Copy($contents, (Join-Path $To ([string] $all.release.contents).Replace('{version}', $Version)), $false)
}

function Get-StampReleaseSumsText {
    # The text of SHA256SUMS for a folder: one line for each file but itself, "<sha256>  <name>", by name, as sha256sum -c
    # reads it. A folder inside it is refused: a release is files.
    param([Parameter(Mandatory)][string] $Folder)
    $sums = [string] (Get-StampData 'folder').release.sums
    if (@(Get-ChildItem -LiteralPath $Folder -Force -Directory).Count -gt 0) { throw (New-Refusal 'release-sums' "refused: release-sums: $Folder holds a folder; a release is files only") }
    $names = [string[]] @(Get-ChildItem -LiteralPath $Folder -Force -File | Where-Object { $_.Name -cne $sums } | ForEach-Object Name)
    if ($names.Count -eq 0) { throw (New-Refusal 'release-sums' "refused: release-sums: $Folder holds no file of a release") }
    [array]::Sort($names, [System.StringComparer]::Ordinal)
    return (@($names | ForEach-Object { "$(Get-FileSha256 -Path (Join-Path $Folder $_))  $_" }) -join "`n") + "`n"
}

function Write-StampReleaseSums {
    # Writes SHA256SUMS into the folder; returns its text.
    param([Parameter(Mandatory)][string] $Folder)
    $text = Get-StampReleaseSumsText -Folder $Folder
    [System.IO.File]::WriteAllText((Join-Path $Folder ([string] (Get-StampData 'folder').release.sums)), $text, [System.Text.UTF8Encoding]::new($false))
    return $text
}

function Assert-StampReleaseSums {
    # The files of the folder are still what its SHA256SUMS says, every one and no other; else release-sums.
    param([Parameter(Mandatory)][string] $Folder)
    $path = Join-Path $Folder ([string] (Get-StampData 'folder').release.sums)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw (New-Refusal 'release-sums' "refused: release-sums: $Folder has no SHA256SUMS. Nothing was sent") }
    if ([System.IO.File]::ReadAllText($path) -cne (Get-StampReleaseSumsText -Folder $Folder)) { throw (New-Refusal 'release-sums' "refused: release-sums: the files in $Folder are not what its SHA256SUMS says. Nothing was sent") }
}

function New-StampReleaseClient {
    # The transport's client for GitHub with the token of the one workflow step that has it. The token is handed to the
    # transport for each request and is never written anywhere. -Transport: a test's scripted answers.
    param([Parameter(Mandatory)][string] $Token, [scriptblock] $Transport)
    $held = $Token   # in the closure below, and in no property that could be printed
    $provider = [pscustomobject]@{ name = 'release' }
    $provider | Add-Member -MemberType ScriptMethod -Name Get -Value { param([string] $Resource) $null = $Resource; return $held }.GetNewClosure()
    return (New-LiveTransportClient -TokenProvider $provider -Transport $Transport)
}

function Get-StampReleaseHeaders {
    $r = (Get-LiveClientRules).releases
    return @{ 'Accept' = [string] $r.accept; ([string] $r.api_version_header) = [string] $r.api_version }
}

function Find-StampRelease {
    # Every release AND every draft of this repository whose tag is -Tag (capitals do not count: better one refusal too
    # many). A draft is found only in the list, and only with a token that may write
    # (https://docs.github.com/en/rest/releases/releases#list-releases); the address of one tag never names a draft.
    # Page after page until one is not full; more than data's max_pages is refused (release-list-cap), and so is an answer
    # that is no list of releases (response-shape). Any answer but a 200 is the transport's refusal. Callers wrap in @().
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Tag)
    $rules = (Get-StampData 'folder').release
    $repository = [string] (Get-LiveClientRules).releases.repository
    for ($page = 1; ; $page++) {
        if ($page -gt [int] $rules.max_pages) { throw (New-Refusal 'release-list-cap' "refused: release-list-cap: this repository has more than $([int] $rules.max_pages * [int] $rules.per_page) releases and drafts, more than the look reads. Nothing was made") }
        $url = ([string] $rules.list).Replace('{repository}', $repository).Replace('{per_page}', [string] [int] $rules.per_page).Replace('{page}', [string] $page)
        $request = New-LiveRequest -Method 'GET' -Url $url -Headers (Get-StampReleaseHeaders) -Resource 'github' -What 'the list of releases and drafts'
        $response = Send-LiveRequest -Client $Client -Request $request
        try { $answer = [string] $response.body | ConvertFrom-Json -Depth 32 -NoEnumerate } catch { throw (New-Refusal 'response-not-json' "refused: $($request.what) returned a body that is not JSON") }
        if ($answer -isnot [array]) { throw (New-Refusal 'response-shape' "refused: $($request.what) returned no list") }
        foreach ($row in $answer) {
            if (-not (Test-LiveField $row 'tag_name') -or (Get-LiveField $row 'tag_name') -isnot [string]) { throw (New-Refusal 'response-shape' "refused: $($request.what) returned a row without a tag") }
            if ([string] (Get-LiveField $row 'tag_name') -ieq $Tag) { $row }
        }
        if ($answer.Count -lt [int] $rules.per_page) { break }
    }
}

function New-StampReleaseDraft {
    # Makes the DRAFT of the tag with the files of -Folder, and returns its number. First the folder is held against its
    # own SHA256SUMS; then the look: a release or a draft of that tag that is there already is refused (release-exists)
    # and nothing is written over or added to. Then one POST that says draft, and one upload for each file, to an address
    # built from data and the draft's number, never one taken from the answer. An answer that is not a draft is refused
    # (release-not-draft). Nothing here publishes.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $Tag, [Parameter(Mandatory)][string] $Version, [Parameter(Mandatory)][string] $Folder)
    $rules = (Get-StampData 'folder').release
    $repository = [string] (Get-LiveClientRules).releases.repository
    Assert-StampReleaseSums -Folder $Folder
    $there = @(Find-StampRelease -Client $Client -Tag $Tag)
    if ($there.Count -gt 0) { throw (New-Refusal 'release-exists' "refused: release-exists: a release or a draft of the tag $Tag is there already ($($there.Count)). It is never written over, and nothing was sent. A person looks at it and, if it is to be made again, deletes it first") }
    $body = [ordered]@{ tag_name = $Tag; name = ([string] $rules.title).Replace('{version}', $Version); body = [string] $rules.words; draft = $true; prerelease = $false } | ConvertTo-Json
    $create = New-LiveRequest -Method 'POST' -Url ([string] $rules.create).Replace('{repository}', $repository) -Headers (Get-StampReleaseHeaders) -Body $body -Resource 'github' -What 'the draft release'
    $made = Invoke-LiveJson -Client $Client -Request $create
    $id = Get-LiveField $made 'id'
    if ($id -isnot [long] -and $id -isnot [int]) { throw (New-Refusal 'response-shape' 'refused: the draft release came back without its number') }
    if ((Get-LiveField $made 'draft') -isnot [bool] -or -not [bool] (Get-LiveField $made 'draft')) { throw (New-Refusal 'release-not-draft' "refused: release-not-draft: GitHub's answer does not say that release $id is a draft. No file was sent. A person looks at it now") }
    foreach ($file in @(Get-ChildItem -LiteralPath $Folder -Force -File | Sort-Object Name)) {
        $url = ([string] $rules.upload).Replace('{repository}', $repository).Replace('{id}', [string] [long] $id).Replace('{name}', [uri]::EscapeDataString($file.Name))
        $upload = New-LiveRequest -Method 'POST' -Url $url -Headers (Get-StampReleaseHeaders) -Bytes ([System.IO.File]::ReadAllBytes($file.FullName)) -ContentType 'application/octet-stream' -Resource 'github' -What "the upload of $($file.Name)"
        $null = Send-LiveRequest -Client $Client -Request $upload
    }
    return [long] $id
}
