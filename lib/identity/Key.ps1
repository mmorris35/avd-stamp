# stamp key: this computer gets a new key in its TPM for the stamp's own sign-in. One path moves a software key into the
# TPM, renews a key and brings in another computer; -List shows the computers on the identity; -Remove takes one off.
#
# EVERYTHING here runs under the OPERATOR's sign-in ($Clients.bootstrap, lib/identity/BootstrapClient.ps1), never the stamp's
# own: it must also work when the old certificate has ended or its key is gone. The only use of a stamp key is the proof
# (step 3, and once after a removal): one token request with exactly the key that is being proven.
#
# THE ORDER OF THE STEPS IS WHAT KEEPS THE OLD KEY. Do not change it:
#   1. make the TPM key and its certificate, and sign a probe
#   2. GET the ONE application with its keyCredentials; PATCH the old rows AS READ plus the new one; GET again and compare
#   3. prove the new key alone: a token for every resource the stamp identity asks for
#   4. only then write 'signer' and 'signer_thumbprint' into the values file (a copy beside it), and read it back
#   5. say what comes next. The verb never removes anything by itself.
# WHAT IS THIS COMPUTER'S OWN is decided in ONE place (Get-KeyHere): a certificate whose key lies in this PC's store. A values
# file or a key.json copied from another computer names that computer's keys; they are never this PC's old key, in the verb,
# in -List, in -Remove or on the status card. When this computer's TPM key is far from its end the verb says so and stops
# (-Renew and a typed phrase make a new one all the same). The GET after a PATCH is asked a few times before a refusal.
# A record in <state_dir>/key.json is written BEFORE each step that changes something, so a run that stopped at any point
# leaves a key that works, and the same command goes on from there: never a third key, never a second row.
#
# Facts this relies on (looked up 2026-12-24; data/key.json graph carries the pages):
#   PATCH /applications/{id} with keyCredentials REPLACES the whole list.
#   'key' of a row comes back only from a GET of ONE application with $select=keyCredentials; in a LIST it is always null.
#   Find-StampApplications reads a list: a PATCH is NEVER built from it (Get-KeyApplication below is the only source).
#
# NOT here (see the README): a check of Terraform's own state lock. It is a lease on the state blob; the state account is
# closed between runs and the step that opens it proves the opening as the stamp identity, which this verb must not need.
# The run lock (lib/StateFirewall.ps1 Invoke-WithRunLock) is a file on this one PC.
#
# What this file reads, and who can edit it:
#   data/key.json, data/bootstrap.json, data/live-clients.json, data/confirmations.json   reviewed pull request only
#   the operator's values file (client_id, tenant_id, signer, signer_thumbprint, state_dir)   the operator
#   <state_dir>/key.json and <state_dir>/plans/   this PC, written by the stamp
#   Graph /applications/{id}   the tenant, under the operator's delegated token
Set-StrictMode -Version Latest

function Get-KeyRules {
    $rules = Get-StampData 'key'
    foreach ($key in 'signer', 'record_file', 'name', 'graph', 'proof', 'renew', 'remove', 'lines') {
        if (-not $rules.ContainsKey($key) -or $null -eq $rules[$key]) { throw (New-Refusal 'key-data-incomplete' "refused: data/key.json lacks '$key'") }
    }
    return $rules
}

function Get-LatestPlanRecord {
    # The newest plan on file (<state_dir>/plans/plan-<run>.json), or $null. One reader: stamp apply, stamp key -Remove and the status card.
    param([Parameter(Mandatory)][string] $StateDir)
    $dir = Join-Path $StateDir 'plans'
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    $latest = Get-ChildItem -LiteralPath $dir -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc, Name | Select-Object -Last 1
    if ($latest) { return Read-JsonFile $latest.FullName }
    return $null
}

function Read-KeyRecord {
    param([Parameter(Mandatory)][string] $StateDir)
    $path = Join-Path $StateDir ([string] (Get-KeyRules).record_file)
    if (Test-Path -LiteralPath $path -PathType Leaf) { return Read-JsonFile $path }
    return $null
}

function Write-KeyRecord {
    # The record of where stamp key is: thumbprints, signer names, the step and times. Never a name of a computer, a key or a certificate body.
    param([Parameter(Mandatory)][string] $StateDir, [Parameter(Mandatory)] $Record)
    $Record['updated_at'] = [datetime]::UtcNow.ToString('o')
    Write-JsonFile -Path (Join-Path $StateDir ([string] (Get-KeyRules).record_file)) -Value $Record
}

function Write-KeyTerminal {
    # Names of computers go to the terminal ONLY: never the log, the read-back or the run bundle. The same device writer the
    # one-time passwords use (lib/breakglass.ps1 Open-OneTimeSecretWriter). Without a terminal the line is not shown at all.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Line)
    $injected = ($null -ne $script:BreakGlassSecretWriter)
    try { $writer = Open-OneTimeSecretWriter } catch { return $false }
    try { $writer.WriteLine($Line) } finally { if (-not $injected) { $writer.Dispose() } }
    return $true
}

