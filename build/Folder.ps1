# The folder the installer holds (data/folder.json): what goes into it, from where, and whether a finished folder is
# exactly that. ONE plan (Get-StampFolderPlan) for both: build/New-StampFolder.ps1 lays the folder out from it, and
# Compare-StampFolder holds a folder against it both ways, byte for byte. The MSI around such a folder is made by
# build/Installer.ps1, from the same plan. Signing (Invoke-StampSigning) is switched off in data; the step stands before
# the plan, so that the plan carries the bytes it signed.
# Needs lib/Common.ps1 and lib/clients/Tools.ps1 loaded (the archive's unpacking with its look at every path, the sha256).
Set-StrictMode -Version Latest

function Get-StampFolderCommit {
    # The whole commit of the clone the build stands in, asked of git. Refuses without a clone (an installed copy, an
    # archive), and when a file git knows was changed: the folder would then carry a commit that does not say what is in it.
    param([Parameter(Mandatory)][string] $Repo)
    if (-not (Test-Path -LiteralPath (Join-Path $Repo '.git'))) { throw (New-Refusal 'folder-no-clone' "refused: folder-no-clone: $Repo is no git clone, so the build can't say which commit it lays out. Lay the folder out from a clone") }
    $commit = [string] (& git -C $Repo rev-parse --verify 'HEAD^{commit}' 2>$null)
    if ($LASTEXITCODE -ne 0 -or $commit -cnotmatch [string] (Get-StampData 'folder').build.commit_pattern) { throw (New-Refusal 'folder-no-clone' "refused: folder-no-clone: git names no commit for $Repo") }
    $changed = @(& git -C $Repo status --porcelain --untracked-files=no)
    if ($LASTEXITCODE -ne 0) { throw (New-Refusal 'folder-no-clone' "refused: folder-no-clone: git could not say whether a file of $Repo was changed") }
    if ($changed.Count -gt 0) { throw (New-Refusal 'folder-clone-changed' "refused: folder-clone-changed: $($changed.Count) file(s) of the clone differ from the commit (the first: $(([string] $changed[0]).Trim())). Commit them or put them back, then lay the folder out") }
    return $commit
}

function Export-StampFolderSource {
    # The files of ONE commit, written out by git into a new folder under -Work; returns that folder. Everything of ours in
    # the folder comes from there, and so does the app's source, never from the clone's working folder: that one can hold
    # files git does not know (dotnet publish compiles every .cs under app/, and takes a Directory.Build.props above it)
    # and, on Windows, other line ends than the commit (core.autocrlf), and git calls both unchanged. Refuses a -Work
    # inside the clone: MSBuild and NuGet look for Directory.Build.props, Directory.Packages.props and nuget.config from
    # the project upwards, so one that git does not know in the clone's root would count again.
    param([Parameter(Mandatory)][string] $Repo, [Parameter(Mandatory)][string] $Commit, [Parameter(Mandatory)][string] $Work)
    $Work = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine((Get-Location).Path, $Work))
    if (Test-PathInside -Path $Work -Folder $Repo) { throw (New-Refusal 'folder-work-in-clone' "refused: folder-work-in-clone: $Work lies inside the clone $Repo, where the build would read settings files git does not know. Name a folder outside it, or leave -Work out") }
    $source = Join-Path $Work 'source'
    if (Test-Path -LiteralPath $source) { throw (New-Refusal 'folder-not-empty' "refused: folder-not-empty: $source is there already") }
    $null = [System.IO.Directory]::CreateDirectory($Work)
    $archive = Join-Path $Work 'source.zip'
    $said = (& git -C $Repo -c core.autocrlf=false archive --format=zip "--output=$archive" $Commit 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { throw (New-Refusal 'folder-no-clone' "refused: folder-no-clone: git could not write out the commit $Commit of ${Repo}: $($said.Trim())") }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($archive, $source)
    return $source
}

