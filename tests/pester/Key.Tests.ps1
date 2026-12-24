# stamp key (lib/identity/Key.ps1): this computer gets a new key in its TPM; -List; -Remove. End-to-end on the fake world, whose
# Graph is as strict as the real one here: a LIST answers keyCredentials rows with key null, the GET of ONE application carries
# the key, a PATCH replaces the whole list, and a new certificate is refused with AADSTS700027 for some tries. Each check has
# a twin that fails. No tenant, no real key: documentation values only.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:KeyRules = Get-StampData 'key'
    $script:Phrase = [string] (Get-StampData 'confirmations').phrases.key_remove
    $script:SavedConsole = $env:STAMP_FAKE_CONSOLE
    $env:STAMP_FAKE_CONSOLE = '1'   # the terminal-only lines (names of computers) go to standard output in the fake world
    function Invoke-Key { param($World, [string[]] $Extra = @(), [string[]] $Typed = @()) return (Invoke-Stamp -Verb key -Values $World.values -ExtraArgs $Extra -Typed $Typed) }
    function Get-WorldValues { param($World) return (Get-Content -LiteralPath $World.values -Raw | ConvertFrom-Json -AsHashtable) }
    function Get-AppRows { return @((Read-FakeState).apps[0].keyCredentials) }
    function Get-StoreCount { return @(Get-FakeSignerCertificates).Count }
    function Test-FakeSignIn {
        # Does this key sign in as the stamp right now? The fake token endpoint, as strict as Entra (the app must carry the certificate, inside its dates).
        param([string] $Thumbprint)
        $c = @(Get-FakeSignerCertificates | Where-Object { $_.Thumbprint -eq $Thumbprint })
        if ($c.Count -ne 1) { return $false }
        try { return [bool] (Request-FakeStampToken -Thumbprint $Thumbprint -Certificate $c[0] -Resource 'graph') } catch { return $false }
    }
    function Get-StateText {
        # Everything the run left on disk under state_dir (read-backs, run bundles, key.json), as one text.
        param($World)
        return ((Get-ChildItem -LiteralPath $World.state -Recurse -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n")
    }
}
AfterAll { $env:STAMP_FAKE_CONSOLE = $script:SavedConsole }

Describe 'stamp key moves a software key into the TPM (end-to-end)' {
    BeforeAll {
        $script:w = New-TestWorld
        $script:old = [string] $w.valuesObject.signer_thumbprint
        if (-not $IsWindows) { [System.IO.File]::SetUnixFileMode($w.values, [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite) }
        $script:before = Get-WorldValues $w
        $script:beforeText = Get-Content -LiteralPath $w.values -Raw
        $script:r = Invoke-Key -World $w -Extra @('-Name', 'DESK-ALPHA')
        $script:after = Get-WorldValues $w
        $script:rows = @(Get-AppRows)
    }
    It 'ends well, in the order of the steps: key made, PATCH, tokens with the new key, and only then the values file' {
        $r.exit | Should -Be 0 -Because $r.output
        foreach ($n in 1..4) { $r.output | Should -Match "stamp key: step $n of 4" }
        $s = Read-FakeState
        $calls = @($s.calls)
        $made = [array]::IndexOf($calls, 'signer new tpm'); $patch = @($calls | Where-Object { $_ -like 'PATCH applications*' })
        $made | Should -BeGreaterOrEqual 0
        $patch.Count | Should -Be 1
        [array]::IndexOf($calls, $patch[0]) | Should -BeGreaterThan $made
        @($s.token_calls) | Should -Be @("graph $($after.signer_thumbprint)", "arm $($after.signer_thumbprint)", "storage $($after.signer_thumbprint)") -Because 'a token for every resource the stamp identity asks for, Azure Storage included, with the new key alone'
    }
    It 'both rows are on the app after step 2, the old one as it was read' {
        $rows.Count | Should -Be 2
        [string] $rows[0].customKeyIdentifier | Should -Be $old
        [string] $rows[0].displayName | Should -Be "stamp signer $old"
        [string] $rows[1].customKeyIdentifier | Should -Be ([string] $after.signer_thumbprint)
        [string] $rows[1].displayName | Should -Be 'stamp computer DESK-ALPHA'
    }
    It 'the old key still signs in, and so does the new one' {
        Test-FakeSignIn -Thumbprint $old | Should -BeTrue
        Test-FakeSignIn -Thumbprint ([string] $after.signer_thumbprint) | Should -BeTrue
    }
    It 'the values file changed in two keys only, and the file as it was lies beside it with the same access rights' {
        $after.signer | Should -Be 'tpm'
        $after.signer_thumbprint | Should -Not -Be $old
        @($after.Keys | Sort-Object) | Should -Be @($before.Keys | Sort-Object)
        foreach ($k in @($before.Keys)) { if ($k -notin 'signer', 'signer_thumbprint') { ($after[$k] | ConvertTo-Json -Compress -Depth 8) | Should -Be ($before[$k] | ConvertTo-Json -Compress -Depth 8) -Because "key $k" } }
        (Get-Content -LiteralPath "$($w.values).bak" -Raw) | Should -Be $beforeText
        if (-not $IsWindows) { [System.IO.File]::GetUnixFileMode("$($w.values).bak") | Should -Be ([System.IO.File]::GetUnixFileMode($w.values)) -Because 'the copy holds the same tenant ids' }
        else { (Get-Acl -LiteralPath "$($w.values).bak").Sddl | Should -Be (Get-Acl -LiteralPath $w.values).Sddl }
    }
    It 'it says what comes next, and removes nothing by itself' {
        $r.output | Should -Match ([regex]::Escape("Next: run stamp plan. When that plan is made, the old key can go: stamp key -Remove $old"))
        Get-StoreCount | Should -Be 2
        $rows.Count | Should -Be 2
    }
    It 'the name of the computer is on the terminal only: not in the log lines, the read-back, the run bundle or key.json' {
        $list = Invoke-Key -World $w -Extra @('-List')
        $list.exit | Should -Be 0 -Because $list.output
        $list.output | Should -Match 'DESK-ALPHA \([0-9A-F]{8}\.\.\.\)\s+until \d{4}-\d\d-\d\d\s+<- this computer'
        $list.output | Should -Match 'no name \([0-9A-F]{8}\.\.\.\)'
        @($list.lines | Where-Object { $_ -match '^\[stamp ' -and $_ -match 'DESK-ALPHA' }).Count | Should -Be 0
        (Get-StateText $w) | Should -Not -Match 'DESK-ALPHA'
        $list.output | Should -Match ([regex]::Escape([string] $KeyRules.lines.locks)) -Because 'the help of stamp key -List says what the run lock is'
        $list.output | Should -Match '2 computer row\(s\) on the stamp identity, 2 valid now, 1 without a name of ours; this computer is among them'
    }
    It 'no key, assertion or certificate body is anywhere on disk under state_dir' {
        $text = Get-StateText $w
        $text | Should -Not -Match 'MII[A-Za-z0-9+/]{40}'
        $text | Should -Not -Match 'eyJ[A-Za-z0-9_-]{20,}\.'
    }
    It 'plan runs with the new key and writes it into the plan record; bootstrap runs through with two certificates' {
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $plan = Get-LatestPlanRecord -StateDir $w.state
        [string] $plan.signer_thumbprint | Should -Be ([string] $after.signer_thumbprint)
        $b = Invoke-Stamp -Verb bootstrap -Values $w.values
        $b.exit | Should -Be 0 -Because $b.output
        @(Get-AppRows).Count | Should -Be 2 -Because 'bootstrap never adds a certificate'
    }
    It 'with a third certificate (another computer) plan and bootstrap still run through' {
        Edit-FakeState { param($s) $s.apps[0].keyCredentials = @($s.apps[0].keyCredentials) + @((ConvertTo-FakeKeyCredential -Certificate (New-FakeOtherComputerCertificate) -DisplayName 'stamp computer LAB-TWO')) }
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb bootstrap -Values $w.values).exit | Should -Be 0
        @(Get-AppRows).Count | Should -Be 3
    }
}

Describe 'the PATCH is built from the GET of ONE application, never from the list (unit on the fake Graph, twins)' {
    BeforeAll {
        $script:w = New-TestWorld
        $script:clients = New-FakeClients
        $script:objectId = [string] (Read-FakeState).apps[0].id
        $script:displayName = [string] (Get-StampData 'bootstrap').display_name
    }
    It 'the fake is strict: the list answers key null, the single GET carries the key' {
        $listed = @(Find-StampApplications -Client $clients.bootstrap -DisplayName $displayName)
        @(Get-KeyRowViews -Application $listed[0] | Where-Object { $_.has_key }).Count | Should -Be 0
        @(Get-KeyRowViews -Application (Get-KeyApplication -Client $clients.bootstrap -ObjectId $objectId) | Where-Object { -not $_.has_key }).Count | Should -Be 0
    }
    It 'twin: rows taken from the list are refused before anything is sent (key-row-unreadable)' {
        $listed = @(Find-StampApplications -Client $clients.bootstrap -DisplayName $displayName)
        $writes = [int] (Read-FakeState).bootstrap_writes
        $e = { Assert-KeyRowsReadable -Views @(Get-KeyRowViews -Application $listed[0]) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'key-row-unreadable'
        [int] (Read-FakeState).bootstrap_writes | Should -Be $writes
    }
    It 'twin: a PATCH built from the list read loses the old row (the list has no key to send back), and the read-back says so' {
        $listed = @(Find-StampApplications -Client $clients.bootstrap -DisplayName $displayName)
        $views = @(Get-KeyRowViews -Application $listed[0])
        $new = New-FakeSignerPair -SignerName 'tpm' -Days 360
        # What a builder without the guard would send: the rows it can send (none carries a key) plus the new one.
        $rows = @($views | Where-Object { $_.has_key } | ForEach-Object { ConvertTo-KeyRowAsRead -Row $_.row }) + @(New-KeyRow -Certificate $new.Info.Certificate -Name 'DESK-ALPHA')
        $after = @(Send-KeyRows -Client $clients.bootstrap -ObjectId $objectId -Rows $rows)
        $after.Count | Should -Be 1 -Because 'the PATCH replaced the whole list'
        $e = { Assert-KeyRowsKept -Expected (@($views) + @([pscustomobject]@{ thumbprint = [string] $new.Info.Thumbprint; name = 'DESK-ALPHA' })) -After $after -NewThumbprint ([string] $new.Info.Thumbprint) } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'key-row-lost'
        $e.Exception.Message | Should -Match '1 certificate row\(s\) that should be on the stamp identity are missing'
    }
    It 'twin: a row the single GET returns without its key refuses the whole verb with no key made and nothing sent' {
        $w2 = New-TestWorld
        Edit-FakeState { param($s) $s.key_single_get_without_key = $true }
        $r = Invoke-Key -World $w2
        $r.exit | Should -Be 2
        (Get-LatestReadback $w2).refusal | Should -Be 'key-row-unreadable'
        Get-StoreCount | Should -Be 1
        @((Read-FakeState).calls | Where-Object { $_ -like 'PATCH applications*' }).Count | Should -Be 0
    }
}

Describe 'stopped after each step, then run again: it ends right, with one new row and one new key' {
    It 'stopped at <stop>: the old key works after the stop; the next run finishes; never a third key or a second row' -ForEach @(
        @{ stop = 'new-after'; rowsAfterStop = 1 }, @{ stop = 'patch-before'; rowsAfterStop = 1 }, @{ stop = 'patch-after'; rowsAfterStop = 2 }, @{ stop = 'token'; rowsAfterStop = 2 }, @{ stop = 'values'; rowsAfterStop = 2 }
    ) {
        $w = New-TestWorld
        $old = [string] $w.valuesObject.signer_thumbprint
        $hash = (Get-FileHash -LiteralPath $w.values).Hash
        if ($stop -ceq 'values') { New-Item -ItemType Directory -Path "$($w.values).new" | Out-Null }   # the new file can't be written
        else { Edit-FakeState { param($s) $s.key_stop_at = $stop } }
        $first = Invoke-Key -World $w
        $first.exit | Should -Not -Be 0 -Because $first.output
        if ($stop -ceq 'values') { (Get-LatestReadback $w).refusal | Should -Be 'values-not-written'; Remove-Item -LiteralPath "$($w.values).new" -Recurse -Force }
        (Get-FileHash -LiteralPath $w.values).Hash | Should -Be $hash -Because 'a stop before the last step leaves the values file as it was'
        Test-FakeSignIn -Thumbprint $old | Should -BeTrue -Because 'a stop at any point leaves a key that works'
        @(Get-AppRows).Count | Should -Be $rowsAfterStop
        Get-StoreCount | Should -Be 2
        # plan's identity check and bootstrap's read-back pass in between, with one certificate or two
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb bootstrap -Values $w.values).exit | Should -Be 0
        # the same command goes on from there
        $second = Invoke-Key -World $w
        $second.exit | Should -Be 0 -Because $second.output
        $second.output | Should -Match 'the key an earlier run made is used again'
        Get-StoreCount | Should -Be 2 -Because 'never a third key'
        $rows = @(Get-AppRows)
        $rows.Count | Should -Be 2 -Because 'never a second new row'
        $v = Get-WorldValues $w
        $v.signer | Should -Be 'tpm'
        [string] $rows[1].customKeyIdentifier | Should -Be ([string] $v.signer_thumbprint)
        @((Read-FakeState).calls | Where-Object { $_ -like 'PATCH applications*' }).Count | Should -Be 1 -Because 'one PATCH over both runs'
        @((Read-FakeState).calls | Where-Object { $_ -ceq 'signer new tpm' }).Count | Should -Be 1
        Test-FakeSignIn -Thumbprint ([string] $v.signer_thumbprint) | Should -BeTrue
    }
    It 'twin: without the record of the stopped run, the next run would make a third key (so the record is what prevents it)' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.key_stop_at = 'patch-before' }
        (Invoke-Key -World $w).exit | Should -Not -Be 0
        Remove-Item -LiteralPath (Join-Path $w.state ([string] $KeyRules.record_file)) -Force
        (Invoke-Key -World $w).exit | Should -Be 0
        Get-StoreCount | Should -Be 3
    }
}