function Assert-KeyName {
    param([AllowEmptyString()][string] $Name, [Parameter(Mandatory)] $Rules)
    if ($Name -cnotmatch [string] $Rules.name.pattern) {
        throw (New-Refusal 'key-name-shape' "refused: the name for this computer must be $([string] $Rules.name.pattern_words). Give one with -Name")
    }
    return $Name
}

function Get-KeyApplication {
    # GET of ONE application with $select=keyCredentials: the ONLY read whose rows carry 'key', so the only one a PATCH is built from.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $ObjectId)
    $rules = Get-KeyRules
    $app = $Client.Invoke('GET', "$script:BootstrapGraph/applications/$ObjectId`?`$select=$([string] $rules.graph.select)", $null)
    if ($null -eq $app -or [string] (Get-LiveField $app 'id') -ne $ObjectId) { throw (New-Refusal 'key-application-unreadable' 'refused: the stamp identity''s app registration could not be read back by its id') }
    return $app
}

function ConvertTo-KeyDate {
    # endDateTime as Graph gives it: a string, or a date when the JSON reader has already turned it into one. UTC, or $null.
    param([AllowNull()] $Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse([string] $Value, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref] $parsed)) { return $parsed.UtcDateTime }
    return $null
}

function Get-KeyRowViews {
    <#
      .SYNOPSIS
      One view per certificate row of the application, in the order read: @{ row (as read); thumbprint; key_id; name (ours, or
      $null); until (UTC or $null); valid (now inside its dates); has_key }. Callers wrap the result in @().
    #>
    param([AllowNull()] $Application, [datetime] $Now = [datetime]::UtcNow)
    $rules = Get-KeyRules
    $prefix = [string] $rules.name.display_name_prefix
    foreach ($row in @(Get-LiveField $Application 'keyCredentials' | Where-Object { $null -ne $_ })) {
        $thumb = [string] (@(Get-KeyCredentialThumbprints -Application ([pscustomobject]@{ keyCredentials = @($row) })) | Select-Object -First 1)
        $display = [string] (Get-LiveField $row 'displayName')
        $name = $null
        if ($display.StartsWith($prefix, [System.StringComparison]::Ordinal) -and $display.Substring($prefix.Length) -cmatch [string] $rules.name.pattern) { $name = $display.Substring($prefix.Length) }
        $from = ConvertTo-KeyDate (Get-LiveField $row 'startDateTime'); $until = ConvertTo-KeyDate (Get-LiveField $row 'endDateTime')
        [pscustomobject]@{
            row = $row; thumbprint = $thumb; key_id = [string] (Get-LiveField $row 'keyId'); name = $name; until = $until
            valid = ($null -ne $until -and $until -gt $Now.ToUniversalTime() -and ($null -eq $from -or $from -le $Now.ToUniversalTime()))
            has_key = (-not [string]::IsNullOrWhiteSpace([string] (Get-LiveField $row 'key')))
        }
    }
}

function ConvertTo-KeyRowAsRead {
    # A row exactly as the single GET returned it, property for property, for the PATCH. Nothing is added, dropped or renamed.
    param([Parameter(Mandatory)] $Row)
    $out = [ordered]@{}
    if ($Row -is [System.Collections.IDictionary]) { foreach ($k in @($Row.Keys)) { $out[[string] $k] = $Row[$k] } }
    else { foreach ($p in @($Row.PSObject.Properties)) { $out[[string] $p.Name] = $p.Value } }
    return $out
}

function New-KeyRow {
    # The new certificate's row: the public certificate, its dates, and the computer's name in displayName. Never a private key.
    param([Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate, [Parameter(Mandatory)][string] $Name)
    $rules = Get-KeyRules
    return [ordered]@{
        type          = [string] $rules.graph.row_type
        usage         = [string] $rules.graph.row_usage
        key           = [Convert]::ToBase64String($Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert))
        displayName   = "$([string] $rules.name.display_name_prefix)$Name"
        startDateTime = $Certificate.NotBefore.ToUniversalTime().ToString('o')
        endDateTime   = $Certificate.NotAfter.ToUniversalTime().ToString('o')
    }
}

function Assert-KeyRowsReadable {
    # A row whose 'key' is empty can't be sent back, and a PATCH without it would delete it: refuse, send nothing.
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Views)
    $bad = @($Views | Where-Object { -not $_.has_key })
    if ($bad.Count -gt 0) {
        throw (New-Refusal 'key-row-unreadable' "refused: $($bad.Count) of the $($Views.Count) certificate row(s) on the stamp identity came back without their certificate, so they can't be sent back, and a change without them would delete them. Nothing was sent")
    }
}