function Save-StampFolderPowerShell {
    # PowerShell's pinned ZIP in -Cache: fetched from its maker when it is not there, and refused, and deleted, unless it
    # has the size and the sha256 of data. Returns its path. The address is GitHub's, which answers with a redirect to its
    # file store; the stamp's own transport follows none, and this is the build, not the stamp.
    param([Parameter(Mandatory)][string] $Cache)
    $rules = (Get-StampData 'folder').powershell
    $null = [System.IO.Directory]::CreateDirectory($Cache)
    $zip = Join-Path $Cache ("PowerShell-{0}-{1}.zip" -f [string] $rules.version, ([string] $rules.sha256).Substring(0, 12))
    if (-not (Test-Path -LiteralPath $zip -PathType Leaf)) {
        $progress = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
        try { Invoke-WebRequest -Uri ([string] $rules.address) -OutFile $zip -UseBasicParsing } finally { $ProgressPreference = $progress }
    }
    $size = (Get-Item -LiteralPath $zip).Length
    $sha = Get-FileSha256 -Path $zip
    if ($size -ne [long] $rules.size -or $sha -cne [string] $rules.sha256) {
        Remove-Item -LiteralPath $zip -Force
        throw (New-Refusal 'folder-powershell-sha256' "refused: folder-powershell-sha256: PowerShell's archive has $size bytes and sha256 $sha, not the $($rules.size) bytes and $($rules.sha256) of data/folder.json. It was deleted and nothing of it was used")
    }
    return $zip
}

function Get-StampFolderRuntimeArgument {
    # The one argument that names the .NET runtime for restore and for publish: data's property with data's version.
    $rules = (Get-StampData 'folder').app.runtime
    return "-p:$([string] $rules.property)=$([string] $rules.version)"
}

function Assert-StampFolderRuntime {
    # Holds what dotnet restore fetched for the app against data/folder.json app.runtime, BEFORE anything is compiled or
    # published. -Assets is the project.assets.json restore wrote: its downloadDependencies are the packages the SDK
    # fetched beside the lock file's (the runtime, the Windows Desktop runtime, the app host, and on a machine whose SDK
    # does not bring them, the two packs the compiler reads). Every one of them needs a row with its version and the
    # sha256 of its .nupkg as it lies in NuGet's folder, or stands in compiler_only; one without either is refused, and so
    # is another version and another sum. A row that restore did not fetch is refused too, unless the row says why a
    # restore may go without it (not_fetched). Returns one line for each row. Refusals: folder-runtime-no-row,
    # folder-runtime-version, folder-runtime-missing, folder-runtime-sha256.
    # https://learn.microsoft.com/nuget/consume-packages/managing-the-global-packages-and-cache-folders (the .nupkg is kept)
    param([Parameter(Mandatory)][string] $Assets, [Parameter(Mandatory)][string] $Packages, $Rules)
    if ($null -eq $Rules) { $Rules = (Get-StampData 'folder').app.runtime }
    $restored = Read-JsonFile $Assets
    $fetched = [ordered]@{}
    foreach ($framework in @($restored.project.frameworks.Values)) {
        if (-not $framework.Contains('downloadDependencies')) { continue }
        foreach ($d in @($framework.downloadDependencies)) {
            $name = [string] $d.name
            $version = ([string] $d.version).Trim('[', ']', ' ').Split(',')[0].Trim()
            if ($fetched.Contains($name) -and [string] $fetched[$name] -cne $version) { throw (New-Refusal 'folder-runtime-version' "refused: folder-runtime-version: restore fetched $name in two versions, $($fetched[$name]) and $version") }
            $fetched[$name] = $version
        }
    }
    $rows = @($Rules.packages)
    foreach ($name in @($fetched.Keys)) {
        if (@($Rules.compiler_only) -ccontains $name) { continue }
        $row = @($rows | Where-Object { [string] $_.name -ceq $name })
        if ($row.Count -ne 1) { throw (New-Refusal 'folder-runtime-no-row' "refused: folder-runtime-no-row: restore fetched the package $name $($fetched[$name]), and data/folder.json app.runtime has no row for it. Nothing was published. A package that puts a byte into the folder gets a row with its version and sha256") }
        if ([string] $row[0].version -cne [string] $fetched[$name]) { throw (New-Refusal 'folder-runtime-version' "refused: folder-runtime-version: restore fetched $name $($fetched[$name]), and data/folder.json app.runtime says $($row[0].version). Nothing was published") }
    }
    foreach ($row in $rows) {
        $name = [string] $row.name; $version = [string] $row.version
        if (-not $fetched.Contains($name)) {
            if ($row.Contains('not_fetched') -and [string] $row.not_fetched) { "not fetched here: $name $version ($([string] $row.not_fetched))"; continue }
            throw (New-Refusal 'folder-runtime-missing' "refused: folder-runtime-missing: restore did not fetch $name $version, which data/folder.json app.runtime names. Nothing was published")
        }
        $lower = $name.ToLowerInvariant()
        $nupkg = Join-Path $Packages $lower $version "$lower.$version.nupkg"
        if (-not (Test-Path -LiteralPath $nupkg -PathType Leaf)) { throw (New-Refusal 'folder-runtime-missing' "refused: folder-runtime-missing: the package file of $name $version is not in $Packages. Nothing was published") }
        $sha = Get-FileSha256 -Path $nupkg
        if ($sha -cne [string] $row.sha256) { throw (New-Refusal 'folder-runtime-sha256' "refused: folder-runtime-sha256: the package $name $version has sha256 $sha, not the $($row.sha256) of data/folder.json. Nothing was published") }
        "held: $name $version sha256 $sha"
    }
}

