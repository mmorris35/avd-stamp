# The settings review: what the desktop, the tenant's rules and the stamp's own rights are built with was looked at, setting by
# setting, against the makers' own pages, on a day. The review ships with the stamp (data/settings-review.json). It names the
# fingerprint of every data file that holds settings, so a changed value without a new review is seen.
#
# What it is: a gate against an accident. It is no protection against somebody who changes a setting and the review together.
# What a person sets in the values file is outside it, and so are the verbs undo (it must always work), key (it must work when
# the sign-in has ended), workstation (it assigns what a build made) and breakglass without -Create, which only reads. The gate
# stands before apply, enforce, bootstrap and breakglass -Create.
#
# What this file reads, and who can edit it (rule 7):
#   data/freshness.json, data/settings-review.json, the covered data files    reviewed pull request only
#   own-settings-review.json beside the values file                           the operator, for a copy they changed themselves
Set-StrictMode -Version Latest

function Get-ReviewRules { return (Get-StampData 'freshness') }

function Get-CoveredElement {
    # A data file as it was written: no time is read as one, no number is rounded, no list is unrolled.
    param([Parameter(Mandatory)][string] $Name, [string] $Root = (Get-RepoRoot))
    $path = Join-Path $Root 'data' "$Name.json"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw (New-Refusal 'settings-file-missing' "refused: data/$Name.json is missing, and it holds settings") }
    try { return , ([System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($path)).RootElement) }
    catch { throw (New-Refusal 'settings-file-invalid' "refused: data/$Name.json can't be read as JSON") }
}