function Send-KeyRows {
    <#
      .SYNOPSIS
      The ONE write: PATCH keyCredentials with the whole list (it replaces what is there), then GET again. Returns the views
      read back. Graph can answer the GET right after a PATCH with the list as it was before: while a thumbprint of -Expect is
      missing or one of -Gone is still there, the GET is asked again, data graph.readback.attempts reads wait_seconds apart
      (as data/workstation.json group_member does). The last read is returned as it is; the caller decides and refuses.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $ObjectId, [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Rows,
        [Parameter(Mandatory)] $Clock, [string[]] $Expect = @(), [string[]] $Gone = @())
    $readback = (Get-KeyRules).graph.readback
    $attempts = [int] $readback.attempts
    $body = [ordered]@{ keyCredentials = @($Rows) } | ConvertTo-Json -Depth 8 -Compress
    $null = $Client.Invoke('PATCH', "$script:BootstrapGraph/applications/$ObjectId", $body)
    $views = @()
    for ($i = 1; $i -le $attempts; $i++) {
        $views = @(Get-KeyRowViews -Application (Get-KeyApplication -Client $Client -ObjectId $ObjectId))
        $have = @($views | ForEach-Object { $_.thumbprint })
        if (@($Expect | Where-Object { $have -cnotcontains $_ }).Count -eq 0 -and @($Gone | Where-Object { $have -ccontains $_ }).Count -eq 0) { break }
        if ($i -lt $attempts) {
            Write-StampLog "stamp key: the list read back does not show the change yet (read $i of $attempts); reading again in $([int] $readback.wait_seconds) s"
            $Clock.Sleep([int] $readback.wait_seconds)
        }
    }
    return @($views)
}

function Get-KeyRowLabel {
    # How a row is named on the terminal: its name of ours, or the no-name words, with the first characters of its thumbprint.
    param([Parameter(Mandatory)] $View)
    $rules = Get-KeyRules
    $short = if ($View.thumbprint) { $View.thumbprint.Substring(0, [math]::Min(8, $View.thumbprint.Length)) } else { '?' }
    return "$(if ($View.name) { $View.name } else { [string] $rules.name.no_name }) ($short...)"
}

function Assert-KeyRowsKept {
    # After the PATCH: every row that was meant to stay is still there. A row that is missing is named on the terminal, and the run stops.
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Expected, [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $After, [string] $NewThumbprint)
    $have = @($After | ForEach-Object { $_.thumbprint })
    $lost = @($Expected | Where-Object { $have -cnotcontains $_.thumbprint })
    if ($lost.Count -gt 0) {
        $rules = Get-KeyRules
        foreach ($l in $lost) { $null = Write-KeyTerminal "MISSING after the change: $(if ($NewThumbprint -and $l.thumbprint -ceq $NewThumbprint) { "$([string] $rules.name.this_computer), the new row" } else { Get-KeyRowLabel -View $l })" }
        $mine = @($lost | Where-Object { $NewThumbprint -and $_.thumbprint -ceq $NewThumbprint }).Count
        throw (New-Refusal 'key-row-lost' "refused: $($lost.Count) certificate row(s) that should be on the stamp identity are missing after the change ($mine of them $([string] $rules.name.this_computer)'s new row; the terminal names them). Somebody else may have changed the list at the same time. The values file was not changed and the old key goes on; run stamp key again")
    }
}

function Get-KeyResources {
    # Every resource the stamp identity asks a token for today (data/live-clients.json token.scopes), in the data order.
    $scopes = (Get-LiveClientRules).token.scopes
    if ($scopes -is [System.Collections.IDictionary]) { return @($scopes.Keys | ForEach-Object { [string] $_ }) }
    return @($scopes.PSObject.Properties.Name)
}

function Get-KeyRefusal {
    # The StampRefusal at the root of an error record, or $null.
    param([Parameter(Mandatory)] $ErrorRecord)
    $ex = $ErrorRecord.Exception
    while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
    if ($ex -is [StampRefusal]) { return $ex }
    return $null
}

function Wait-KeyAccepted {
    <#
      .SYNOPSIS
      Step 3: a token for every resource, with the new key alone. Only the data error (a certificate Entra does not know yet)
      is asked again, every wait_seconds, for at most data minutes over all resources; any other error stops at once.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Pair)
    $proof = (Get-KeyRules).proof
    $wait = [int] $proof.wait_seconds; $cap = [int] $proof.minutes * 60; $waited = 0
    $resources = @(Get-KeyResources)
    foreach ($resource in $resources) {
        while ($true) {
            try { $null = $Clients.signer.Token($V, $Pair, $resource); break }
            catch {
                $refusal = Get-KeyRefusal -ErrorRecord $_
                if ($null -eq $refusal) { throw }
                if (-not $refusal.Message.Contains([string] $proof.retry_error)) {
                    throw (New-Refusal 'key-proof-failed' "refused: the new key could not sign in for $resource, and not because the certificate is new: $($refusal.Message -replace '^refused:\s*', ''). The values file was not changed and the old key goes on")
                }
                if ($waited + $wait -gt $cap) {
                    throw (New-Refusal 'key-not-accepted' "refused: Microsoft Entra did not accept the new certificate within $([int] $proof.minutes) minute(s) ($([string] $proof.retry_error) for $resource). The values file was not changed and the old key goes on. The new row stays on the stamp identity: run stamp key again later and it goes on from here")
                }
                Write-StampLog "stamp key: Entra does not know the new certificate yet ($([string] $proof.retry_error), $resource); asking again in $wait s ($waited of $cap s used)"
                $Clients.clock.Sleep($wait); $waited += $wait
            }
        }
    }
    Write-StampLog "stamp key: the new key alone got a token for each of $($resources.Count) resource(s): $($resources -join ', ')"
    return $resources.Count
}