Describe 'the day after the end: no sign-in of the stamp works, and stamp key still ends with one that does' {
    BeforeAll {
        $script:w = New-TestWorld
        # The one certificate of this world ended yesterday: in the store, on the app, and named by the values file.
        $null = Remove-FakeSignerCertificate -Thumbprint ([string] $w.valuesObject.signer_thumbprint)
        $ended = New-FakeSignerPair -EndedDaysAgo 1
        Edit-FakeState { param($s) $s.apps[0].keyCredentials = @((ConvertTo-FakeKeyCredential -Certificate $ended.Info.Certificate -DisplayName "stamp signer $($ended.Info.Thumbprint)")) }
        Set-TestValues -World $w -Changes @{ signer_thumbprint = [string] $ended.Info.Thumbprint }
        $script:endedThumb = [string] $ended.Info.Thumbprint
    }
    It 'before: the old key does not sign in, and plan refuses by name and names stamp key' {
        Test-FakeSignIn -Thumbprint $endedThumb | Should -BeFalse
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'signer-certificate-dates'
        $p.output | Should -Match 'run stamp key'
    }
    It 'stamp key ends well under the operator''s sign-in alone: no token was asked for with the ended key' {
        Edit-FakeState { param($s) $s.token_calls = @() }   # the check above asked once with the ended key; count from here
        $r = Invoke-Key -World $w
        $r.exit | Should -Be 0 -Because $r.output
        $v = Get-WorldValues $w
        @((Read-FakeState).token_calls | Where-Object { $_ -like "* $endedThumb" }).Count | Should -Be 0
        Test-FakeSignIn -Thumbprint ([string] $v.signer_thumbprint) | Should -BeTrue
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
    }
}

