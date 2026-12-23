# Read-back assembly (design v1m section 9; job J7 checks 2, 6 and 8): one read-back document from every module's read-back
# (singletons, Conditional Access and the strength, Intune, break-glass, the AVD resources), the "what protection remains"
# print from reads only, and the run bundle (logs plus the read-back JSON, counts only). Validated by Write-Readback.
#
# What this file reads, and who can edit it (rule 7):
#   data/gates.json, data/breakglass.json, data/singletons.json   reviewed pull request only
#   the operator's values file (resource_group_name, device_group_id)   the operator
#   Graph and ARM listings through the stamp identity; the prior record in the state storage account
Set-StrictMode -Version Latest

function Invoke-BreakGlassReadback {
    # Under the stamp identity (Group.Read.All): the emergency group and its member count, never a name or a secret.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Readback)
    $bg = Get-StampData 'breakglass'
    $minimum = [int] $bg.minimum_members
    $groups = @($Graph.FindGroupByDisplayName([string] $bg.group_display_name) | Where-Object { $null -ne $_ })
    if ($groups.Count -ne 1) {
        Write-StampLog "read-back break-glass: group '$($bg.group_display_name)' $(if ($groups.Count -eq 0) { 'ABSENT' } else { "ambiguous ($($groups.Count))" })"
        $Readback.counts.breakglass_members = 0
        return 0
    }
    $id = [string] (Get-ReadbackField -Object $groups[0] -Name 'id')
    $members = @($Graph.ListGroupMembers($id) | Where-Object { $null -ne $_ })
    $Readback.counts.breakglass_members = $members.Count
    $Readback.objects += , ([ordered]@{ id = $id; type = 'breakglass-group'; state = $(if ($members.Count -ge $minimum) { 'OK' } else { 'MISSING' }) })
    Write-StampLog "read-back break-glass: group present, $($members.Count) member(s) (minimum $minimum)"
    return $members.Count
}

function Invoke-AvdReadback {
    # The stamp-tagged Azure resources in the resource group (ARM listing through the stamp identity's Contributor role).
    param([Parameter(Mandatory)] $Arm, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback)
    $rg = Get-RequiredValue -V $V -Key 'resource_group_name'
    $tag = [string] (Get-GateRules).verify_clean.tag_key
    $resources = @($Arm.ListStampResources($rg, $tag) | Where-Object { $null -ne $_ })
    foreach ($r in $resources) {
        $full = [string] (Get-ReadbackField -Object $r -Name 'id')
        $Readback.objects += , ([ordered]@{ id = ($full -split '/')[-1]; type = ([string] (Get-ReadbackField -Object $r -Name 'type')); state = 'OK' })
    }
    $Readback.counts.azure_resources = $resources.Count
    Write-StampLog "read-back AVD: $($resources.Count) resource(s) tagged $tag in $rg"
    return $resources.Count
}

function Invoke-FullReadback {
    # Check 2: every module's read-back into the one document. After enforce the policies are expected enabled and the Intune
    # objects assigned; before it, report-only and unassigned.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [AllowNull()] $Current, [Parameter(Mandatory)][string] $Account)
    $enforced = Test-StampEnforced -Current $Current
    if ($null -ne $Current) { Invoke-SingletonReadback -Graph $Clients.graph -Storage $Clients.storage -Account $Account -Readback $Readback }
    $allowPush = $V.ContainsKey('allow_device_based_push') -and [bool] $V['allow_device_based_push']
    $expectedState = if ($enforced) { [string] (Get-GateRules).enforce.ca_enabled_state } else { [string] (Get-StampData 'ca-templates').state.report_only }
    Invoke-CaReadback -Graph $Clients.graph -Readback $Readback -AllowDeviceBasedPush $allowPush -ExpectedState $expectedState
    # The Intune policies are expected assigned once the record says the workstation step ran (or enforce did); a record
    # without the key means unassigned.
    $assigned = if ($enforced -or (Test-WorkstationAssigned -Current $Current)) { Get-RequiredValue -V $V -Key 'device_group_id' } else { '' }
    Invoke-IntuneReadback -Graph $Clients.graph -Readback $Readback -ComplianceOverrides (Get-ComplianceOverrides -V $V) -AssignedGroupId $assigned -ProfileName ([string] $V.profile)
    Invoke-BreakGlassReadback -Graph $Clients.graph -Readback $Readback | Out-Null
    if ($V.ContainsKey('resource_group_name')) { Invoke-AvdReadback -Arm $Clients.arm -V $V -Readback $Readback | Out-Null }
    # The redirections, the disk and the device in its group (lib/Workstation.ps1), each read from the live object.
    Invoke-WorkstationReadback -Clients $Clients -V $V -Readback $Readback -Current $Current
}