function Assert-KeyProbe {
    # Step 1, the probe: the new key signs an assertion that its own certificate verifies, before anything is sent anywhere.
    param([Parameter(Mandatory)] $Pair, [Parameter(Mandatory)][hashtable] $V)
    $clientId = Get-LiveRequiredValue -Values $V -Key 'client_id'
    $audience = Get-AssertionAudience -TenantId (Get-LiveRequiredValue -Values $V -Key 'tenant_id')
    try {
        $jwt = New-Assertion -Signer $Pair.Signer -SignerInfo $Pair.Info -ClientId $clientId -Audience $audience
        $check = Test-ClientAssertion -Jwt $jwt -Certificate $Pair.Info.Certificate -ClientId $clientId -Audience $audience
    } catch { throw (New-Refusal 'key-probe-failed' "refused: the new key could not sign a probe: $($_.Exception.GetBaseException().Message). Nothing was sent") }
    finally { $jwt = $null }
    if (-not $check.Valid) { throw (New-Refusal 'key-probe-failed' "refused: the new key's probe does not verify against its own certificate ($(@($check.Reasons) -join '; ')). Nothing was sent") }
}

function Enter-KeyVerb {
    # What every form does first, as stamp bootstrap does: the account guard, the tenant check, then exactly one app with the
    # data name whose app id is the values file's client_id. Returns @{ client; object_id; client_id; rules }.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback)
    $client = $Clients.bootstrap
    Assert-SignedInAccount -Arm (New-BootstrapAccountReader -Client $client) -V $V | Out-Null
    $tenant = Assert-ValuesTenant -Graph (New-BootstrapOrganizationReader -Client $client) -TenantId ([string] $V['tenant_id'])
    $Readback.tenant_id = $tenant.tenant_id
    $clientId = Get-LiveRequiredValue -Values $V -Key 'client_id'
    $listed = Resolve-StampApplication -Client $client -ClientId $clientId -DisplayName ([string] (Get-BootstrapRules).display_name)
    return [ordered]@{ client = $client; object_id = [string] (Get-LiveField $listed 'id'); client_id = $clientId; rules = (Get-KeyRules) }
}

function Get-KeyCurrentThumbprint {
    # The thumbprint the values file names. It says which key the file POINTS at, not that the key is on this computer: a
    # values file copied from another computer names that computer's key. Get-KeyHere decides what is this computer's own.
    param([Parameter(Mandatory)][hashtable] $V)
    if ($V.ContainsKey('signer_thumbprint') -and -not [string]::IsNullOrWhiteSpace([string] $V['signer_thumbprint'])) { return ([string] $V['signer_thumbprint']).ToUpperInvariant() }
    return ''
}

function Get-KeyHere {
    <#
      .SYNOPSIS
      What is THIS computer's own, decided in one place for stamp key, -List, -Remove and the status card: a certificate counts
      as this computer's only when its key lies in this PC's store ($Clients.signer.Local). Returns @{ named (the thumbprint
      the values file names, or ''); current (named, when that key is here; else ''); local (rows of this PC's store);
      thumbprints (theirs, upper case) }. A values file or a record (<state_dir>/key.json) that came from another computer
      proves nothing: its thumbprints are not in this store. A cleared TPM looks the same, and is treated the same.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V)
    $local = @($Clients.signer.Local($V))
    $thumbs = @($local | ForEach-Object { ([string] $_.Thumbprint).ToUpperInvariant() })
    $named = Get-KeyCurrentThumbprint -V $V
    return [ordered]@{ named = $named; current = $(if ($named -and $thumbs -ccontains $named) { $named } else { '' }); local = $local; thumbprints = $thumbs }
}

