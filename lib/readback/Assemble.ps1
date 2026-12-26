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
    # changes_line: the sentence for the question when undo changes Security Defaults for everybody; empty when it doesn't.
    $singletons = Get-StampData 'singletons'
    $def = $singletons.singletons.securityDefaults
    $changesLine = ''
    if ($AfterUndo) {
        $sd = Get-SingletonCurrentValue -Graph $Graph -Def $def
        $sdSource = 'read back'
    } else {
        $record = Read-SingletonRecord -Storage $Storage -Account $Account -Container ([string] $singletons.record.container) -Def $def
        if ($null -eq $record) { throw (New-Refusal 'prior-record-missing' "refused: no prior record for '$($def.object_id)' in storage account $Account container $($singletons.record.container); undo cannot restore a value it never recorded, and nothing is destroyed") }
        $sd = $record.prior_value
        $sdSource = 'restored from the record'
        # Somebody may have changed it since the first build. What undo does to everybody else is said before it asks.
        $words = (Get-GateRules).undo.protection
        try { $current = Get-SingletonCurrentValue -Graph $Graph -Def $def }
        catch { throw (New-Refusal 'security-defaults-unread' ([string] $words.security_defaults_unread_line).Replace('{cause}', $_.Exception.Message)) }
        if ($current -ne $sd) {
            $then = $(if ($sd) { 'on' } else { 'off' }); $now = $(if ($sd) { 'off' } else { 'on' })
            $changesLine = ([string] $words.security_defaults_changes_line).Replace('{now}', $now).Replace('{then}', $then).Replace('{effect}', [string] $words.security_defaults_changes_effect[$then])
            Write-StampLog $changesLine
        }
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
    return [ordered]@{ security_defaults_enabled = $sdOn; breakglass_members = $members; mfa_remains = $summary.mfa_remains; changes_line = $changesLine }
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
    # -Rules: data/gates.json bundle, read once by the caller (a log has thousands of entries).
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Text, [Parameter(Mandatory)] $Rules)
    $patterns = @($Rules.forbidden_patterns)
    $hit = -1
    for ($i = 0; $i -lt $patterns.Count; $i++) { if ([regex]::IsMatch($Text, [string] $patterns[$i])) { $hit = $i; break } }
    if ($hit -lt 0) { return -1 }
    foreach ($line in @($Rules.allowed_lines)) { $Text = [regex]::Replace($Text, $line, '') }
    for ($i = 0; $i -lt $patterns.Count; $i++) { if ([regex]::IsMatch($Text, [string] $patterns[$i])) { return $i } }
    return -1
}

function ConvertTo-SafeLog {
    # The log text with each matching ENTRY replaced by the data marker, which names the rule and never the text. The unit is the
    # whole entry as it was logged: in an entry of several lines the secret can stand on a line that matches nothing by itself.
    # A key or certificate block that an entry opens and does not close runs on into the next entries: they are left out up to
    # and including the one that closes it, unless that one opens another after its last end. A block that is never closed runs
    # to the end of the log. Returns @{ text; names }: names holds one entry per marker.
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]] $Entries, [Parameter(Mandatory)] $Rules)
    $out = [System.Collections.Generic.List[string]]::new(); $names = [System.Collections.Generic.List[string]]::new()
    $o = [System.StringComparison]::Ordinal
    $open = $false
    foreach ($entry in $Entries) {
        $start = $entry.LastIndexOf([string] $Rules.block_start, $o)
        $end = $entry.LastIndexOf([string] $Rules.block_end, $o)
        if ($open) { if ($end -ge 0) { $open = ($start -gt $end) }; continue }
        $hit = Get-BundleRuleHit -Text $entry -Rules $Rules
        if ($hit -lt 0) { $out.Add($entry); continue }
        $name = [string] @($Rules.forbidden_names)[$hit]
        $names.Add($name); $out.Add(([string] $Rules.left_out_line).Replace('{name}', $name))
        $open = ($start -gt $end)
    }
    return [ordered]@{ text = ($out -join "`n"); names = @($names) }
}

function Write-RunBundle {
    # <state_dir>/<bundle dir>/<run id>/: the captured log lines and the read-back JSON. Text that matches a forbidden pattern is
    # left out BEFORE anything is written; the bundle is kept, because a run that stopped is the one whose log is needed, and the
    # run is still refused by name. In the log each matching entry is a marker. A read-back that matches is not repaired: a value
    # beside the matching one can be the secret, so the whole file is left out and the log says so. The text to write is scanned
    # again first: if it still matches, nothing is written.
    param([Parameter(Mandatory)][string] $StateDir, [Parameter(Mandatory)][string] $RunId, [string] $ReadbackPath)
    $rules = (Get-GateRules).bundle
    $dir = Join-Path $StateDir ([string] $rules.dir) $RunId
    $log = ConvertTo-SafeLog -Entries @(Get-StampLogLines) -Rules $rules
    $text = $log.text + "`n"
    $names = @($log.names)
    $json = $null
    if ($ReadbackPath -and (Test-Path -LiteralPath $ReadbackPath -PathType Leaf)) {
        $json = [System.IO.File]::ReadAllText($ReadbackPath)
        $hit = Get-BundleRuleHit -Text $json -Rules $rules
        if ($hit -ge 0) {
            $name = [string] @($rules.forbidden_names)[$hit]
            $names += $name; $json = $null
            $text += ([string] $rules.readback_left_out_line).Replace('{name}', $name) + "`n"
        }
    }
    if ((Get-BundleRuleHit -Text $text -Rules $rules) -ge 0) {
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
        throw (New-Refusal 'bundle-secret' 'refused: the run bundle still matched a forbidden pattern after the matching text was left out (data/gates.json bundle.forbidden_patterns); no bundle was written')
    }
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }   # this run's earlier write: never a mix of the two
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText((Join-Path $dir ([string] $rules.log_file)), $text, $utf8)
    if ($null -ne $json) { [System.IO.File]::WriteAllText((Join-Path $dir (Split-Path -Leaf $ReadbackPath)), $json, $utf8) }
    if ($names.Count -gt 0) {
        $what = @($names | Group-Object | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '
        throw (New-Refusal 'bundle-secret' "refused: $($names.Count) place(s) in this run's log or read-back matched a forbidden pattern ($what; data/gates.json bundle.forbidden_names). They are left out of the bundle, and the bundle is kept: $dir. The run's own work is not undone")
    }
    return $dir
}