function Publish-StampFolderApp {
    # The app, self-contained, warnings as errors, never the twin, into a folder under -Work; nothing is written into
    # app/. Three steps, in this order: dotnet restore with the runtime's version from data (app.runtime); the packages
    # restore fetched held against data (Assert-StampFolderRuntime), before a byte of them is used; dotnet publish
    # --no-restore with the same version. Then the published app must name that version itself. Returns the folder dotnet
    # publish wrote. https://learn.microsoft.com/dotnet/core/project-sdk/msbuild-props#runtimeframeworkversion
    param([Parameter(Mandatory)][string] $Repo, [Parameter(Mandatory)][string] $Work, [string] $Packages)
    $all = Get-StampData 'folder'
    $rules = $all.app
    $project = Join-Path $Repo ([string] $rules.project)
    $out = Join-Path $Work 'published'
    if (Test-Path -LiteralPath $out) { throw (New-Refusal 'folder-not-empty' "refused: folder-not-empty: $out is there already") }
    $artifacts = Join-Path $Work 'artifacts'
    $runtime = Get-StampFolderRuntimeArgument
    Push-Location -LiteralPath (Split-Path -Parent $project)   # app/global.json names the SDK
    try {
        $arguments = @('restore', $project) + @($rules.restore_arguments | ForEach-Object { [string] $_ }) + @($runtime, '--artifacts-path', $artifacts)
        $text = (& dotnet @arguments 2>&1 | Out-String)
        if ($LASTEXITCODE -ne 0) { throw "dotnet restore ended with $LASTEXITCODE`n$text" }
        if (-not $Packages) { $Packages = Get-StampFolderPackages }
        $assets = @(Get-ChildItem -LiteralPath (Join-Path $artifacts 'obj') -Recurse -File -Filter 'project.assets.json')
        if ($assets.Count -ne 1) { throw "dotnet restore wrote $($assets.Count) project.assets.json under $artifacts, not one" }
        foreach ($line in @(Assert-StampFolderRuntime -Assets $assets[0].FullName -Packages $Packages)) { [Console]::Error.WriteLine("runtime: $line") }
        $arguments = @('publish', $project, '--no-restore') + @($rules.arguments | ForEach-Object { [string] $_ }) + @($runtime, '--artifacts-path', $artifacts, '-o', $out)
        $text = (& dotnet @arguments 2>&1 | Out-String); $code = $LASTEXITCODE
    } finally { Pop-Location }
    if ($code -ne 0) { throw "dotnet publish ended with $code`n$text" }
    $config = Read-JsonFile (Join-Path $out ([string] $all.licences.runtime_config))
    foreach ($f in @($config.runtimeOptions.includedFrameworks)) {
        if ([string] $f.version -cne [string] $rules.runtime.version) { throw (New-Refusal 'folder-runtime-version' "refused: folder-runtime-version: the published app names $($f.name) $($f.version), and data/folder.json app.runtime says $($rules.runtime.version)") }
    }
    return $out
}