function Invoke-StampKey {
    <#
      .SYNOPSIS
      stamp key: the five steps in the order the header gives. Returns @{ thumbprint; rows; resumed }.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [Parameter(Mandatory)][string] $StateDir, [string] $Name,
        # stamp key -Renew: a new key although this computer's TPM key is far from its end. Asked for by its own typed phrase.
        [switch] $Renew)
    $in = Enter-KeyVerb -Clients $Clients -V $V -Readback $Readback
    $rules = $in.rules; $client = $in.client
    if ([string]::IsNullOrWhiteSpace($Name)) { $Name = [System.Environment]::MachineName }
    $Name = Assert-KeyName -Name $Name -Rules $rules
    $signerName = [string] $rules.signer
    # $current is this computer's own key in use, or '' (Get-KeyHere): a thumbprint whose key is not here is no old key of this PC.
    $here = Get-KeyHere -Clients $Clients -V $V
    $current = [string] $here.current; $local = @($here.thumbprints)

    # A read before anything is made, so that what can refuse refuses with no key made: a row that can't be sent back, and
    # a name another computer's row already has. (This computer's own rows may keep its name while a key is renewed.)
    $views = @(Get-KeyRowViews -Application (Get-KeyApplication -Client $client -ObjectId $in.object_id))
    Assert-KeyRowsReadable -Views $views

    # Where a run that stopped left off: the key it made is used again, never a third one.
    $record = Read-KeyRecord -StateDir $StateDir
    $resumed = $false; $pair = $null
    if ($null -ne $record -and [string] $record['step'] -cne 'done' -and [string] $record['client_id'] -eq $in.client_id) {
        $recorded = [string] $record['new_thumbprint']
        if (-not $recorded -and [string] $record['step'] -ceq 'making-key') {
            # Stopped between making the key and writing its thumbprint down: the key made since then is that key.
            $since = ([datetime] $record['started_at']).ToUniversalTime().AddMinutes(-10)
            $left = @($Clients.signer.Local($V) | Where-Object { [string] $_.Signer -ceq $signerName -and ([string] $_.Thumbprint).ToUpperInvariant() -cne $here.named -and $_.NotBefore -ge $since -and $_.NotAfter -gt [datetime]::UtcNow } | Select-Object -First 1)
            if ($left.Count -eq 1) { $recorded = ([string] $left[0].Thumbprint).ToUpperInvariant() }
        }
        if ($recorded) {
            try { $pair = $Clients.signer.Open($V, $signerName, $recorded); $resumed = $true }
            catch { Write-StampLog "stamp key: the key an earlier run made is not usable on this PC any more ($((Get-KeyRefusal -ErrorRecord $_)?.Reason ?? 'not found')); a new one is made" }
        }
    }
    $newThumb = if ($pair) { ([string] $pair.Info.Thumbprint).ToUpperInvariant() } else { '' }
    $taken = @($views | Where-Object { $_.name -ceq $Name -and $_.thumbprint -cne $newThumb -and $local -cnotcontains $_.thumbprint })
    if ($taken.Count -gt 0) { throw (New-Refusal 'key-name-in-use' "refused: a row on the stamp identity has that name already, for another computer or for this one before it lost its key ($($taken.Count) row(s)). Give this computer another one with -Name; stamp key -List shows the names. Nothing was made or sent") }

    # This computer's key is in the TPM already and far from its end: say so and stop. Another run would make another key
    # and another row each time. A renewal before the data days is asked for with -Renew and its own typed phrase. A run that
    # stopped ($pair) goes on without this; so does a key whose row is not on the stamp identity (it can't sign in).
    if ($null -eq $pair -and $current) {
        $mine = @($here.local | Where-Object { ([string] $_.Thumbprint).ToUpperInvariant() -ceq $current -and [string] $_.Signer -ceq $signerName })
        $onApp = @($views | Where-Object { $_.thumbprint -ceq $current -and $_.valid }).Count -gt 0
        # The same days from which the status card says that the sign-in ends and names stamp key: one number, in data/connect.json.
        $early = [int] (Get-ConnectRules).card.stamp_sign_in.warn_days
        if ($mine.Count -eq 1 -and $onApp -and ($mine[0].NotAfter.ToUniversalTime() - [datetime]::UtcNow).TotalDays -gt $early) {
            $until = $mine[0].NotAfter.ToUniversalTime().ToString('yyyy-MM-dd')
            if (-not $Renew) { throw (New-Refusal 'key-not-due' ([string] $rules.renew.not_due).Replace('{date}', $until).Replace('{days}', [string] $early)) }
            Write-StampLog ([string] $rules.renew.early).Replace('{date}', $until)
            Confirm-TypedPhrase -Name ([string] $rules.renew.phrase) | Out-Null
        }
    }

    # Step 1: the key in the TPM, its certificate, and a probe. No TPM is the signer's own named refusal; no software key is made.
    if ($null -eq $pair) {
        Write-KeyRecord -StateDir $StateDir -Record ([ordered]@{ step = 'making-key'; client_id = $in.client_id; started_at = [datetime]::UtcNow.ToString('o'); old_thumbprint = $current; old_signer = [string] $V['signer']; new_signer = $signerName })
        try { $pair = $Clients.signer.New($V, $signerName) }
        catch {
            $why = $_.Exception.GetBaseException().Message
            throw (New-Refusal $(if ($why -match 'refused: ([a-z0-9-]+):') { $Matches[1] } else { 'key-not-made' }) "$(if ($why -like 'refused:*') { $why } else { "refused: the new key could not be made: $why" }). Nothing was sent and the old key goes on")
        }
        $newThumb = ([string] $pair.Info.Thumbprint).ToUpperInvariant()
    }
    $record = [ordered]@{ step = 'key-made'; client_id = $in.client_id; started_at = $(if ($resumed -and $record -and $record['started_at']) { [string] $record['started_at'] } else { [datetime]::UtcNow.ToString('o') }); old_thumbprint = $(if ($resumed -and $record -and $local -ccontains [string] $record['old_thumbprint']) { [string] $record['old_thumbprint'] } else { $current }); old_signer = $(if ($resumed -and $record) { [string] $record['old_signer'] } else { [string] $V['signer'] }); new_signer = $signerName; new_thumbprint = $newThumb }
    Write-KeyRecord -StateDir $StateDir -Record $record
    Assert-KeyProbe -Pair $pair -V $V
    Write-StampLog "stamp key: step 1 of 4: $(if ($resumed) { 'the key an earlier run made is used again' } else { 'a new key was made' }) with the $signerName signer; certificate $newThumb, until $($pair.Info.Certificate.NotAfter.ToUniversalTime().ToString('yyyy-MM-dd')); it signed a probe"

    # Step 2: the ONE application with its certificates, read again now; the old rows as read plus the new one; read back.
    $views = @(Get-KeyRowViews -Application (Get-KeyApplication -Client $client -ObjectId $in.object_id))
    if (@($views | Where-Object { $_.thumbprint -ceq $newThumb }).Count -eq 0) {
        Assert-KeyRowsReadable -Views $views
        $record.step = 'uploading'; Write-KeyRecord -StateDir $StateDir -Record $record
        $rows = @($views | ForEach-Object { ConvertTo-KeyRowAsRead -Row $_.row }) + @(New-KeyRow -Certificate $pair.Info.Certificate -Name $Name)
        $after = @(Send-KeyRows -Client $client -ObjectId $in.object_id -Rows $rows -Clock $Clients.clock -Expect (@($views | ForEach-Object { $_.thumbprint }) + @($newThumb)))
        Assert-KeyRowsKept -Expected (@($views) + @([pscustomobject]@{ thumbprint = $newThumb; name = $Name })) -After $after -NewThumbprint $newThumb
        Write-StampLog "stamp key: step 2 of 4: the new certificate is on the stamp identity; $($views.Count) row(s) before, $($after.Count) after, every old one still there"
        $views = $after
    } else { Write-StampLog "stamp key: step 2 of 4: the new certificate is on the stamp identity already ($($views.Count) row(s)); nothing sent" }
    $Readback.counts.identity_certificates = $views.Count
    $record.step = 'proving'; Write-KeyRecord -StateDir $StateDir -Record $record

    # Step 3: the new key alone signs in for every resource. Until this has passed, nothing on this PC points at the new key.
    $null = Wait-KeyAccepted -Clients $Clients -V $V -Pair $pair
    Write-StampLog 'stamp key: step 3 of 4: the new key signs in'

    # Step 4: the values file, two keys, a copy beside it, read back. A file that can't be written leaves the old key in use.
    $record.step = 'switching'; Write-KeyRecord -StateDir $StateDir -Record $record
    try { $written = Set-ValuesFileSigner -Path ([string] $V.values_path) -Signer $signerName -Thumbprint $newThumb }
    catch { throw (New-Refusal 'values-not-written' "refused: the values file could not be changed ($($_.Exception.Message -replace '^refused:\s*', '')). The old key goes on being used; run stamp key again when the file can be written") }
    $V['signer'] = $signerName; $V['signer_thumbprint'] = $newThumb
    $record.step = 'done'; $record['switched_at'] = [datetime]::UtcNow.ToString('o'); $record['old_removed'] = $false
    Write-KeyRecord -StateDir $StateDir -Record $record
    Write-StampLog "stamp key: step 4 of 4: the values file $(if ($written.changed) { "now names the $signerName signer and certificate $newThumb (the file as it was: $(Split-Path -Leaf ([string] $written.copy)) beside it, with the same access rules)" } else { "names the $signerName signer and certificate $newThumb already (an earlier run wrote it); it was not written again, and the copy beside it is the file as it was before that" })"

    # Step 5: what comes next. Nothing is removed here.
    $old = [string] $record.old_thumbprint
    $oldOnApp = ($old -and $old -cne $newThumb -and @($views | Where-Object { $_.thumbprint -ceq $old }).Count -gt 0)
    Write-StampLog $(if ($oldOnApp) { ([string] $rules.lines.next).Replace('{old}', $old) } else { [string] $rules.lines.next_no_old })
    return [ordered]@{ thumbprint = $newThumb; rows = $views.Count; resumed = $resumed }
}