function Write-SettingNode {
    # One node of the canonical form into Text, and every setting below it into List as path -> canonical value. A name on
    # left_out_names is skipped only when its value is a text; a path on left_out_paths is skipped with all below it.
    param([Parameter(Mandatory)] $Element, [Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][System.Text.StringBuilder] $Text, [Parameter(Mandatory)] $List, [int] $Depth = 0)
    if ($Depth -gt 40) { throw (New-Refusal 'settings-too-deep' "refused: $Path is nested too deeply to be compared") }
    $kind = [string] $Element.ValueKind
    if ($kind -ceq 'Object') {
        $members = [System.Collections.Generic.SortedDictionary[string, object]]::new([System.StringComparer]::Ordinal)
        foreach ($p in $Element.EnumerateObject()) {
            if ($members.ContainsKey($p.Name)) { throw (New-Refusal 'settings-file-invalid' "refused: $Path holds '$($p.Name)' twice") }
            $members.Add($p.Name, $p.Value)
        }
        $null = $Text.Append('{'); $kept = 0
        foreach ($name in $members.Keys) {
            $value = $members[$name]; $here = "$Path.$name"
            if ([string] $value.ValueKind -ceq 'String' -and $Rules.names.Contains($name)) { continue }
            if ($Rules.paths.Contains($here)) { $null = $Rules.used.Add($here); continue }
            $kept++
            $null = $Text.Append('"').Append([System.Text.Json.JsonEncodedText]::Encode([string] $name, $null).ToString()).Append('":')
            Write-SettingNode -Element $value -Path $here -Rules $Rules -Text $Text -List $List -Depth ($Depth + 1)
            $null = $Text.Append(',')
        }
        $null = $Text.Append('}')
        if ($members.Count -eq 0) { $List[$Path] = '{}' }
        return
    }
    if ($kind -ceq 'Array') {
        $items = @($Element.EnumerateArray())
        $flat = @($items | Where-Object { [string] $_.ValueKind -cin 'Object', 'Array' }).Count -eq 0
        $own = [System.Text.StringBuilder]::new('[')
        for ($i = 0; $i -lt $items.Count; $i++) {
            Write-SettingNode -Element $items[$i] -Path "$Path[$i]" -Rules $Rules -Text $own -List $(if ($flat) { @{} } else { $List }) -Depth ($Depth + 1)
            $null = $own.Append(',')
        }
        $null = $own.Append(']')
        if ($flat) { $List[$Path] = $own.ToString() }   # a list of plain values is one setting
        $null = $Text.Append($own.ToString())
        return
    }
    $value = $(if ($kind -ceq 'String') { "`"$([System.Text.Json.JsonEncodedText]::Encode([string] $Element.GetString(), $null).ToString())`"" } else { $Element.GetRawText() })
    $null = $Text.Append($value)
    $List[$Path] = $value
}

function Get-CoveredSettings {
    # @{ fingerprint; settings (ordered: path -> canonical value); used (the left_out_paths met) } of one covered file. A file
    # that holds no setting refuses: that is how an empty file once passed as reviewed.
    param([Parameter(Mandatory)][string] $Name, [string] $Root = (Get-RepoRoot))
    $r = Get-ReviewRules
    $rules = @{ names = [System.Collections.Generic.HashSet[string]]::new([string[]] @($r.left_out_names), [System.StringComparer]::Ordinal); paths = [System.Collections.Generic.HashSet[string]]::new([string[]] @($r.left_out_paths.Keys), [System.StringComparer]::Ordinal); used = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal) }
    $text = [System.Text.StringBuilder]::new()
    $list = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)   # Z and z are two settings
    Write-SettingNode -Element (Get-CoveredElement -Name $Name -Root $Root) -Path $Name -Rules $rules -Text $text -List $list
    if ($list.Count -eq 0) { throw (New-Refusal 'settings-file-empty' "refused: data/$Name.json holds no setting, and it is on the list of files that hold some") }
    $sha = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text.ToString()))).ToLowerInvariant()
    return @{ fingerprint = $sha; settings = $list; used = @($rules.used) }
}

function Get-SettingsFingerprints {
    # Every covered file's fingerprint, by name.
    param([string] $Root = (Get-RepoRoot))
    $out = [ordered]@{}
    foreach ($name in @((Get-ReviewRules).covered)) { $out[[string] $name] = [string] (Get-CoveredSettings -Name ([string] $name) -Root $Root).fingerprint }
    return $out
}

function ConvertTo-ReviewDay {
    # A day written yyyy-MM-dd, as UTC midnight; anything else is $null.
    param([AllowNull()] $Text)
    if ($Text -is [datetime]) { return [datetime]::SpecifyKind($Text.Date, [System.DateTimeKind]::Utc) }
    $day = [datetime]::MinValue
    if ([datetime]::TryParseExact([string] $Text, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref] $day)) { return $day }
    return $null
}

function Read-OwnReviews {
    # The entries a person wrote for a copy they changed themselves: file, fingerprint, day, checked (their words). An entry
    # without words, day or fingerprint does not count, and a line says which one and why. No command writes this file.
    param([AllowNull()][AllowEmptyString()][string] $ValuesPath, [switch] $Quiet)
    if ([string]::IsNullOrWhiteSpace($ValuesPath)) { return @() }
    $path = Join-Path (Split-Path -Parent $ValuesPath) ([string] (Get-ReviewRules).own_record)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return @() }
    $doc = Read-JsonFile $path
    if ($doc -isnot [System.Collections.IDictionary] -or -not $doc.Contains('entries')) { throw (New-Refusal 'own-review-invalid' "refused: $path has no list named entries") }
    return @(foreach ($e in @($doc['entries'])) {
            if ($e -isnot [System.Collections.IDictionary]) { continue }
            $day = ConvertTo-ReviewDay $e['day']
            $why = $(if ($null -eq $day) { 'day (yyyy-MM-dd)' } elseif ([string]::IsNullOrWhiteSpace([string] $e['checked'])) { 'checked (what you checked, in your words)' } elseif ([string] $e['fingerprint'] -cnotmatch '^[0-9a-f]{64}$') { 'fingerprint (64 characters)' } else { '' })
            if ($why) { if (-not $Quiet) { Write-StampLog ([string] (Get-ReviewRules).lines.own_not_counted).Replace('{file}', [string] $e['file']).Replace('{why}', $why) }; continue }
            @{ file = [string] $e['file']; fingerprint = [string] $e['fingerprint']; day = $day }
        })
}

function Get-SettingsReviewStatus {
    <#
      .SYNOPSIS
      What the review says about the settings of this copy: @{ state; day; good_until; changed; own; fingerprints }.
      state: 'good'; 'old' (older than max_age_days); 'changed' (a covered file differs from the review and from every entry of
      the person's own); 'missing' (no review that can be read); 'future' (dated ahead of now). day is the oldest review used.
    #>
    param([AllowNull()][AllowEmptyString()][string] $ValuesPath, [datetime] $Now = [datetime]::UtcNow, [string] $Root = (Get-RepoRoot), [switch] $Quiet)
    $r = Get-ReviewRules
    $prints = Get-SettingsFingerprints -Root $Root
    $status = [ordered]@{ state = 'missing'; day = ''; good_until = ''; changed = @(); own = @(); fingerprints = $prints }
    $record = $null
    try { $record = Read-JsonFile (Join-Path $Root 'data' "$([string] $r.record).json") } catch { Write-Debug 'no review that can be read' }
    if ($record -isnot [System.Collections.IDictionary] -or $record['files'] -isnot [System.Collections.IDictionary]) { return $status }
    $shipped = ConvertTo-ReviewDay $record['day']
    if ($null -eq $shipped) { return $status }
    $own = @(Read-OwnReviews -ValuesPath $ValuesPath -Quiet:$Quiet)
    $days = @($shipped)
    foreach ($name in @($prints.Keys)) {
        if ($record['files'].Contains($name) -and [string] $record['files'][$name] -ceq $prints[$name]) { continue }
        $mine = @($own | Where-Object { $_.file -ceq $name -and $_.fingerprint -ceq $prints[$name] } | Sort-Object { $_.day } -Descending)
        if ($mine.Count -gt 0) { $status.own += $name; $days += $mine[0].day } else { $status.changed += $name }
    }
    $oldest = @($days | Sort-Object)[0]; $newest = @($days | Sort-Object)[-1]
    $status.day = $oldest.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
    $status.good_until = $oldest.AddDays([int] $r.max_age_days).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
    $status.state = $(if (@($status.changed).Count -gt 0) { 'changed' } elseif (($newest - $Now).TotalDays -gt [double] $r.max_future_skew_days) { 'future' } elseif (($Now.Date - $oldest).TotalDays -gt [int] $r.max_age_days) { 'old' } else { 'good' })
    return $status
}

function Get-SettingsReviewLines {
    # What a run says about it, in data's words. Callers wrap in @().
    param([Parameter(Mandatory)] $Status)
    $w = (Get-ReviewRules).lines
    foreach ($name in @($Status.own)) { ([string] $w.own).Replace('{file}', "data/$name.json") }
    switch ([string] $Status.state) {
        'old' { ([string] $w.old).Replace('{day}', [string] $Status.day) }
        'changed' { ([string] $w.changed).Replace('{files}', (@($Status.changed | ForEach-Object { "data/$_.json" }) -join ', ')) }
        'missing' { [string] $w.missing }
        'future' { [string] $w.future }
    }
}

function Get-SettingsReviewRow {
    # The status card's row about the review (data/connect.json card.settings_review).
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][datetime] $ReadUtc)
    $w = (Get-StampData 'connect').card.settings_review
    $now = $Clients.clock.Today()
    $status = $null
    try { $status = Get-SettingsReviewStatus -ValuesPath ([string] $V['values_path']) -Now $now -Quiet } catch { Write-Debug 'no row can be made' }
    if ($null -eq $status -or $status.state -cin 'missing', 'future') { return (New-CardRow -Id 'settings_review' -Value $null -Text $null -Reason ([string] $w.unread_reason) -ReadUtc $ReadUtc) }
    $key = [string] $status.state
    if ($key -ceq 'good' -and ((ConvertTo-ReviewDay $status.good_until) - $now).TotalDays -le [int] (Get-ReviewRules).warn_days) { $key = 'ends_soon' }
    $text = ([string] $w[$key].text).Replace('{day}', [string] $status.day).Replace('{until}', [string] $status.good_until) + $(if (@($status.own).Count -gt 0 -and $key -cne 'changed') { [string] $w.own } else { '' })
    return (New-CardRow -Id 'settings_review' -Value ([string] $w[$key].value) -Text $text -Reason $null -ReadUtc $ReadUtc)
}

function Assert-SettingsReviewed {
    <#
      .SYNOPSIS
      Before the first write of apply, enforce and bootstrap. A changed setting without a review, no review, or one from the
      future refuses. An old one asks for the typed phrase with its day; -NoQuestion (bootstrap, which asks nothing) only says
      it. -Planned: the fingerprints the plan was made with; settings that changed since then refuse too.
      Returns @{ day; own; accepted_old } for the run's record.
    #>
    param([Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][datetime] $Now, [AllowNull()] $Planned, [switch] $NoQuestion)
    $r = Get-ReviewRules
    $status = Get-SettingsReviewStatus -ValuesPath ([string] $V['values_path']) -Now $Now
    if ($status.state -cin 'changed', 'missing', 'future') {
        $how = $(if ($status.state -ceq 'changed') { ' ' + ([string] $r.refusals.how).Replace('{own}', (Join-Path (Split-Path -Parent ([string] $V['values_path'])) ([string] $r.own_record))).Replace('{prints}', (@($status.changed | ForEach-Object { "$_ $($status.fingerprints[$_])" }) -join ', ')) } else { '' })
        $words = "refused: $(@(Get-SettingsReviewLines -Status $status)[-1])$how"
        switch ([string] $status.state) { 'changed' { throw (New-Refusal 'settings-review-changed' $words) } 'missing' { throw (New-Refusal 'settings-review-missing' $words) } default { throw (New-Refusal 'settings-review-future' $words) } }
    }
    if ($null -ne $Planned) {
        $moved = @($status.fingerprints.Keys | Where-Object { [string] $Planned[$_] -cne [string] $status.fingerprints[$_] })
        if ($moved.Count -gt 0) { throw (New-Refusal 'settings-changed-since-plan' ([string] $r.refusals.since_plan).Replace('{files}', (@($moved | ForEach-Object { "data/$_.json" }) -join ', '))) }
    }
    foreach ($line in @(Get-SettingsReviewLines -Status $status)) { Write-StampLog $line }
    $accepted = $false
    if ($status.state -ceq 'old' -and -not $NoQuestion) { Confirm-TypedPhrase -Name ([string] $r.old_phrase) -Fill @{ day = [string] $status.day } | Out-Null; $accepted = $true }
    return [ordered]@{ day = [string] $status.day; own = @($status.own); accepted_old = $accepted }
}

function Write-UnusedReviewKey {
    # The private record of earlier versions is not read any more; an old values file still names it.
    param([Parameter(Mandatory)][hashtable] $V)
    $r = Get-ReviewRules
    if ($V.ContainsKey([string] $r.unused_values_key)) { Write-StampLog ([string] $r.lines.unused_key) }
}

function Get-ReviewEntryProblems {
    # The review's entries against the settings, in both directions: every setting falls under the longest entry that names it
    # or the start of its path; every entry holds exactly as many settings as it says. Callers wrap in @().
    param([Parameter(Mandatory)] $Record, [Parameter(Mandatory)] $Settings)
    $entries = @($Record['entries'])
    $count = @{}
    $paths = @($entries | ForEach-Object { [string] $_['path'] })
    if (@($paths | Select-Object -Unique).Count -ne $paths.Count) { 'an entry stands twice' }
    foreach ($e in $entries) {
        $p = [string] $e['path']
        if ([string] $e['kind'] -cnotin 'security', 'working') { "$p`: kind must be security or working" }
        if ([string] $e['kind'] -ceq 'security' -and ([string] $e['learn'] -cnotmatch '^https://' -or [string]::IsNullOrWhiteSpace([string] $e['found']))) { "$p`: a security setting needs its page (learn) and what was found" }
        if ([string] $e['kind'] -ceq 'working' -and [string]::IsNullOrWhiteSpace([string] $e['why'])) { "$p`: needs its reason (why)" }
    }
    foreach ($s in @($Settings)) {
        $hit = @($paths | Where-Object { $s -ceq $_ -or $s.StartsWith("$_.", [System.StringComparison]::Ordinal) -or $s.StartsWith("$_[", [System.StringComparison]::Ordinal) } | Sort-Object Length -Descending)
        if ($hit.Count -eq 0) { "$s`: no entry names it" } else { $count[$hit[0]] = 1 + [int] $count[$hit[0]] }
    }
    foreach ($e in $entries) { $p = [string] $e['path']; if ([int] $count[$p] -ne [int] $e['settings']) { "$p`: holds $([int] $count[$p]) setting(s), the entry says $([int] $e['settings'])" } }
}
