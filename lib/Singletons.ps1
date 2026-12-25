# Tenant singletons (design v1m section 3.6; J6 check 5). The write-once prior record of each singleton lives in ONE
# place on the live path: the private state storage account (design section 5), container and blob name from
# data/singletons.json; offline, the fake storage client stands for it. Written and read back BEFORE any change (W3);
# undo restores the recorded value and reads it back BEFORE terraform destroy (restore-before-destroy), because destroy
# of msgraph_update_resource is a state-only drop. Every refusal is named.
Set-StrictMode -Version Latest

# The fields the content sha covers, in this order; read-back records arrive as unordered hashtables, so the order is fixed here.
$script:SingletonRecordFields = @('object_id', 'graph_url', 'property', 'prior_value', 'read_at', 'source')

function Get-SingletonField {
    # Reads one property from a Graph object whether it arrived as a hashtable (fakes, ConvertFrom-Json -AsHashtable) or an object.
    param([Parameter(Mandatory)] $Object, [Parameter(Mandatory)][string] $Name)
    if ($Object -is [System.Collections.IDictionary]) { return $Object[$Name] }
    return $Object.$Name
}

function ConvertTo-SingletonCanonicalValue {
    # ConvertFrom-Json turns an ISO timestamp into a [datetime]; the sha is over the string the record was written with,
    # so a datetime is rendered back to the same round-trip ('o', UTC) form before hashing.
    param([AllowNull()] $Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('o') }
    return $Value
}

function Get-SingletonRecordSha {
    # sha256 (data/singletons.json record.sha_algorithm) over the record's fields in the fixed order, excluding the sha itself.
    param([Parameter(Mandatory)] $Record)
    $canonical = [ordered]@{}
    foreach ($f in $script:SingletonRecordFields) { $canonical[$f] = ConvertTo-SingletonCanonicalValue -Value (Get-SingletonField -Object $Record -Name $f) }
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes(($canonical | ConvertTo-Json -Compress -Depth 8))
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant() } finally { $sha.Dispose() }
}

function New-SingletonRecord {
    param([Parameter(Mandatory)] $Def, [Parameter(Mandatory)][AllowNull()] $Value, [Parameter(Mandatory)][string] $Source)
    $record = [ordered]@{
        object_id   = [string] $Def.object_id
        graph_url   = [string] $Def.graph_url
        property    = [string] $Def.property
        prior_value = $Value
        read_at     = (Get-Date).ToUniversalTime().ToString('o')
        source      = $Source
    }
    $record.content_sha256 = Get-SingletonRecordSha -Record $record
    return $record
}

function Get-SingletonRecordBlobName { param([Parameter(Mandatory)] $Def) return "$([string] $Def.object_id).json" }