function Invoke-StampKeyList {
    # stamp key -List: every computer on the identity: name, until when, which one is this one. Names on the terminal only.
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback)
    $in = Enter-KeyVerb -Clients $Clients -V $V -Readback $Readback
    $rules = $in.rules
    $views = @(Get-KeyRowViews -Application (Get-KeyApplication -Client $in.client -ObjectId $in.object_id))
    $current = [string] (Get-KeyHere -Clients $Clients -V $V).current   # this computer's own row only when its key is here
    $shown = $true
    foreach ($row in $views) {
        $until = if ($row.until) { $row.until.ToString('yyyy-MM-dd') } else { 'unknown' }
        $marks = @($(if ($current -and $row.thumbprint -ceq $current) { [string] $rules.name.this_computer }), $(if (-not $row.valid) { 'not valid now' })) | Where-Object { $_ }
        $shown = (Write-KeyTerminal ("{0,-52} until {1}{2}" -f (Get-KeyRowLabel -View $row), $until, $(if ($marks) { "   <- $($marks -join ', ')" } else { '' }))) -and $shown
    }
    $Readback.counts.identity_certificates = $views.Count
    $mine = @($views | Where-Object { $current -and $_.thumbprint -ceq $current }).Count
    Write-StampLog "stamp key: $($views.Count) computer row(s) on the stamp identity, $(@($views | Where-Object { $_.valid }).Count) valid now, $(@($views | Where-Object { -not $_.name }).Count) without a name of ours; $([string] $rules.name.this_computer) is $(if ($mine -eq 1) { 'among them' } else { 'NOT among them: run stamp key' })$(if (-not $shown) { '. No terminal: the names were not shown' })"
    Write-StampLog ([string] $rules.lines.locks)
    return [ordered]@{ rows = $views.Count; this_computer = ($mine -eq 1) }
}