Describe 'the key is gone from this PC, or this is another computer with a values file and no key' {
    It '<case>: stamp key ends with a working sign-in and leaves the other row alone' -ForEach @(@{ case = 'key gone from this PC' }, @{ case = 'another computer' }) {
        $w = New-TestWorld
        $named = [string] $w.valuesObject.signer_thumbprint
        if ($case -ceq 'another computer') {
            # The values file came from the first computer: the row it names belongs to a key that was never on this PC.
            $other = New-FakeOtherComputerCertificate
            Edit-FakeState { param($s) $s.apps[0].keyCredentials = @((ConvertTo-FakeKeyCredential -Certificate $other -DisplayName 'stamp computer FIRST-PC')) }
            Set-TestValues -World $w -Changes @{ signer_thumbprint = [string] $other.Thumbprint }
            $named = [string] $other.Thumbprint
        }
        $null = Remove-FakeSignerCertificate -Thumbprint ([string] $w.valuesObject.signer_thumbprint)
        Get-StoreCount | Should -Be 0
        $noKey = Invoke-Stamp -Verb plan -Values $w.values
        $noKey.exit | Should -Not -Be 0 -Because "no key here: the stamp can't sign in"
        $noKey.output | Should -Match 'software-signer-cert-missing'
        $r = Invoke-Key -World $w -Extra @('-Name', 'SECOND-PC')
        $r.exit | Should -Be 0 -Because $r.output
        $v = Get-WorldValues $w
        $rows = @(Get-AppRows)
        $rows.Count | Should -Be 2
        [string] $rows[0].customKeyIdentifier | Should -Be $named -Because 'the other row is sent back as read'
        Test-FakeSignIn -Thumbprint ([string] $v.signer_thumbprint) | Should -BeTrue
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
    }
}