function Read-SingletonRecord {
    # $null when no record exists; a record whose sha does not match its content is refused by name.
    param([Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $Container, [Parameter(Mandatory)] $Def)
    $name = Get-SingletonRecordBlobName -Def $Def
    $content = $Storage.GetBlob($Account, $Container, $name)
    if ([string]::IsNullOrWhiteSpace([string] $content)) { return $null }
    try { $record = [string] $content | ConvertFrom-Json -AsHashtable -Depth 8 } catch {
        throw (New-Refusal 'singleton-record-invalid' "refused: prior record $Container/$name in storage account $Account is not valid JSON")
    }
    foreach ($f in $script:SingletonRecordFields) { if ($record.ContainsKey($f)) { $record[$f] = ConvertTo-SingletonCanonicalValue -Value $record[$f] } }
    $declared = if ($record.ContainsKey('content_sha256')) { [string] $record.content_sha256 } else { '' }
    $actual = Get-SingletonRecordSha -Record $record
    if ($declared -ne $actual) {
        throw (New-Refusal 'singleton-record-sha-mismatch' "refused: prior record $Container/$name in storage account $Account declares sha256 '$declared' but its content hashes to '$actual'; the record is not trusted and nothing is restored or changed")
    }
    return $record
}

function Write-SingletonRecord {
    # Create-if-absent, then read back and compare the sha. A record that cannot be written or read back refuses by name.
    param([Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $Container, [Parameter(Mandatory)] $Def, [Parameter(Mandatory)] $Record)
    $name = Get-SingletonRecordBlobName -Def $Def
    $json = ($Record | ConvertTo-Json -Depth 8) + "`n"
    try { $Storage.PutBlobIfAbsent($Account, $Container, $name, $json) } catch {
        throw (New-Refusal 'singleton-record-unwritable' "refused: prior record $Container/$name could not be written to storage account $Account ($($_.Exception.Message)); apply stops before any change")
    }
    $back = Read-SingletonRecord -Storage $Storage -Account $Account -Container $Container -Def $Def
    if ($null -eq $back -or [string] $back.content_sha256 -ne [string] $Record.content_sha256) {
        throw (New-Refusal 'singleton-record-readback' "refused: prior record $Container/$name was written but did not read back with the same sha256; apply stops before any change")
    }
    Write-StampLog "prior record $Container/$name written to storage account $Account and read back (sha256 $($Record.content_sha256))"
    return $back
}

function Get-SingletonCurrentValue {
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Def)
    $obj = $Graph.GetSingleton([string] $Def.graph_url)
    if ($null -eq $obj) { throw (New-Refusal 'singleton-unreadable' "refused: Graph returned nothing for $($Def.graph_url)") }
    return Get-SingletonField -Object $obj -Name ([string] $Def.property)
}

function Assert-SingletonRecorded {
    # apply: the record exists (verified) or is written now from the current value, which must then equal the documented
    # default: a value that already differs with no record is refused, so a crashed earlier run can never save the stamped
    # value as the prior one. The one way on is a first apply (-FirstApply: nothing is stamped on this machine) where the
    # operator types that the value was so before the stamp; the record says it was confirmed. Returns @{ current; prior; record }.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)] $Def, [Parameter(Mandatory)] $Readback, [switch] $FirstApply, [scriptblock] $Reader)
    $data = Get-StampData 'singletons'
    $container = [string] $data.record.container
    $id = [string] $Def.object_id
    $current = Get-SingletonCurrentValue -Graph $Graph -Def $Def
    $record = Read-SingletonRecord -Storage $Storage -Account $Account -Container $container -Def $Def
    if ($null -eq $record) {
        $source = [string] $data.record.source
        if ($current -ne $Def.documented_default -and $FirstApply) {
            Confirm-TypedPhrase -Name ([string] $data.record.confirm_phrase) -Reader $Reader | Out-Null
            $source = [string] $data.record.source_confirmed
        } elseif ($current -ne $Def.documented_default) {
            throw (New-Refusal 'singleton-differs-no-record' "refused: singleton $id $($Def.property) is '$current', its documented default is '$($Def.documented_default)' (data/singletons.json default_learn) and no prior record exists in storage account $Account; an earlier run may have changed it, so nothing is recorded or changed automatically")
        }
        $record = Write-SingletonRecord -Storage $Storage -Account $Account -Container $container -Def $Def -Record (New-SingletonRecord -Def $Def -Value $current -Source $source)
        $Readback.counts.prior_records_written++
        $Readback.objects += , ([ordered]@{ id = $id; type = 'singleton'; state = 'recorded' })
    } else {
        Write-StampLog "prior record for $id exists in storage account $Account (sha256 verified); left alone"
        $Readback.counts.prior_records_verified++
        $Readback.objects += , ([ordered]@{ id = $id; type = 'singleton'; state = 'record-verified' })
    }
    return [ordered]@{ current = $current; prior = $record.prior_value; record = $record }
}

function Write-SingletonPlanNotes {
    # plan: a value that differs from the documented default is said here, before apply asks about it or refuses it.
    param([Parameter(Mandatory)] $Graph, [switch] $FirstApply)
    foreach ($def in @((Get-StampData 'singletons').singletons.Values)) {
        $current = Get-SingletonCurrentValue -Graph $Graph -Def $def
        if ($current -ne $def.documented_default) {
            Write-StampLog "plan summary: $($def.object_id) $($def.property) is '$current' now (documented default '$($def.documented_default)'); $(if ($FirstApply) { 'with no prior record, apply asks you to confirm that it was so before the stamp' } else { 'apply holds it as recorded, and refuses if there is no record' })"
        }
    }
}

function Get-SingletonTerraformVariables {
    # apply passes the held value AND the current value, so modules/tenant-singletons holds what is there: the recorded prior
    # value, or (review B1) the data enforced_value while the stamp's current record says enforced, because enforce set it
    # and undo (not apply) restores the prior. A held value that differs from the current one is refused by the module.
    param([Parameter(Mandatory)] $Def, [Parameter(Mandatory)] $Held, [bool] $Enforced = $false)
    $vars = [ordered]@{}
    $heldValue = if ($Enforced) { $Def.enforced_value } else { $Held.prior }
    $vars["TF_VAR_$($Def.terraform_variables.value)"] = ([string] $heldValue).ToLowerInvariant()
    $vars["TF_VAR_$($Def.terraform_variables.current)"] = ([string] $Held.current).ToLowerInvariant()
    return $vars
}

function Get-SingletonHeldReadOnly {
    # plan (D1): the same @{ current; prior; record } apply works from, from reads only. current is Graph's value; prior is the
    # verified record's value, or, with no record, the current value (what apply would record). Nothing is written and no
    # phrase is asked: this function has no storage write and no Confirm call, and plan calls no other singleton function.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)] $Def)
    $current = Get-SingletonCurrentValue -Graph $Graph -Def $Def
    $record = Read-SingletonRecord -Storage $Storage -Account $Account -Container ([string] (Get-StampData 'singletons').record.container) -Def $Def
    return [ordered]@{ current = $current; prior = $(if ($null -eq $record) { $current } else { $record.prior_value }); record = $record }
}

function Get-StampTerraformVariables {
    # The ONE builder of the per-run TF_VAR_ set, for stamp plan and stamp apply alike (D1): the recorded Conditional Access
    # flag and, per singleton, the held and current values. -Held maps a singleton key (data/singletons.json) to
    # @{ current; prior }: apply passes what Assert-SingletonRecorded returned, plan what Get-SingletonHeldReadOnly read. A plan
    # built from fewer variables than its apply left the Security Defaults write out of the plan (third live run, 2026-12-23).
    # allow_change is never set here: it is enforce's alone.
    # -EncryptionAtHost: plan passes what it decided, apply what the plan recorded (lib/EncryptionAtHost.ps1); mandatory, as -AgentRegistration is
    # (lib/AgentRegistration.ps1) and -DesktopUserTakeover (lib/DesktopUser.ps1), so
    # neither can leave it to the root module's default.
    param([Parameter(Mandatory)][bool] $Enforced, [Parameter(Mandatory)] $Held, [Parameter(Mandatory)][bool] $EncryptionAtHost, [Parameter(Mandatory)][bool] $AgentRegistration, [Parameter(Mandatory)][bool] $DesktopUserTakeover)
    $vars = [ordered]@{}
    foreach ($kv in (Get-CaEnforcedTerraformVariables -Enforced $Enforced).GetEnumerator()) { $vars[$kv.Key] = $kv.Value }
    foreach ($kv in (Get-EncryptionAtHostTerraformVariables -Enabled $EncryptionAtHost).GetEnumerator()) { $vars[$kv.Key] = $kv.Value }
    foreach ($kv in (Get-AgentRegistrationTerraformVariables -Needed $AgentRegistration).GetEnumerator()) { $vars[$kv.Key] = $kv.Value }
    foreach ($kv in (Get-DesktopUserTakeoverVariables -Takeover $DesktopUserTakeover).GetEnumerator()) { $vars[$kv.Key] = $kv.Value }
    $singletons = (Get-StampData 'singletons').singletons
    foreach ($key in @($singletons.Keys)) {
        if (-not $Held.Contains($key)) { throw (New-Refusal 'singleton-not-read' "refused: no held value was read for singleton '$key'; Terraform is not run without it") }
        foreach ($kv in (Get-SingletonTerraformVariables -Def $singletons[$key] -Held $Held[$key] -Enforced $Enforced).GetEnumerator()) { $vars[$kv.Key] = $kv.Value }
    }
    return $vars
}

function Restore-Singleton {
    # undo, BEFORE destroy: the recorded value is written back and read back; a missing record, a bad sha or a read-back
    # that differs refuses by name and nothing is destroyed. A value that already equals the record is not written: Graph
    # refuses isEnabled=true while any Conditional Access policy exists, and the stamp's own are still there.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)] $Def, [Parameter(Mandatory)] $Readback)
    $data = Get-StampData 'singletons'
    $container = [string] $data.record.container
    $id = [string] $Def.object_id
    $record = Read-SingletonRecord -Storage $Storage -Account $Account -Container $container -Def $Def
    if ($null -eq $record) {
        throw (New-Refusal 'prior-record-missing' "refused: no prior record for '$id' in storage account $Account container $container; undo cannot restore a value it never recorded")
    }
    $written = (Get-SingletonCurrentValue -Graph $Graph -Def $Def) -ne $record.prior_value
    if ($written) { $Graph.UpdateSingleton([string] $Def.graph_url, @{ ([string] $Def.property) = $record.prior_value }) }
    $back = Get-SingletonCurrentValue -Graph $Graph -Def $Def
    if ($back -ne $record.prior_value) {
        throw (New-Refusal 'singleton-restore-mismatch' "refused: singleton $id $($Def.property) reads back '$back' after restoring the recorded '$($record.prior_value)'; destroy does not run")
    }
    Write-StampLog "singleton $id $(if ($written) { 'restored to' } else { 'already at the' }) recorded $($Def.property)=$($record.prior_value)$(if ($written) { ' and read back' } else { '; not written' })"
    $Readback.counts.prior_records_verified++
    $Readback.objects += , ([ordered]@{ id = $id; type = 'singleton'; state = 'restored' })
}

function Invoke-SingletonReadback {
    # readback: per singleton, the current value (logged) and whether a prior record exists (OK) or not (MISSING).
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)] $Storage, [Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)] $Readback)
    $data = Get-StampData 'singletons'
    $container = [string] $data.record.container
    foreach ($key in @($data.singletons.Keys)) {
        $def = $data.singletons[$key]
        $id = [string] $def.object_id
        $current = Get-SingletonCurrentValue -Graph $Graph -Def $def
        $record = Read-SingletonRecord -Storage $Storage -Account $Account -Container $container -Def $def
        $state = if ($null -ne $record) { 'OK' } else { 'MISSING' }
        $Readback.objects += , ([ordered]@{ id = $id; type = 'singleton'; state = $state })
        Write-StampLog "read-back singleton $id`: $($def.property)=$current; prior record $(if ($null -ne $record) { "present (recorded $($record.prior_value))" } else { 'ABSENT' })"
    }
}