function Remove-StampKey {
    <#
      .SYNOPSIS
      stamp key -Remove <name or thumbprint>. Never the row this computer uses now; never the last row that is still valid;
      this computer's OWN old key only when the newest plan on file was made with the new one. A typed word; PATCH the rest
      as read; GET and compare; one more token with the current key; only then the old key leaves this PC's store.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)] $Readback, [Parameter(Mandatory)][string] $StateDir, [Parameter(Mandatory)][AllowEmptyString()][string] $Target)
    $in = Enter-KeyVerb -Clients $Clients -V $V -Readback $Readback
    $rules = $in.rules; $client = $in.client
    if ([string]::IsNullOrWhiteSpace($Target)) { throw (New-Refusal 'key-remove-target' 'refused: say which one: stamp key -Remove <name or thumbprint> (stamp key -List shows them)') }
    $here = Get-KeyHere -Clients $Clients -V $V
    $current = [string] $here.current; $local = @($here.thumbprints)
    $views = @(Get-KeyRowViews -Application (Get-KeyApplication -Client $client -ObjectId $in.object_id))
    $hits = @(if ($Target -match '^[0-9A-Fa-f]{40}$') { $views | Where-Object { $_.thumbprint -ceq $Target.ToUpperInvariant() } } else { $views | Where-Object { $_.name -ceq $Target } })
    if ($hits.Count -eq 0) { throw (New-Refusal 'key-row-unknown' "refused: no row on the stamp identity has that name or thumbprint ($($views.Count) row(s) read; stamp key -List shows them). Nothing was sent") }
    if ($hits.Count -gt 1) { throw (New-Refusal 'key-row-ambiguous' "refused: $($hits.Count) rows have that name; give the thumbprint of the one to take off (stamp key -List shows the first characters; the Entra admin center shows all of it). Nothing was sent") }
    $gone = $hits[0]
    if (-not $current) { throw (New-Refusal 'key-remove-no-current' 'refused: the values file names no key that is on this computer, so the stamp can''t tell which row this computer uses, and could not prove afterwards that it still signs in. Run stamp key first. Nothing was sent') }
    if ($gone.thumbprint -ceq $current) { throw (New-Refusal 'key-remove-current' 'refused: that is the row this computer uses now. Nothing was sent') }
    $rest = @($views | Where-Object { $_.thumbprint -cne $gone.thumbprint -or $_.key_id -cne $gone.key_id })
    if (@($rest | Where-Object { $_.valid }).Count -eq 0) { throw (New-Refusal 'key-remove-last-valid' 'refused: that is the last row that is still valid; without it nobody could sign in as the stamp. Nothing was sent') }
    if (@($rest | Where-Object { $_.thumbprint -ceq $current }).Count -ne 1) { throw (New-Refusal 'key-remove-current-missing' 'refused: this computer''s own key is not on the stamp identity, so after a removal the stamp could not prove that it still signs in. Run stamp key first. Nothing was sent') }
    Assert-KeyRowsReadable -Views $rest

    # This computer's own old key only when that key lies in this PC's store. The record alone proves nothing: it may have
    # come along with a copied state folder.
    $record = Read-KeyRecord -StateDir $StateDir
    $own = ($local -ccontains $gone.thumbprint)
    if ($own) {
        # This computer's own old key: only when the newest plan on file was made with the key in use now. That plan proves
        # the stamp's own calls AND Terraform's sign-in with it.
        $plan = Get-LatestPlanRecord -StateDir $StateDir
        $planned = if ($null -ne $plan -and $plan.Contains('signer_thumbprint')) { ([string] $plan['signer_thumbprint']).ToUpperInvariant() } else { '' }
        if ($planned -cne $current) { throw (New-Refusal 'key-remove-no-plan' 'refused: that is this computer''s own old key, and the newest plan on file was not made with the new one. Run stamp plan first; then the old key can go. Nothing was sent') }
        Write-StampLog ([string] $rules.lines.own_old)
    } else { Write-StampLog ([string] $rules.lines.other_computer) }
    $null = Write-KeyTerminal "To take off: $(Get-KeyRowLabel -View $gone), until $(if ($gone.until) { $gone.until.ToString('yyyy-MM-dd') } else { 'unknown' })"
    Confirm-TypedPhrase -Name ([string] $rules.remove.phrase) | Out-Null

    $after = @(Send-KeyRows -Client $client -ObjectId $in.object_id -Rows @($rest | ForEach-Object { ConvertTo-KeyRowAsRead -Row $_.row }) -Clock $Clients.clock -Expect @($rest | ForEach-Object { $_.thumbprint }) -Gone $(if (@($rest | Where-Object { $_.thumbprint -ceq $gone.thumbprint }).Count -eq 0) { @($gone.thumbprint) } else { @() }))
    Assert-KeyRowsKept -Expected $rest -After $after
    if (@($after | Where-Object { $_.thumbprint -ceq $gone.thumbprint }).Count -gt 0) { throw (New-Refusal 'key-row-still-there' 'refused: the row is still on the stamp identity after the change; nothing on this PC was deleted') }
    $Readback.counts.identity_certificates = $after.Count
    Write-StampLog "stamp key: the row is off the stamp identity; $($views.Count) row(s) before, $($after.Count) after, every other one still there"

    # One more token with the key in use now, before anything leaves this PC.
    $pair = $Clients.signer.Pair($V, $false)
    $null = $Clients.signer.Token($V, $pair, [string] $rules.remove.proof_resource)
    Write-StampLog 'stamp key: the key in use now still signs in'
    $deleted = $false
    if ($local -ccontains $gone.thumbprint) {
        try { $deleted = [bool] $Clients.signer.Remove($V, $gone.thumbprint) } catch { $deleted = $false; Write-StampLog "stamp key: deleting the old key from this PC failed: $($_.Exception.GetBaseException().Message)" }
        if ($deleted) { Write-StampLog 'stamp key: the old key and its certificate are deleted from this PC' }
        else { Write-StampLog "WARNING: the old key is still on this PC. It can't sign in any more. $(([string] $rules.remove.by_hand).Replace('{thumbprint}', $gone.thumbprint))" }
    }
    if ($own -and $null -ne $record -and [string] $record['old_thumbprint'] -ceq $gone.thumbprint) { $record['old_removed'] = $true; Write-KeyRecord -StateDir $StateDir -Record $record }
    return [ordered]@{ rows = $after.Count; own = [bool] $own; deleted_here = $deleted }
}