Describe 'Entra needs time for a new certificate: only AADSTS700027 is asked again, for the minutes in data' {
    It 'accepted after three tries: three waits of the data seconds, then it ends well' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.key_proof_lag = 3 }
        $r = Invoke-Key -World $w
        $r.exit | Should -Be 0 -Because $r.output
        @((Read-FakeState).calls | Where-Object { $_ -ceq "sleep $([int] $KeyRules.proof.wait_seconds)" }).Count | Should -Be 3
    }
    It 'never accepted: it stops after the data minutes, the values file is unchanged, the old key works; a later run goes on without a third key' {
        $w = New-TestWorld
        $old = [string] $w.valuesObject.signer_thumbprint
        $hash = (Get-FileHash -LiteralPath $w.values).Hash
        Edit-FakeState { param($s) $s.key_never_accepted = $true }
        $r = Invoke-Key -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'key-not-accepted'
        $slept = @((Read-FakeState).calls | Where-Object { $_ -like 'sleep *' } | ForEach-Object { [int] ($_ -split ' ')[1] } | Measure-Object -Sum).Sum
        $slept | Should -Be ([int] $KeyRules.proof.minutes * 60) -Because 'the cap is data'
        (Get-FileHash -LiteralPath $w.values).Hash | Should -Be $hash
        Test-FakeSignIn -Thumbprint $old | Should -BeTrue
        Edit-FakeState { param($s) $s.key_never_accepted = $false }
        (Invoke-Key -World $w).exit | Should -Be 0
        Get-StoreCount | Should -Be 2
        @(Get-AppRows).Count | Should -Be 2
    }
    It 'twin: any other error stops at once, with no wait' {
        $w = New-TestWorld
        $hash = (Get-FileHash -LiteralPath $w.values).Hash
        Edit-FakeState { param($s) $s.key_proof_error = 'AADSTS700016: Application with identifier was not found in the directory.' }
        $r = Invoke-Key -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'key-proof-failed'
        @((Read-FakeState).calls | Where-Object { $_ -like 'sleep *' }).Count | Should -Be 0
        (Get-FileHash -LiteralPath $w.values).Hash | Should -Be $hash
    }
}

Describe 'two PCs at once: the read-back finds the row that is missing and names it' {
    It 'another computer''s PATCH lands right after ours: refused as key-row-lost, this computer''s new row named on the terminal, the values file unchanged; the next run puts the row back' {
        $w = New-TestWorld
        $hash = (Get-FileHash -LiteralPath $w.values).Hash
        Edit-FakeState { param($s) $s.key_other_pc_patch = $true }
        $r = Invoke-Key -World $w
        $r.exit | Should -Be 2 -Because $r.output
        (Get-LatestReadback $w).refusal | Should -Be 'key-row-lost'
        $r.output | Should -Match 'MISSING after the change: this computer, the new row'
        (Get-FileHash -LiteralPath $w.values).Hash | Should -Be $hash
        @(Get-AppRows).Count | Should -Be 2 -Because 'the old row and the other computer''s'
        $again = Invoke-Key -World $w
        $again.exit | Should -Be 0 -Because $again.output
        $rows = @(Get-AppRows)
        $rows.Count | Should -Be 3 -Because 'the old row, the other computer''s, and ours: nobody''s row was dropped'
        @($rows | Where-Object { [string] $_.displayName -ceq 'stamp computer OTHER-PC' }).Count | Should -Be 1
        Get-StoreCount | Should -Be 2
    }
}