function Test-StampSigned {
    # Whether a file carries a signature that THIS machine reads as valid: read from the file, never taken from a switch.
    # Only Windows can read one (https://learn.microsoft.com/powershell/module/microsoft.powershell.security/get-authenticodesignature);
    # anywhere else the answer is no. -Certificate: and the signature is that certificate's, by its thumbprint.
    param([Parameter(Mandatory)][string] $Path, [string] $Certificate)
    if (-not $IsWindows -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ([string] $signature.Status -cne 'Valid') { return $false }
    return (-not $Certificate -or [string] $signature.SignerCertificate.Thumbprint -ieq $Certificate)
}

function Get-StampSigningFiles {
    # What the first half of the signing step signs, as the copies under -Work that the plan is made from: the program
    # and its library in what dotnet publish wrote, and our own scripts in the commit git wrote out.
    param([Parameter(Mandatory)][string] $Source, [Parameter(Mandatory)][string] $Published)
    $all = Get-StampData 'folder'
    foreach ($n in [string] $all.app.program, [string] $all.app.program_library) { Join-Path $Published $n }
    foreach ($n in @($all.stamp_files.files | Where-Object { [string] $_ -match [string] $all.signing.scripts })) { Join-Path $Source ([string] $n).Replace('/', [System.IO.Path]::DirectorySeparatorChar) }
}

function Invoke-StampSigning {
    # The signing step, one function for both halves (the copies under -Work before the plan is made; the MSI after it is
    # made). data/folder.json signing.on is the one switch, and it says off: then nothing is done and the answer is
    # $false. On: -Certificate is the thumbprint of a code-signing certificate with its key in this account's or this
    # machine's certificate store; none given, or none found, is refused by name (signing-no-certificate), and so is a
    # machine that is not Windows (signing-windows). It signs, reads EVERY file back, and refuses by name when one carries
    # no valid signature of that certificate (signing-not-valid); then it returns $true. No service, no key and no secret is named
    # here: which one holds the key depends on the certificate, and that part is written when there is one.
    # https://learn.microsoft.com/powershell/module/microsoft.powershell.security/set-authenticodesignature
    param([Parameter(Mandatory)][string[]] $Files, [string] $Certificate, $Rules)
    if ($null -eq $Rules) { $Rules = (Get-StampData 'folder').signing }
    if (-not ($Rules.on -is [bool] -and [bool] $Rules.on)) { return $false }
    if (-not $Certificate) { throw (New-Refusal 'signing-no-certificate' 'refused: signing-no-certificate: signing is switched on in data/folder.json and the build was given no certificate. Nothing was signed and nothing was made') }
    if (-not $IsWindows) { throw (New-Refusal 'signing-windows' 'refused: signing-windows: signing is switched on in data/folder.json, and only Windows can sign. Nothing was made') }
    $found = @(Get-ChildItem -Path 'Cert:\CurrentUser\My', 'Cert:\LocalMachine\My' -CodeSigningCert -ErrorAction SilentlyContinue | Where-Object { [string] $_.Thumbprint -ieq $Certificate -and $_.HasPrivateKey })
    if ($found.Count -lt 1) { throw (New-Refusal 'signing-no-certificate' 'refused: signing-no-certificate: this account and this machine hold no code-signing certificate with that thumbprint and its key. Nothing was signed and nothing was made') }
    foreach ($f in $Files) {
        $with = @{ LiteralPath = $f; Certificate = $found[0]; HashAlgorithm = [string] $Rules.hash; IncludeChain = 'NotRoot' }
        if ([string] $Rules.timestamp) { $with['TimestampServer'] = [string] $Rules.timestamp }
        $why = ''
        try { $null = Set-AuthenticodeSignature @with; $good = Test-StampSigned -Path $f -Certificate $Certificate } catch { $good = $false; $why = " ($($_.Exception.GetType().Name))" }
        if (-not $good) { throw (New-Refusal 'signing-not-valid' "refused: signing-not-valid: $(Split-Path -Leaf $f) was to be signed, and this machine does not read a valid signature of that certificate from it$why. Nothing was made from it") }
    }
    return $true
}

function Get-StampFolderPackages {
    # Where NuGet keeps the packages dotnet publish restored (dotnet nuget locals global-packages --list).
    $line = [string] (@(& dotnet nuget locals global-packages --list 2>$null) | Where-Object { $_ -match '^global-packages:\s*(.+)$' } | Select-Object -First 1)
    if ($line -notmatch '^global-packages:\s*(.+)$') { throw 'dotnet does not say where its packages are' }
    return $Matches[1].Trim()
}

function Get-StampFolderLicences {
    # The rows of data/folder.json licences with what the build found for each: its version, and for each text where it
    # comes from (a file, or an entry of PowerShell's ZIP). Refuses when a text is missing, and when a package holds a
    # licence or notices text that data does not name.
    param([Parameter(Mandatory)][string] $Repo, [Parameter(Mandatory)][string] $Published, [string] $Packages)
    $all = Get-StampData 'folder'
    $rules = $all.licences
    foreach ($row in @($rules.rows)) {
        $version = ''; $dir = ''; $source = [string] $row.source
        switch ([string] $row.from) {
            'repo' { $version = Get-StampVersion -Root $Repo; $dir = $Repo; $source = 'https://github.com/' + [string] (Get-StampData 'live-clients').releases.repository }
            'powershell' { $version = [string] $all.powershell.version }
            'package' {
                if ($row.Contains('framework')) {
                    $config = Read-JsonFile (Join-Path $Published ([string] $rules.runtime_config))
                    $version = [string] (@($config.runtimeOptions.includedFrameworks | Where-Object { [string] $_.name -ceq [string] $row.framework })[0]).version
                } else {
                    $lock = Read-JsonFile (Join-Path $Repo ([string] $rules.lock))
                    $version = [string] (@($lock.dependencies.Values | ForEach-Object { $_[[string] $row.package] } | Where-Object { $null -ne $_ })[0]).resolved
                }
                if (-not $version) { throw (New-Refusal 'folder-licence' "refused: folder-licence: the published app does not name a version of $($row.package)") }
                if (-not $Packages) { $Packages = Get-StampFolderPackages }
                $dir = Join-Path $Packages ([string] $row.package).ToLowerInvariant() $version
                if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw (New-Refusal 'folder-licence' "refused: folder-licence: the package $($row.package) $version is not in $Packages") }
                $named = @($row.texts | ForEach-Object { [string] $_.find })
                $other = @(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Name -match [string] $rules.text_pattern -and $_.Name -cnotin $named } | ForEach-Object Name)
                if ($other.Count -gt 0) { throw (New-Refusal 'folder-licence' "refused: folder-licence: the package $($row.package) $version holds a text that data/folder.json does not name: $($other -join ', ')") }
            }
            default { throw "data/folder.json licences: no such from: $($row.from)" }
        }
        $texts = @(foreach ($t in @($row.texts)) {
                $to = "$([string] $all.parts.licences)/$([string] $row.folder)/$([string] $t.as)"
                if ([string] $row.from -ceq 'powershell') { [ordered]@{ to = $to; from = 'zip'; source = [string] $t.find } }
                else {
                    $path = Join-Path $dir ([string] $t.find)
                    # The name as the package spells it: on a system that tells capitals apart, and on one that does not.
                    if (-not (@(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Name -ceq [string] $t.find }).Count -eq 1)) { throw (New-Refusal 'folder-licence' "refused: folder-licence: $($row.name) $version has no text $($t.find)") }
                    [ordered]@{ to = $to; from = 'file'; source = $path }
                }
            })
        [ordered]@{ name = [string] $row.name; version = $version; licence = [string] $row.licence; source = $source; texts = $texts; no_notices = $(if ($row.Contains('no_notices')) { [string] $row.no_notices } else { $null }) }
    }
}