function Get-StampSignInRow {
    <#
      .SYNOPSIS
      The status card's row "Stamp's own sign-in", read from the certificate ON THIS PC with no network call, so it shows also
      when the sign-in has ended: where the key is and until when; from data days before the end, that it ends and what to
      run; after the end, that it ended and what to run. Once a plan was made with a new key: that the old one can go.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V, [Parameter(Mandatory)][datetime] $ReadUtc, [datetime] $Now = [datetime]::UtcNow)
    $texts = (Get-ConnectRules).card.stamp_sign_in
    $pair = $null
    try { $pair = $Clients.signer.Find($V) } catch { $pair = $null }
    if ($null -eq $pair) { return (New-CardRow -Id 'stamp_sign_in' -Value $null -Text $null -Reason ([string] $texts.no_key_reason) -ReadUtc $ReadUtc) }
    $until = $pair.Info.Certificate.NotAfter.ToUniversalTime()
    $date = $until.ToString('yyyy-MM-dd')
    $days = ($until - $Now.ToUniversalTime()).TotalDays
    if ($days -le 0) { $word = $texts.ended }
    elseif ($days -le [int] $texts.warn_days) { $word = $texts.ends_soon }
    else {
        # Where the key lies is read from the KEY (its provider, as the signer read it), never from a signer's name.
        $place = Get-SignerNameOfProvider -ProviderName ([string] (Get-LiveField $pair.Info 'Provider'))
        if ($place -ceq 'tpm') { $word = $texts.chip }
        elseif ($place -ceq 'software') { $word = $texts.file }
        else { return (New-CardRow -Id 'stamp_sign_in' -Value $null -Text $null -Reason ([string] $texts.unknown_place_reason).Replace('{date}', $date) -ReadUtc $ReadUtc) }
    }
    $text = ([string] $word.text).Replace('{date}', $date)
    # The old key can go once a plan was made with the new one (and it has not been taken off yet).
    try {
        $stateDir = Resolve-PriorRecordsDir -Dir ([string] $V.state_dir)
        $record = Read-KeyRecord -StateDir $stateDir
        # Only an old key that lies in this PC's store is this computer's own old key (Get-KeyHere); a copied record proves nothing.
        if ($null -ne $record -and [string] $record['step'] -ceq 'done' -and -not [bool] $record['old_removed'] -and [string] $record['old_thumbprint'] -and (Get-KeyHere -Clients $Clients -V $V).thumbprints -ccontains ([string] $record['old_thumbprint']).ToUpperInvariant() -and [string] $record['old_thumbprint'] -cne [string] $record['new_thumbprint'] -and [string] $record['new_thumbprint'] -ceq (Get-KeyCurrentThumbprint -V $V)) {
            $plan = Get-LatestPlanRecord -StateDir $stateDir
            if ($null -ne $plan -and $plan.Contains('signer_thumbprint') -and ([string] $plan['signer_thumbprint']).ToUpperInvariant() -ceq (Get-KeyCurrentThumbprint -V $V)) { $text = "$text. $([string] $texts.old_can_go)" }
        }
    } catch { $null = $_ }   # the card never fails over a record it can't read
    return (New-CardRow -Id 'stamp_sign_in' -Value ([string] $word.value) -Text $text -Reason $null -ReadUtc $ReadUtc)
}