Describe 'names, and a PC without a TPM' {
    It 'a name outside the rule is refused before anything is read' {
        $w = New-TestWorld
        $r = Invoke-Key -World $w -Extra @('-Name', 'bad/name')
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'key-name-shape'
        Get-StoreCount | Should -Be 1
    }
    It 'a name another computer already has is refused with no key made and nothing sent; this computer may keep its own name' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.apps[0].keyCredentials = @($s.apps[0].keyCredentials) + @((ConvertTo-FakeKeyCredential -Certificate (New-FakeOtherComputerCertificate) -DisplayName 'stamp computer LAB-TWO')) }
        $r = Invoke-Key -World $w -Extra @('-Name', 'LAB-TWO')
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'key-name-in-use'
        Get-StoreCount | Should -Be 1
        @((Read-FakeState).calls | Where-Object { $_ -like 'PATCH applications*' }).Count | Should -Be 0
        (Invoke-Key -World $w -Extra @('-Name', 'DESK-ALPHA')).exit | Should -Be 0
        (Invoke-Key -World $w -Extra @('-Name', 'DESK-ALPHA')).exit | Should -Be 0 -Because 'a renewal on the same computer keeps its name'
        @(Get-AppRows | Where-Object { [string] $_.displayName -ceq 'stamp computer DESK-ALPHA' }).Count | Should -Be 2
    }
    It 'no TPM: refused by the signer''s own name, no software key is made, nothing is sent' {
        $w = New-TestWorld
        Edit-FakeState { param($s) $s.no_tpm = $true }
        $r = Invoke-Key -World $w
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'tpm-signer-unavailable'
        Get-StoreCount | Should -Be 1
        @((Read-FakeState).calls | Where-Object { $_ -like 'PATCH applications*' }).Count | Should -Be 0
    }
}

Describe 'stamp key -Remove' {
    BeforeAll {
        $script:w = New-TestWorld
        $script:old = [string] $w.valuesObject.signer_thumbprint
        (Invoke-Key -World $w -Extra @('-Name', 'DESK-ALPHA')).exit | Should -Be 0
        $script:new = [string] (Get-WorldValues $w).signer_thumbprint
        $other = New-FakeOtherComputerCertificate
        $script:otherThumb = [string] $other.Thumbprint
        Edit-FakeState { param($s) $s.apps[0].keyCredentials = @($s.apps[0].keyCredentials) + @((ConvertTo-FakeKeyCredential -Certificate $other -DisplayName 'stamp computer LAB-TWO')) }
    }
    It 'the row this computer uses now is refused, by name and by thumbprint; nothing is sent' {
        foreach ($t in 'DESK-ALPHA', $new) {
            $r = Invoke-Key -World $w -Extra @('-Remove', $t) -Typed @($Phrase)
            $r.exit | Should -Be 2
            (Get-LatestReadback $w).refusal | Should -Be 'key-remove-current'
        }
        @(Get-AppRows).Count | Should -Be 3
    }
    It 'this computer''s own old key is refused while the newest plan was not made with the new one' {
        $r = Invoke-Key -World $w -Extra @('-Remove', $old) -Typed @($Phrase)
        $r.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'key-remove-no-plan'
        @(Get-AppRows).Count | Should -Be 3
        Get-StoreCount | Should -Be 2
    }
    It 'a name or thumbprint nobody has is refused; a wrong typed word sends nothing' {
        (Invoke-Key -World $w -Extra @('-Remove', 'NOBODY') -Typed @($Phrase)).exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'key-row-unknown'
        (Invoke-Key -World $w -Extra @('-Remove', 'LAB-TWO') -Typed @('yes')).exit | Should -Be 2
        @(Get-AppRows).Count | Should -Be 3
    }
    It 'after a plan made with the new key the status card says the old key can go, and -Remove takes it off: the rest untouched, one more token with the current key, then the old key leaves this PC' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        $st = Invoke-Stamp -Verb status -Values $w.values
        $st.output | Should -Match "status: Stamp's own sign-in: In this PC's security chip, until \d{4}-\d\d-\d\d\. The old key can go now: stamp key -Remove"
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0   # the newest plan on file is made with the new key
        $before = @(Get-AppRows | Where-Object { [string] $_.customKeyIdentifier -ne $old } | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 6 })
        Edit-FakeState { param($s) $s.token_calls = @() }
        $r = Invoke-Key -World $w -Extra @('-Remove', $old) -Typed @($Phrase)
        $r.exit | Should -Be 0 -Because $r.output
        $rows = @(Get-AppRows)
        $rows.Count | Should -Be 2
        @($rows | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 6 }) | Should -Be $before -Because 'the rest is sent back as read'
        @((Read-FakeState).token_calls) | Should -Be @("graph $new")
        Get-StoreCount | Should -Be 1
        @(Get-FakeSignerCertificates)[0].Thumbprint | Should -Be $new
        $r.output | Should -Match 'the old key and its certificate are deleted from this PC'
        (Invoke-Stamp -Verb status -Values $w.values).output | Should -Not -Match 'The old key can go now'
    }
    It 'another computer''s row: it says what that means, asks for the word, and takes it off; the rest untouched, nothing deleted here' {
        $r = Invoke-Key -World $w -Extra @('-Remove', 'LAB-TWO') -Typed @($Phrase)
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match ([regex]::Escape([string] $KeyRules.lines.other_computer))
        $rows = @(Get-AppRows)
        $rows.Count | Should -Be 1
        [string] $rows[0].customKeyIdentifier | Should -Be $new
        Get-StoreCount | Should -Be 1
    }
    It 'the last row that is still valid is never taken off' {
        # This computer's key has ended; the only valid row is another computer's.
        $w2 = New-TestWorld
        $null = Remove-FakeSignerCertificate -Thumbprint ([string] $w2.valuesObject.signer_thumbprint)
        $ended = New-FakeSignerPair -EndedDaysAgo 1
        $valid = New-FakeOtherComputerCertificate
        Edit-FakeState { param($s) $s.apps[0].keyCredentials = @((ConvertTo-FakeKeyCredential -Certificate $ended.Info.Certificate -DisplayName 'stamp computer DESK-ALPHA'), (ConvertTo-FakeKeyCredential -Certificate $valid -DisplayName 'stamp computer LAB-TWO')) }
        Set-TestValues -World $w2 -Changes @{ signer_thumbprint = [string] $ended.Info.Thumbprint }
        $r = Invoke-Key -World $w2 -Extra @('-Remove', 'LAB-TWO') -Typed @($Phrase)
        $r.exit | Should -Be 2
        (Get-LatestReadback $w2).refusal | Should -Be 'key-remove-last-valid'
        @(Get-AppRows).Count | Should -Be 2
    }
    It 'a store that refuses the delete: the row is off, and the text says how to delete the key by hand' {
        $w3 = New-TestWorld
        $old3 = [string] $w3.valuesObject.signer_thumbprint
        (Invoke-Key -World $w3).exit | Should -Be 0
        (Invoke-Stamp -Verb plan -Values $w3.values).exit | Should -Be 0
        Edit-FakeState { param($s) $s.key_store_delete_fails = $true }
        $r = Invoke-Key -World $w3 -Extra @('-Remove', $old3) -Typed @($Phrase)
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match 'the old key is still on this PC'
        $r.output | Should -Match 'Remove-Item -DeleteKey'
        @(Get-AppRows).Count | Should -Be 1
    }
}