function Get-StampFolderPlan {
    # Every file of the folder, each once: to (its place, with /), from (file: a file of the clone, of what dotnet publish
    # wrote, or of a package; zip: an entry of PowerShell's ZIP; build: the build file; contents: the list of contents)
    # and source. The stamp's own files stand in data one by one; PowerShell's are the entries of its ZIP; the app's are
    # what dotnet publish wrote. Nothing else is in the plan, so nothing else may be in the folder.
    param([Parameter(Mandatory)][string] $Repo, [Parameter(Mandatory)][string] $Zip, [Parameter(Mandatory)][string] $Published, [string] $Packages)
    $rules = Get-StampData 'folder'
    $parts = $rules.parts
    $rows = [System.Collections.Generic.List[object]]::new()
    $root = (Resolve-Path -LiteralPath $Published).Path.TrimEnd('\', '/')
    foreach ($f in @(Get-ChildItem -LiteralPath $root -Recurse -File -Force)) { $rows.Add([ordered]@{ to = $f.FullName.Substring($root.Length + 1).Replace('\', '/'); from = 'file'; source = $f.FullName }) }
    foreach ($name in @($rules.stamp_files.files)) { $rows.Add([ordered]@{ to = "$([string] $parts.stamp)/$name"; from = 'file'; source = (Join-Path $Repo ([string] $name).Replace('/', [System.IO.Path]::DirectorySeparatorChar)) }) }
    $rows.Add([ordered]@{ to = "$([string] $parts.stamp)/$([string] $rules.build.file)"; from = 'build'; source = '' })
    $archive = [System.IO.Compression.ZipFile]::OpenRead($Zip)
    try { foreach ($e in $archive.Entries) { $name = ([string] $e.FullName).Replace('\', '/'); if (-not $name.EndsWith('/')) { $rows.Add([ordered]@{ to = "$([string] $parts.powershell)/$name"; from = 'zip'; source = $name }) } } }
    finally { $archive.Dispose() }
    $licences = @(Get-StampFolderLicences -Repo $Repo -Published $Published -Packages $Packages)
    foreach ($l in $licences) { foreach ($t in @($l.texts)) { $rows.Add($t) } }
    $rows.Add([ordered]@{ to = "$([string] $parts.licences)/$([string] $rules.licences.contents)"; from = 'contents'; source = '' })
    $twice = @($rows | Group-Object -Property { ([string] $_.to).ToLowerInvariant() } | Where-Object Count -gt 1 | ForEach-Object Name)
    if ($twice.Count -gt 0) { throw (New-Refusal 'folder-plan' "refused: folder-plan: two files would get the same place: $($twice -join ', ')") }
    return [pscustomobject]@{ rows = @($rows.ToArray()); licences = $licences }
}

function Get-StampFolderFiles {
    # Every file under a folder with its sha256, by its place (with /). Links are not followed: a link is a fault of its own.
    param([Parameter(Mandatory)][string] $Folder)
    $root = (Resolve-Path -LiteralPath $Folder).Path.TrimEnd('\', '/')
    $found = [ordered]@{}
    foreach ($f in @(Get-ChildItem -LiteralPath $root -Recurse -Force -Attributes !ReparsePoint | Where-Object { -not $_.PSIsContainer } | Sort-Object FullName)) { $found[$f.FullName.Substring($root.Length + 1).Replace('\', '/')] = Get-FileSha256 -Path $f.FullName }
    return $found
}

function Get-StampFolderLinks {
    # Every link and junction under a folder: there may be none.
    param([Parameter(Mandatory)][string] $Folder)
    return @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -Attributes ReparsePoint | ForEach-Object FullName)
}

function Get-StampFolderBuildText {
    # The build file's text: the version, the whole commit, and whether this build is signed. -Signed is what
    # Test-StampSigned read from the program; the switch in data never makes it true (data/folder.json build, signing).
    param([Parameter(Mandatory)][string] $Version, [Parameter(Mandatory)][string] $Commit, [bool] $Signed = $false)
    return ([ordered]@{ schema_version = 1; version = $Version; commit = $Commit; signed = $Signed } | ConvertTo-Json)
}

function Get-StampFolderContentsText {
    # The list of contents: for each thing the folder hands on its name, version, licence, source, and the sha256 of each
    # of its texts as they lie in the folder.
    param([Parameter(Mandatory)] $Licences, [Parameter(Mandatory)][System.Collections.IDictionary] $Sha256)
    $rules = Get-StampData 'folder'
    $rows = @(foreach ($l in @($Licences)) {
            [ordered]@{ name = $l.name; version = $l.version; licence = $l.licence; source = $l.source; texts = @(foreach ($t in @($l.texts)) { [ordered]@{ file = [string] $t.to; sha256 = [string] $Sha256[[string] $t.to] } }); no_notices = $l.no_notices }
        })
    return ([ordered]@{ schema_version = 1; publisher = [string] $rules.publisher; contents = $rows } | ConvertTo-Json -Depth 6)
}

function New-StampFolderFromPlan {
    # Lays the plan out into an EMPTY folder. PowerShell first, whole, by the function that looks at every entry's path
    # before it writes one (lib/clients/Tools.ps1 Expand-StampToolArchive); then every other row; the list of contents
    # last, because it names the sha256 of each licence text as it lies in the folder.
    param([Parameter(Mandatory)][string] $Out, [Parameter(Mandatory)] $Plan, [Parameter(Mandatory)][string] $Zip, [Parameter(Mandatory)][string] $Version, [Parameter(Mandatory)][string] $Commit, [bool] $Signed = $false)
    $rules = Get-StampData 'folder'
    if (@(Get-ChildItem -LiteralPath $Out -Force).Count -gt 0) { throw (New-Refusal 'folder-not-empty' "refused: folder-not-empty: $Out is not empty; the folder is laid out into an empty one") }
    $plain = [System.Text.UTF8Encoding]::new($false)
    Expand-StampToolArchive -Archive $Zip -To (Join-Path $Out ([string] $rules.parts.powershell)) -Row @{ label = 'PowerShell'; version = [string] $rules.powershell.version; host = ([uri] [string] $rules.powershell.address).Host; size = [string] $rules.powershell.size; program = @([string] $rules.powershell.program) }
    $archive = [System.IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $entries = @{}
        foreach ($e in $archive.Entries) { $entries[([string] $e.FullName).Replace('\', '/')] = $e }
        $later = $null
        foreach ($row in @($Plan.rows)) {
            $to = Join-Path $Out ([string] $row.to).Replace('/', [System.IO.Path]::DirectorySeparatorChar)
            $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            switch ([string] $row.from) {
                'file' {
                    if (-not (Test-Path -LiteralPath ([string] $row.source) -PathType Leaf)) { throw (New-Refusal 'folder-file-missing' "refused: folder-file-missing: $($row.to) is on the list and is not there: $($row.source)") }
                    [System.IO.File]::Copy([string] $row.source, $to, $false)
                }
                'zip' { if (-not (Test-Path -LiteralPath $to -PathType Leaf)) { [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entries[[string] $row.source], $to, $false) } }
                'build' { [System.IO.File]::WriteAllText($to, (Get-StampFolderBuildText -Version $Version -Commit $Commit -Signed $Signed), $plain) }
                'contents' { $later = $to }
            }
        }
    } finally { $archive.Dispose() }
    [System.IO.File]::WriteAllText($later, (Get-StampFolderContentsText -Licences $Plan.licences -Sha256 (Get-StampFolderFiles -Folder $Out)), $plain)
}

function Compare-StampFolder {
    # Holds a folder against the plan, both ways. Returns one line for each difference, none for a folder that is exactly
    # the plan: 'too many: <file>' (in the folder, not in the plan), 'too few: <file>' (in the plan, not in the folder),
    # 'differs: <file>' (not the bytes of its source), 'link: <path>'. Names are compared as they are spelt. Callers wrap in @().
    param([Parameter(Mandatory)][string] $Folder, [Parameter(Mandatory)] $Plan, [Parameter(Mandatory)][string] $Zip, [Parameter(Mandatory)][string] $Version, [Parameter(Mandatory)][string] $Commit, [bool] $Signed = $false)
    foreach ($l in @(Get-StampFolderLinks -Folder $Folder)) { "link: $l" }
    $found = Get-StampFolderFiles -Folder $Folder
    $want = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $archive = [System.IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $entries = @{}
        foreach ($e in $archive.Entries) { $entries[([string] $e.FullName).Replace('\', '/')] = $e }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $later = @()
        foreach ($row in @($Plan.rows)) {
            $to = [string] $row.to
            $null = $want.Add($to)
            if (-not $found.Contains($to)) { "too few: $to"; continue }
            $is = ''
            switch ([string] $row.from) {
                'file' { $is = Get-FileSha256 -Path ([string] $row.source) }
                'zip' { $stream = $entries[[string] $row.source].Open(); try { $is = [System.Convert]::ToHexString($sha.ComputeHash($stream)).ToLowerInvariant() } finally { $stream.Dispose() } }
                'build' { $is = [System.Convert]::ToHexString($sha.ComputeHash([System.Text.UTF8Encoding]::new($false).GetBytes((Get-StampFolderBuildText -Version $Version -Commit $Commit -Signed $Signed)))).ToLowerInvariant() }
                'contents' { $later += , $to; $is = [string] $found[$to] }   # held against its own text below
            }
            if ($is -cne [string] $found[$to]) { "differs: $to" }
        }
        foreach ($to in $later) {
            $text = Get-StampFolderContentsText -Licences $Plan.licences -Sha256 $found
            if ([System.Convert]::ToHexString($sha.ComputeHash([System.Text.UTF8Encoding]::new($false).GetBytes($text))).ToLowerInvariant() -cne [string] $found[$to]) { "differs: $to" }
        }
        $sha.Dispose()
    } finally { $archive.Dispose() }
    foreach ($name in @($found.Keys)) { if (-not $want.Contains([string] $name)) { "too many: $name" } }
}

function Get-StampFolderState {
    # What a folder is at one moment: every file with its sha256, and every folder. Two of these, held against each other
    # (Compare-StampFolderState), say whether anything wrote into it.
    param([Parameter(Mandatory)][string] $Folder)
    $root = (Resolve-Path -LiteralPath $Folder).Path.TrimEnd('\', '/')
    return [ordered]@{
        files   = (Get-StampFolderFiles -Folder $root)
        folders = @(Get-ChildItem -LiteralPath $root -Recurse -Force -Directory | ForEach-Object { $_.FullName.Substring($root.Length + 1).Replace('\', '/') } | Sort-Object)
    }
}

function Compare-StampFolderState {
    # One line for each difference between two states of a folder; none when it is byte for byte the same. Callers wrap in @().
    param([Parameter(Mandatory)] $Before, [Parameter(Mandatory)] $Now)
    foreach ($name in @($Now.files.Keys)) {
        if (-not $Before.files.Contains([string] $name)) { "new file: $name" }
        elseif ([string] $Before.files[[string] $name] -cne [string] $Now.files[[string] $name]) { "changed file: $name" }
    }
    foreach ($name in @($Before.files.Keys)) { if (-not $Now.files.Contains([string] $name)) { "file gone: $name" } }
    foreach ($d in @($Now.folders)) { if (@($Before.folders) -cnotcontains $d) { "new folder: $d" } }
    foreach ($d in @($Before.folders)) { if (@($Now.folders) -cnotcontains $d) { "folder gone: $d" } }
}