function Test-MfaGrant {
    # A policy grants MFA when its built-in controls hold a data MFA control or it names an authentication strength.
    param([Parameter(Mandatory)] $Policy)
    $controls = @((Get-GateRules).undo.protection.mfa_grant_controls)
    $grant = Get-ReadbackField -Object $Policy -Name 'grantControls'
    if ($null -eq $grant) { return $false }
    $builtIn = @(Get-ReadbackField -Object $grant -Name 'builtInControls' | Where-Object { $null -ne $_ })
    if (@($builtIn | Where-Object { [string] $_ -in $controls }).Count -gt 0) { return $true }
    return ($null -ne (Get-ReadbackField -Object $grant -Name 'authenticationStrength'))
}

function Get-MfaPoliciesOutsideStamp {
    # Enabled Conditional Access policies that require MFA and are not the stamp's. Callers wrap the result in @().
    param([Parameter(Mandatory)] $Graph)
    $enabled = [string] (Get-GateRules).enforce.ca_enabled_state
    return @($Graph.ListConditionalAccessPolicies() | Where-Object { $null -ne $_ -and -not (Test-StampPolicyName -Kind 'conditional-access-policy' -Name (Get-ReadbackField -Object $_ -Name 'displayName')) -and [string] (Get-ReadbackField -Object $_ -Name 'state') -eq $enabled -and (Test-MfaGrant -Policy $_) })
}

function Get-CycleExtraPhrases {
    # The phrases a live cycle's apply and undo will ask for beyond their own, so cycle.ps1 can ask before it starts: with
    # Security Defaults already off, apply asks that it was so before the stamp, and undo asks for the no-MFA phrase when no
    # enabled MFA policy outside the stamp remains. Names of phrases in data/confirmations.json, in the order they are asked.
    param([Parameter(Mandatory)] $Graph)
    $singletons = Get-StampData 'singletons'
    $extra = [ordered]@{ apply = @(); undo = @() }
    if (Get-SingletonCurrentValue -Graph $Graph -Def $singletons.singletons.securityDefaults) { return $extra }
    $extra.apply = @([string] $singletons.record.confirm_phrase)
    if (@(Get-MfaPoliciesOutsideStamp -Graph $Graph).Count -eq 0) { $extra.undo = @([string] (Get-GateRules).undo.protection.no_mfa_phrase) }
    return $extra
}

function Get-ProtectionRemaining {
    # Check 6 / W4: what protection remains, from reads, never a guess. Before undo, Security Defaults is the value the record
    # will restore (a missing record refuses here, before anything changes); after undo it is the current value.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)] $Readback, [switch] $AfterUndo)
    $singletons = Get-StampData 'singletons'
    $def = $singletons.singletons.securityDefaults
    if ($AfterUndo) {
        $sd = Get-SingletonCurrentValue -Graph $Graph -Def $def
        $sdSource = 'read back'
    } else {
        $record = Read-SingletonRecord -Storage $Storage -Account $Account -Container ([string] $singletons.record.container) -Def $def
        if ($null -eq $record) { throw (New-Refusal 'prior-record-missing' "refused: no prior record for '$($def.object_id)' in storage account $Account container $($singletons.record.container); undo cannot restore a value it never recorded, and nothing is destroyed") }
        $sd = $record.prior_value
        $sdSource = 'restored from the record'
    }
    $outside = @(Get-MfaPoliciesOutsideStamp -Graph $Graph)
    $bg = Get-StampData 'breakglass'
    $groups = @($Graph.FindGroupByDisplayName([string] $bg.group_display_name) | Where-Object { $null -ne $_ })
    $members = if ($groups.Count -eq 1) { @($Graph.ListGroupMembers([string] (Get-ReadbackField -Object $groups[0] -Name 'id')) | Where-Object { $null -ne $_ }).Count } else { 0 }
    $sdOn = [bool] $sd
    $summary = [ordered]@{ security_defaults_enabled = $sdOn; ca_mfa_outside_stamp = $outside.Count; breakglass_members = $members; mfa_remains = ($sdOn -or $outside.Count -gt 0) }
    $Readback.protection = $summary
    $when = if ($AfterUndo) { 'after undo' } else { 'after this undo' }
    Write-StampLog "what protection remains $when`: Security Defaults $(if ($sdOn) { 'ON' } else { 'OFF' }) ($sdSource); Conditional Access MFA policies outside the stamp, enabled: $($outside.Count); break-glass accounts (never touched): $members; $(if ($summary.mfa_remains) { 'MFA remains' } else { 'NO MFA WOULD REMAIN' })"
    return $summary
}

function Test-RunBundle {
    # Check 8: every file in the bundle is scanned for the data patterns (password, bearer, JWT, PEM, client secret). Returns the hit count.
    param([Parameter(Mandatory)][string] $Dir)
    $patterns = @((Get-GateRules).bundle.forbidden_patterns)
    $allowed = @((Get-GateRules).bundle.allowed_lines)   # complete lines that only NAME a resource (data allowed_lines_comment)
    $hits = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Recurse -File)) {
        $text = Get-Content -LiteralPath $f.FullName -Raw
        if ($null -eq $text) { continue }
        foreach ($line in $allowed) { $text = [regex]::Replace($text, $line, '') }
        foreach ($p in $patterns) { $hits += ([regex]::Matches($text, $p)).Count }
    }
    return $hits
}