Describe 'the status card''s row "Stamp''s own sign-in" (unit: the certificate on this PC, no network call)' {
    BeforeAll {
        $script:w = New-TestWorld
        $script:V = Get-StampValues -Path $w.values
        $script:texts = (Get-StampData 'connect').card.stamp_sign_in
        $script:now = [datetime]::UtcNow
        function New-OnlySignerClients {
            # A client set with NOTHING but the signer: any network call would fail on a member that is not there.
            param([string] $SignerName, [double] $DaysLeft, [string] $Provider = [string] (Get-SignerSettings).$SignerName.provider)
            $rsa = [System.Security.Cryptography.RSA]::Create(2048)
            $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=card test', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $cert = $req.CreateSelfSigned($script:now.AddDays(-40), $script:now.AddDays($DaysLeft))
            $pair = [pscustomobject]@{ Signer = [pscustomobject]@{ Name = $SignerName }; Info = [pscustomobject]@{ Certificate = $cert; Thumbprint = $cert.Thumbprint; Provider = $Provider } }
            $signer = [pscustomobject]@{ P = $pair }
            $signer | Add-Member ScriptMethod Find { param($values) $null = $values; return $this.P }
            return [pscustomobject]@{ signer = $signer }
        }
    }
    It 'a TPM key with <days> day(s) left says <value>' -ForEach @(
        @{ days = 200; value = 'sign-in-chip'; text = "In this PC's security chip, until " }, @{ days = 15; value = 'sign-in-chip'; text = "In this PC's security chip, until " },
        @{ days = 14; value = 'sign-in-ends-soon'; text = "Stamp's own sign-in ends on " }, @{ days = 1; value = 'sign-in-ends-soon'; text = "Stamp's own sign-in ends on " },
        @{ days = 0; value = 'sign-in-ended'; text = "Stamp's own sign-in ended on " }, @{ days = -3; value = 'sign-in-ended'; text = "Stamp's own sign-in ended on " }
    ) {
        $row = Get-StampSignInRow -Clients (New-OnlySignerClients -SignerName 'tpm' -DaysLeft $days) -V $V -ReadUtc $now -Now $now
        $row.value | Should -Be $value
        $row.text | Should -BeLike "$text*"
        $row.label | Should -Be "Stamp's own sign-in"
        if ($value -ne 'sign-in-chip') { $row.text | Should -Match ': run stamp key$' }
    }
    It 'a software key says that it is a file on this PC; the warning days are data' {
        (Get-StampSignInRow -Clients (New-OnlySignerClients -SignerName 'software' -DaysLeft 20) -V $V -ReadUtc $now -Now $now).text | Should -BeLike 'A file on this PC, until *'
        [int] $texts.warn_days | Should -Be 14
    }
    It 'where the key lies is read from the key''s provider, never from the signer''s name (twin: a software signer holding a TPM key)' {
        $tpmProvider = [string] (Get-SignerSettings).tpm.provider; $softProvider = [string] (Get-SignerSettings).software.provider
        (Get-StampSignInRow -Clients (New-OnlySignerClients -SignerName 'software' -DaysLeft 200 -Provider $tpmProvider) -V $V -ReadUtc $now -Now $now).value | Should -Be 'sign-in-chip'
        (Get-StampSignInRow -Clients (New-OnlySignerClients -SignerName 'tpm' -DaysLeft 200 -Provider $softProvider) -V $V -ReadUtc $now -Now $now).value | Should -Be 'sign-in-file'
        $row = Get-StampSignInRow -Clients (New-OnlySignerClients -SignerName 'tpm' -DaysLeft 200 -Provider 'Some Other Provider') -V $V -ReadUtc $now -Now $now
        $row.value | Should -Be 'no-evidence' -Because 'a place the stamp does not know is no claim'
        $row.reason | Should -Match 'where it lies could not be read'
        Get-SignerNameOfProvider -ProviderName $tpmProvider | Should -Be 'tpm'
        Get-SignerNameOfProvider -ProviderName $softProvider | Should -Be 'software'
        Get-SignerNameOfProvider -ProviderName '' | Should -Be ''
    }
    It 'with both certificates in one store, each signer takes only the key that lies in its own provider' {
        $a = [pscustomobject]@{ Thumbprint = 'A' * 40; Place = [string] (Get-SignerSettings).software.provider }
        $b = [pscustomobject]@{ Thumbprint = 'B' * 40; Place = [string] (Get-SignerSettings).tpm.provider }
        $of = { param($Certificate) $Certificate.Place }
        @(Select-CertificatesInProvider -Certificates @($b, $a) -ProviderName ([string] (Get-SignerSettings).software.provider) -ProviderOf $of).Thumbprint | Should -Be @('A' * 40)
        @(Select-CertificatesInProvider -Certificates @($b, $a) -ProviderName ([string] (Get-SignerSettings).tpm.provider) -ProviderOf $of).Thumbprint | Should -Be @('B' * 40)
        @(Select-CertificatesInProvider -Certificates @($b) -ProviderName ([string] (Get-SignerSettings).software.provider) -ProviderOf $of).Count | Should -Be 0 -Because 'twin: the software signer never takes the TPM''s key'
        # The software signer's own code asks through that function, and refuses a named key in another provider by name.
        $code = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'signers' 'software.ps1') -Raw
        $code | Should -Match 'Select-CertificatesInProvider -ProviderName \(\[string\] \$settings\.provider\)'
        $code | Should -Match 'software-signer-wrong-provider'
    }
    It 'no key on this PC is no evidence with what to run, never a claim' {
        $none = [pscustomobject]@{ signer = [pscustomobject]@{} }
        $none.signer | Add-Member ScriptMethod Find { param($values) $null = $values; return $null }
        $row = Get-StampSignInRow -Clients $none -V $V -ReadUtc $now -Now $now
        $row.value | Should -Be 'no-evidence'
        $row.reason | Should -Match 'run stamp key'
    }
    It 'with every network read failing, stamp status still shows the row (end-to-end)' {
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        Edit-FakeState { param($s) $s.list_resources_throws = $true; $s.remote_sign_in = 'refused' }
        $st = Invoke-Stamp -Verb status -Values $w.values
        $st.output | Should -Match "status: Stamp's own sign-in: A file on this PC, until \d{4}-\d\d-\d\d"
        $card = (Get-LatestReadback $w).card
        @($card.rows | Where-Object { $_.id -eq 'stamp_sign_in' }).Count | Should -Be 1
        @($card.rows | Where-Object { $_.id -eq 'power' })[0].value | Should -Be 'no-evidence'
    }
    It 'the page gets the row with its tone and starts nothing: key is on the never list, and every value word has a tone' {
        $ui = Get-StampData 'ui'
        @($ui.never.verbs) | Should -Contain 'key'
        @($ui.actions.Keys | Where-Object { $ui.actions[$_] -is [System.Collections.IDictionary] -and [string] $ui.actions[$_]['verb'] -ceq 'key' }).Count | Should -Be 0
        foreach ($k in 'chip', 'file', 'ends_soon', 'ended') { $ui.desktop.value_tones.ContainsKey([string] $texts[$k].value) | Should -BeTrue }
        $ui.desktop.value_tones['sign-in-ends-soon'] | Should -Be 'warn'
        $ui.desktop.value_tones['sign-in-ended'] | Should -Be 'problem'
    }
}

Describe 'the values file writer changes two keys and nothing else (unit, twins)' {
    It 'writes signer and signer_thumbprint, keeps the key order, and leaves a copy; a bad thumbprint or signer name is refused with the file untouched' {
        $w = New-TestWorld
        $hash = (Get-FileHash -LiteralPath $w.values).Hash
        { Set-ValuesFileSigner -Path $w.values -Signer 'tpm' -Thumbprint 'not-a-thumbprint' } | Should -Throw '*values-thumbprint-shape*'
        { Set-ValuesFileSigner -Path $w.values -Signer '../x' -Thumbprint ('A' * 40) } | Should -Throw '*values-signer-shape*'
        (Get-FileHash -LiteralPath $w.values).Hash | Should -Be $hash
        $order = @((Get-Content -LiteralPath $w.values -Raw | ConvertFrom-Json).PSObject.Properties.Name)
        $r = Set-ValuesFileSigner -Path $w.values -Signer 'tpm' -Thumbprint ('a' * 40)
        @((Get-Content -LiteralPath $w.values -Raw | ConvertFrom-Json).PSObject.Properties.Name) | Should -Be $order
        (Get-WorldValues $w).signer_thumbprint | Should -BeExactly ('A' * 40)
        (Get-FileHash -LiteralPath $r.copy).Hash | Should -Be $hash
    }
    It 'Save-ValuesFileIds still never overwrites (left as it is, on purpose)' {
        $w = New-TestWorld
        $r = Save-ValuesFileIds -Path $w.values -Ids ([ordered]@{ signer = 'tpm' })
        @($r.differs) | Should -Be @('signer')
        (Get-WorldValues $w).signer | Should -Be 'software'
    }
}