function Get-BundleRuleHit {
    # The index of the first forbidden pattern a text matches, after the complete allowed lines are taken out; -1 when none.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Text)
    $rules = (Get-GateRules).bundle
    foreach ($line in @($rules.allowed_lines)) { $Text = [regex]::Replace($Text, $line, '') }
    $patterns = @($rules.forbidden_patterns)
    for ($i = 0; $i -lt $patterns.Count; $i++) { if ([regex]::IsMatch($Text, [string] $patterns[$i])) { return $i } }
    return -1
}

function ConvertTo-SafeLog {
    # The log text with each matching line replaced by the data marker, which names the rule and never the text. A key or
    # certificate block spans lines that match nothing by themselves: from its first line to its last one it is ONE marker, and
    # a block with no last line runs to the end of the log. Returns @{ text; names }: names holds one entry per marker.
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]] $Lines)
    $rules = (Get-GateRules).bundle
    $out = [System.Collections.Generic.List[string]]::new(); $names = [System.Collections.Generic.List[string]]::new()
    $inBlock = $false
    foreach ($line in @(($Lines -join "`n") -split "`r?`n")) {
        if ($inBlock) { if ($line.Contains([string] $rules.block_end)) { $inBlock = $false }; continue }
        $hit = Get-BundleRuleHit -Text $line
        if ($hit -lt 0) { $out.Add($line); continue }
        $name = [string] @($rules.forbidden_names)[$hit]
        $names.Add($name); $out.Add(([string] $rules.left_out_line).Replace('{name}', $name))
        $start = $line.LastIndexOf([string] $rules.block_start, [System.StringComparison]::Ordinal)
        if ($start -ge 0 -and $line.IndexOf([string] $rules.block_end, $start, [System.StringComparison]::Ordinal) -lt 0) { $inBlock = $true }
    }
    return [ordered]@{ text = ($out -join "`n"); names = @($names) }
}

function ConvertTo-SafeJson {
    # The read-back's text with each matching string VALUE replaced by the data marker: still the same JSON, and a clean one
    # stays byte for byte. A property NAME is never replaced: if one matches, the final scan of the bundle refuses the file.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Text)
    $rules = (Get-GateRules).bundle
    $names = [System.Collections.Generic.List[string]]::new()
    $safe = [regex]::Replace($Text, '"(?:[^"\\]|\\.)*"(\s*:)?', {
            param($m)
            if ($m.Groups[1].Success) { return $m.Value }   # a property name
            $hit = Get-BundleRuleHit -Text $m.Value
            if ($hit -lt 0) { return $m.Value }
            $name = [string] @($rules.forbidden_names)[$hit]
            $names.Add($name)
            return '"' + ([string] $rules.left_out_line).Replace('{name}', $name) + '"'
        })
    return [ordered]@{ text = $safe; names = @($names) }
}

function Write-RunBundle {
    # <state_dir>/<bundle dir>/<run id>/: the captured log lines and the read-back JSON. Text that matches a forbidden pattern is
    # left out BEFORE anything is written, with a marker in its place; the bundle is kept, because a run that stopped is the one
    # whose log is needed, and the run is still refused by name. What was written is scanned again: a hit there deletes it.
    param([Parameter(Mandatory)][string] $StateDir, [Parameter(Mandatory)][string] $RunId, [string] $ReadbackPath)
    $rules = (Get-GateRules).bundle
    $dir = Join-Path $StateDir ([string] $rules.dir) $RunId
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $log = ConvertTo-SafeLog -Lines @(Get-StampLogLines)
    [System.IO.File]::WriteAllText((Join-Path $dir ([string] $rules.log_file)), ($log.text + "`n"), $utf8)
    $names = @($log.names)
    if ($ReadbackPath -and (Test-Path -LiteralPath $ReadbackPath -PathType Leaf)) {
        $json = ConvertTo-SafeJson -Text ([System.IO.File]::ReadAllText($ReadbackPath))
        [System.IO.File]::WriteAllText((Join-Path $dir (Split-Path -Leaf $ReadbackPath)), $json.text, $utf8)
        $names += @($json.names)
    }
    $hits = Test-RunBundle -Dir $dir
    if ($hits -gt 0) {
        Remove-Item -LiteralPath $dir -Recurse -Force
        throw (New-Refusal 'bundle-secret' "refused: the run bundle still matched $hits forbidden pattern(s) after the matching text was left out (data/gates.json bundle.forbidden_patterns); the bundle was deleted, not written")
    }
    if ($names.Count -gt 0) {
        $what = @($names | Group-Object | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '
        throw (New-Refusal 'bundle-secret' "refused: $($names.Count) place(s) in this run's log or read-back matched a forbidden pattern ($what; data/gates.json bundle.forbidden_names). They are left out of the bundle, and the bundle is kept: $dir. The run's own work is not undone")
    }
    return $dir
}