Describe 'the real certificate store (Windows only)' -Skip:(-not $IsWindows) {
    It 'a software key is made, found among this PC''s own certificates, and deleted together with its private key' {
        $clientId = [guid]::NewGuid().ToString()
        $info = Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'store'; ClientId = $clientId; Create = $true; LifetimeDays = 1 }
        try {
            $mine = @(Get-LocalSignerCertificates -ClientId $clientId)
            $mine.Count | Should -Be 1
            $mine[0].Thumbprint | Should -Be $info.Thumbprint
            $mine[0].Signer | Should -Be 'software'
            $info.Provider | Should -Be ([string] (Get-SignerSettings).software.provider) -Because 'read from the key'
            Get-SignerKeyProviderName -Certificate $info.Certificate | Should -Be ([string] (Get-SignerSettings).software.provider)
            (Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'store'; ClientId = $clientId; AnyOf = @($info.Thumbprint) }).Thumbprint | Should -Be $info.Thumbprint
            @(Get-LocalSignerCertificates -ClientId ([guid]::NewGuid().ToString())).Count | Should -Be 0 -Because 'another client id''s certificates are not ours'
            $keyName = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($info.Certificate).Key.KeyName
            [System.Security.Cryptography.CngKey]::Exists($keyName) | Should -BeTrue
            Remove-LocalSignerCertificate -ClientId $clientId -Thumbprint $info.Thumbprint | Should -BeTrue
            @(Get-ChildItem Cert:\CurrentUser\My | Where-Object Thumbprint -eq $info.Thumbprint).Count | Should -Be 0
            [System.Security.Cryptography.CngKey]::Exists($keyName) | Should -BeFalse -Because 'the private key goes with the certificate'
            { Remove-LocalSignerCertificate -ClientId $clientId -Thumbprint $info.Thumbprint } | Should -Throw '*signer-cert-not-local*'
        }
        finally { Get-ChildItem Cert:\CurrentUser\My | Where-Object Thumbprint -eq $info.Thumbprint | Remove-Item -DeleteKey -Force -ErrorAction SilentlyContinue }
    }
    It 'a TPM key through the same path, where the runner has a TPM; else: skipped: no TPM' {
        $settings = (Get-SignerSettings).tpm
        if (-not (New-PlatformKeyProvider -Settings $settings).IsAvailable()) { Set-ItResult -Skipped -Because 'skipped: no TPM'; return }
        $clientId = [guid]::NewGuid().ToString()
        try { $info = Get-SignerInfo -Signer (Get-Signer tpm) -Options @{ ClientId = $clientId; Create = $true; LifetimeDays = 1 } }
        catch { Set-ItResult -Skipped -Because "skipped: no TPM (the provider is there but made no key: $($_.Exception.GetBaseException().GetType().Name))"; return }
        try {
            @(Get-LocalSignerCertificates -ClientId $clientId | Where-Object { $_.Signer -eq 'tpm' }).Count | Should -Be 1
            # Both kinds in one store: the software signer does not take the TPM's key, by thumbprint or from a list.
            { Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'store'; ClientId = $clientId; Thumbprint = $info.Thumbprint } } | Should -Throw '*software-signer-wrong-provider*'
            { Get-SignerInfo -Signer (Get-Signer software) -Options @{ KeySource = 'store'; ClientId = $clientId; AnyOf = @($info.Thumbprint) } } | Should -Throw '*software-signer-cert-missing*'
            Remove-LocalSignerCertificate -ClientId $clientId -Thumbprint $info.Thumbprint | Should -BeTrue
        }
        finally { Get-ChildItem Cert:\CurrentUser\My | Where-Object Thumbprint -eq $info.Thumbprint | Remove-Item -DeleteKey -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'on a host that is not Windows there is no store: nothing is local, and nothing is guessed' -Skip:($IsWindows) {
    It 'Get-LocalSignerCertificates returns nothing, and a delete is refused by name' {
        @(Get-LocalSignerCertificates -ClientId ([guid]::NewGuid().ToString())).Count | Should -Be 0
        { Remove-LocalSignerCertificate -ClientId ([guid]::NewGuid().ToString()) -Thumbprint ('A' * 40) } | Should -Throw '*signer-cert-not-local*'
    }
}

Describe 'what the operator reads matches the data' {
    BeforeAll { $script:readme = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw; $script:help = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'stamp.ps1') -Raw }
    It 'the README and the help text (the header of stamp.ps1) carry the sentence about the run lock, word for word from data' {
        $readme | Should -Match ([regex]::Escape([string] $KeyRules.lines.locks))
        ($help -replace '\s+', ' ') | Should -Match ([regex]::Escape([string] $KeyRules.lines.locks))
    }
    It 'the README names the copy of the values file among this PC''s files, the numbers in data, and what is not there yet' {
        $readme | Should -Match 'These files belong to this PC:\*\* the values file; its copy `<values file>\.bak`'
        $readme | Should -Match "certificate for $([int] (Get-StampData 'signers').tpm.certificate_lifetime_days) days"
        $readme | Should -Match "from $([int] (Get-StampData 'connect').card.stamp_sign_in.warn_days) days before the end"
        $readme | Should -Match "waits up to $([int] $KeyRules.proof.minutes) minutes"
        $readme | Should -Match 'does not check whether Terraform''s state is locked'
    }
    It 'the three uses are numbered steps with the exact lines' {
        foreach ($line in 'pwsh ./stamp.ps1 key -Values <path>', 'pwsh ./stamp.ps1 key -Name <a name for this computer> -Values <path>', 'pwsh ./stamp.ps1 key -List -Values <path>', 'pwsh ./stamp.ps1 key -Remove <name or thumbprint> -Values <path>') { $readme | Should -Match ([regex]::Escape($line)) }
    }
}
