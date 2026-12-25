# Part C: progress while a verb runs (stamp.ps1 -Progress <file>). Kinds: unit (the line patterns in data/terraform.json),
# a REAL child process through Invoke-TerraformProcess (tests/pester/fixtures/terraform/fake-terraform.ps1 stands in for the
# CLI: no terraform, no tenant), unit with a scripted reader (the confirm event), end-to-end on the fakes (stamp.ps1).
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    $script:P = (Get-StampData 'terraform').progress
    $script:FakeTerraform = Join-Path $PSScriptRoot 'fixtures' 'terraform' 'fake-terraform.ps1'
    function New-ProgressFile { return (Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-progress-" + [guid]::NewGuid().ToString('N').Substring(0, 8)) 'progress.jsonl') }
    function Read-ProgressEvents {
        param([Parameter(Mandatory)][string] $Path)
        if (-not (Test-Path -LiteralPath $Path)) { return @() }
        return @(Get-Content -LiteralPath $Path -Encoding utf8 | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable })
    }
    function New-FakeTerraformStartInfo {
        param([Parameter(Mandatory)][string] $ProgressPath, [double] $WaitSeconds = 20)
        $si = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        $si.UseShellExecute = $false; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true; $si.RedirectStandardInput = $true; $si.CreateNoWindow = $true
        foreach ($a in '-NoProfile', '-NonInteractive', '-File', $script:FakeTerraform) { $si.ArgumentList.Add($a) }
        $si.Environment['FAKE_TF_PROGRESS'] = $ProgressPath
        $si.Environment['FAKE_TF_WAIT_SECONDS'] = [string] $WaitSeconds
        return $si
    }
    function Invoke-ReadToEndFirst {
        # The twin of Invoke-TerraformProcess: the runner as it was before part C, reading standard output to the end and
        # only then handing the lines on.
        param([Parameter(Mandatory)][System.Diagnostics.ProcessStartInfo] $StartInfo)
        $p = [System.Diagnostics.Process]::new(); $p.StartInfo = $StartInfo
        try {
            $null = $p.Start(); $p.StandardInput.Close()
            $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
            $p.WaitForExit()
            $text = [string] $out.GetAwaiter().GetResult()
            foreach ($l in ($text -split "`r?`n")) { Write-TerraformProgressLine -Line $l }
            return [ordered]@{ exit = [int] $p.ExitCode; stdout = $text; stderr = [string] $err.GetAwaiter().GetResult() }
        } finally { $p.Dispose() }
    }
}

Describe 'C2 (unit): a line of terraform''s output becomes a resource event through the patterns in data/terraform.json' {
    AfterEach { Stop-StampProgress }
    It '<line> is <action> <state> <seconds>s for <id>' -ForEach @(
        @{ line = 'azurerm_resource_group.stamp: Creating...'; id = 'azurerm_resource_group.stamp'; action = 'create'; state = 'started'; seconds = 0 }
        @{ line = 'module.avd.azurerm_windows_virtual_machine.host[0]: Still creating... [10s elapsed]'; id = 'module.avd.azurerm_windows_virtual_machine.host[0]'; action = 'create'; state = 'working'; seconds = 10 }
        @{ line = 'module.avd.azurerm_windows_virtual_machine.host[0]: Still creating... [02m10s elapsed]'; id = 'module.avd.azurerm_windows_virtual_machine.host[0]'; action = 'create'; state = 'working'; seconds = 130 }
        @{ line = 'module.ca.azuread_conditional_access_policy.this["mfa-all"]: Creation complete after 1m5s [id=/policies/0000]'; id = 'module.ca.azuread_conditional_access_policy.this["mfa-all"]'; action = 'create'; state = 'done'; seconds = 65 }
        @{ line = 'module.avd.azurerm_virtual_desktop_host_pool.pool: Creation complete after 1h2m3s'; id = 'module.avd.azurerm_virtual_desktop_host_pool.pool'; action = 'create'; state = 'done'; seconds = 3723 }
        @{ line = 'module.intune.msgraph_resource.compliance: Modifying... [id=abc]'; id = 'module.intune.msgraph_resource.compliance'; action = 'update'; state = 'started'; seconds = 0 }
        @{ line = 'module.intune.msgraph_resource.compliance: Still modifying... [id=abc, 20s elapsed]'; id = 'module.intune.msgraph_resource.compliance'; action = 'update'; state = 'working'; seconds = 20 }
        @{ line = 'module.intune.msgraph_resource.compliance: Modifications complete after 2s [id=abc]'; id = 'module.intune.msgraph_resource.compliance'; action = 'update'; state = 'done'; seconds = 2 }
        @{ line = 'module.avd.azurerm_subnet.hosts: Destroying... [id=/subscriptions/x/y]'; id = 'module.avd.azurerm_subnet.hosts'; action = 'delete'; state = 'started'; seconds = 0 }
        @{ line = 'module.avd.azurerm_subnet.hosts: Still destroying... [id=/subscriptions/x/y, 01m00s elapsed]'; id = 'module.avd.azurerm_subnet.hosts'; action = 'delete'; state = 'working'; seconds = 60 }
        @{ line = 'module.avd.azurerm_subnet.hosts: Destruction complete after 11s'; id = 'module.avd.azurerm_subnet.hosts'; action = 'delete'; state = 'done'; seconds = 11 }
    ) {
        $e = ConvertTo-TerraformProgressEvent -Line $line
        $e | Should -Not -BeNullOrEmpty
        $e.id | Should -Be $id
        $e.action | Should -Be $action
        $e.state | Should -Be $state
        $e.seconds | Should -Be $seconds
        @($e.Keys | Sort-Object) | Should -Be @('action', 'id', 'seconds', 'state')
    }
    It 'a line that matches nothing makes no event and no error: <line>' -ForEach @(
        @{ line = '' }
        @{ line = 'Apply complete! Resources: 3 added, 0 changed, 0 destroyed.' }
        @{ line = '      + admin_password = "hunter2: Creating..."' }
        @{ line = 'secret value: Creating...' }
        @{ line = '  azurerm_resource_group.stamp: Creating...' }
        @{ line = 'data.azurerm_client_config.current: Reading...' }
        @{ line = 'azurerm_resource_group.stamp (deposed object 1a2b3c4d): Destroying... [id=x]' }
        @{ line = 'azurerm_resource_group.stamp: Creating... and more' }
        @{ line = 'azurerm_resource_group.stamp: Creation complete after a while' }
    ) {
        { ConvertTo-TerraformProgressEvent -Line $line } | Should -Not -Throw
        ConvertTo-TerraformProgressEvent -Line $line | Should -BeNullOrEmpty
    }
    It 'a line longer than data max_line_length is not tried, even when it would match' {
        $long = ('a' * ([int] $P.max_line_length)) + ': Creating...'
        ConvertTo-TerraformProgressEvent -Line $long | Should -BeNullOrEmpty
        ConvertTo-TerraformProgressEvent -Line 'a: Creating...' | Should -Not -BeNullOrEmpty
    }
    It 'every pattern row names an action and a state the data lists, and takes the address from the start of the line' {
        @($P.patterns).Count | Should -BeGreaterThan 0
        foreach ($row in @($P.patterns)) {
            [string] $row.state | Should -BeIn @($P.states)
            [string] $row.action | Should -BeIn @('create', 'update', 'delete')
            [string] $row.pattern | Should -Match '^\^\(\?<address>\[A-Za-z0-9_\.\\-\\\[\\\]"\]\+\): '
            [string] $row.pattern | Should -Match '\$$'
        }
    }
    It 'with no progress file the line handler does nothing' {
        Test-StampProgress | Should -BeFalse
        { Write-TerraformProgressLine -Line 'azurerm_resource_group.stamp: Creating...' } | Should -Not -Throw
    }
}

Describe 'C2 (a real child process): Invoke-TerraformProcess reads standard output line by line as it comes and still returns the whole text' {
    AfterEach { Stop-StampProgress }
    It 'the first event is in the progress file BEFORE the process ends; the whole text, stderr and the exit code come back unchanged; a planted secret reaches no event' {
        $file = New-ProgressFile
        Start-StampProgress -Path $file
        $r = Invoke-TerraformProcess -StartInfo (New-FakeTerraformStartInfo -ProgressPath $file)
        # the child itself looked for the first event while it was still running, and said what it found
        $r.stdout | Should -Match 'FIRST-EVENT-SEEN-BEFORE-THE-END'
        $r.stdout | Should -Not -Match 'FIRST-EVENT-NOT-SEEN'
        $r.exit | Should -Be 3
        $r.stderr.Trim() | Should -Be 'Error: planted stderr line'
        $lines = @($r.stdout -split "`r?`n")
        $lines | Should -Be @(
            'module.avd.azurerm_virtual_network.stamp: Creating...', 'FIRST-EVENT-SEEN-BEFORE-THE-END', '      + admin_password = "PLANTED-SECRET-7c1e"', '      + description = PLANTED-SECRET-7c1e: Creating...',
            'PLANTED-SECRET-7c1e: Creating... but not from the start of a line an address could be',
            'module.avd.azurerm_virtual_network.stamp: Still creating... [00m10s elapsed]',
            'module.avd.azurerm_virtual_network.stamp: Creation complete after 1m5s [id=/subscriptions/PLANTED-ID-41aa/resourceGroups/rg]', 'Apply complete! no line end here')
        $events = @(Read-ProgressEvents -Path $file)
        @($events | ForEach-Object { "$($_.kind) $($_.id) $($_.action) $($_.state) $($_.seconds)" }) | Should -Be @(
            'resource module.avd.azurerm_virtual_network.stamp create started 0', 'resource module.avd.azurerm_virtual_network.stamp create working 10', 'resource module.avd.azurerm_virtual_network.stamp create done 65')
        foreach ($e in $events) { @($e.Keys | Sort-Object) | Should -Be @('action', 'id', 'kind', 'seconds', 'state', 'utc') }
        $raw = Get-Content -LiteralPath $file -Raw
        $raw | Should -Not -Match 'PLANTED'
        $raw | Should -Not -Match 'subscriptions|admin_password'
    }
    It 'twin: a runner that reads to the end first has no event while the process runs (the child says so)' {
        $file = New-ProgressFile
        Start-StampProgress -Path $file
        $r = Invoke-ReadToEndFirst -StartInfo (New-FakeTerraformStartInfo -ProgressPath $file -WaitSeconds 3)
        $r.stdout | Should -Match 'FIRST-EVENT-NOT-SEEN'
        $r.stdout | Should -Not -Match 'FIRST-EVENT-SEEN-BEFORE-THE-END'
    }
    It 'without a progress file the run is the same and nothing is written' {
        $file = New-ProgressFile
        $r = Invoke-TerraformProcess -StartInfo (New-FakeTerraformStartInfo -ProgressPath $file -WaitSeconds 0.2)
        $r.exit | Should -Be 3
        $r.stdout | Should -Match 'Apply complete! no line end here$'
        Test-Path -LiteralPath $file | Should -BeFalse
    }
    It 'a line handler that throws never reaches the run' {
        $file = New-ProgressFile
        $r = Invoke-TerraformProcess -StartInfo (New-FakeTerraformStartInfo -ProgressPath $file -WaitSeconds 0.2) -OnLine { param($Line) throw "handler broke on $Line" }
        $r.exit | Should -Be 3
        @($r.stdout -split "`r?`n").Count | Should -Be 8
    }
}

Describe 'C3 (unit): Confirm-TypedPhrase writes a confirm event with the phrase''s NAME before it reads the line' {
    AfterEach { Stop-StampProgress }
    It 'the event for <name> is in the file when the reader is called, and the words to type are not' -ForEach @(@{ name = 'apply' }, @{ name = 'undo' }, @{ name = 'undo_leaves_no_mfa' }, @{ name = 'undo_customer_enclave' }, @{ name = 'record_setting_as_found' }, @{ name = 'enforce_without_signin_evidence' }) {
        $file = New-ProgressFile
        Start-StampProgress -Path $file
        $phrase = [string] (Get-StampData 'confirmations').phrases[$name]
        $seen = [System.Collections.Generic.List[object]]::new()
        $reader = { param($prompt) Write-Debug "prompt: $prompt"; foreach ($l in @(Get-Content -LiteralPath $file -Encoding utf8 | Where-Object { $_ })) { $seen.Add(($l | ConvertFrom-Json -AsHashtable)) }; $phrase }.GetNewClosure()
        Confirm-TypedPhrase -Name $name -Reader $reader 6>$null | Should -BeTrue
        $seen.Count | Should -Be 1
        "$($seen[0].kind) $($seen[0].id) $($seen[0].state)" | Should -Be "confirm $name started"
        if ($phrase -ne $name) { (Get-Content -LiteralPath $file -Raw) | Should -Not -Match ([regex]::Escape($phrase)) }
    }
    It 'without -Progress a confirmation writes nothing and works as before' {
        Test-StampProgress | Should -BeFalse
        Confirm-TypedPhrase -Name 'undo' -Reader { param($prompt) Write-Debug "prompt: $prompt"; [string] (Get-StampData 'confirmations').phrases.undo } 6>$null | Should -BeTrue
    }
}

Describe 'C4 (unit): a progress file that cannot be written is one warning and never stops a run' {
    AfterEach { Stop-StampProgress }
    It 'a path that is a directory: no throw, one WARNING line in the log however many events follow' {
        $dir = Split-Path -Parent (New-ProgressFile)
        New-Item -ItemType Directory -Path $dir | Out-Null
        Start-StampLogCapture
        Start-StampProgress -Path $dir
        { Write-StampProgress -Kind stage -Id 'plan' -State started 6>$null; Write-StampProgress -Kind end -Id 'plan' -State done 6>$null } | Should -Not -Throw
        @(Get-StampLogLines | Where-Object { $_ -match 'WARNING: the progress file could not be written' }).Count | Should -Be 1
    }
}

Describe 'C1 (end-to-end on the fakes): stamp.ps1 -Progress <file>' {
    AfterEach { Stop-StampProgress }
    BeforeEach { $script:w = New-TestWorld; $script:file = New-ProgressFile }
    It 'plan: the first event is the verb starting with its run id, the last is the end; every line has utc, kind, id, state and seconds, from the lists in data; no tenant id, domain or user name outside the account event' {
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values -ExtraArgs @('-Progress', $file)
        $r.exit | Should -Be 0 -Because $r.output
        $events = @(Read-ProgressEvents -Path $file)
        $events.Count | Should -BeGreaterOrEqual 2
        "$($events[0].kind) $($events[0].id) $($events[0].state)" | Should -Be 'stage plan started'
        $events[0].run | Should -Match '^[0-9a-f]{12}$'
        $r.output | Should -Match "run $($events[0].run): plan"
        "$($events[-1].kind) $($events[-1].id) $($events[-1].state)" | Should -Be 'end plan done'
        foreach ($e in $events) {
            foreach ($k in 'utc', 'kind', 'id', 'state', 'seconds') { $e.ContainsKey($k) | Should -BeTrue }
            $e.kind | Should -BeIn @($P.kinds)
            $e.state | Should -BeIn @($P.states)
            @($e.Keys | Where-Object { $_ -notin @('utc', 'kind', 'id', 'state', 'seconds') }) | ForEach-Object { $_ | Should -BeIn @($P.optional_fields) }
            { [datetime]::Parse([string] $e.utc) } | Should -Not -Throw
        }
        # The account event is the one that holds names, and only the three it is made for.
        $account = @($events | Where-Object { $_.kind -eq 'account' })
        $account.Count | Should -Be 1
        ($account[0].user, $account[0].tenant, $account[0].desktop_user -join '|') | Should -Be "you@practice.example|Practice Company|$($w.valuesObject.desktop_user_upn)"
        $raw = @(Get-Content -LiteralPath $file | Where-Object { $_ -notmatch '"kind":"account"' }) -join "`n"
        foreach ($private in @($w.valuesObject.tenant_id, $w.valuesObject.subscription_id, $w.valuesObject.desktop_user_upn, $w.valuesObject.desktop_user_object_id, 'example.onmicrosoft.com', $w.valuesObject.resource_group_name)) { $raw | Should -Not -Match ([regex]::Escape([string] $private)) }
    }
    It 'apply: the confirm event names the phrase (apply) after the start and before the end' {
        (Invoke-Stamp -Verb 'plan' -Values $w.values).exit | Should -Be 0
        $r = Invoke-Stamp -Verb 'apply' -Values $w.values -Typed @($Typed.apply) -ExtraArgs @('-Progress', $file)
        $r.exit | Should -Be 0 -Because $r.output
        $events = @(Read-ProgressEvents -Path $file)
        # the fake apply writes one started and one done event per resource (ui.ps1 -Offline watches them), after the confirm
        @($events | Where-Object { $_.kind -ne 'resource' } | ForEach-Object { "$($_.kind) $($_.id) $($_.state)" }) | Should -Be @('stage apply started', 'account operator in', 'confirm apply started', 'stage workstation started', 'end apply done')
        $kinds = @($events | ForEach-Object { [string] $_.kind })
        ($kinds -join ' ') | Should -Match '^stage account confirm( resource)+ stage end$'
        $resources = @($events | Where-Object { $_.kind -eq 'resource' })
        @($resources | Where-Object { $_.state -eq 'started' }).Count | Should -Be @($resources | Where-Object { $_.state -eq 'done' }).Count
        @($resources | Where-Object { $_.state -eq 'started' }).Count | Should -Be ([int] (Get-LatestReadback -World $w).counts.resources_changed)
    }
    It 'a plan that is made twice (the desktop''s registration token has run out) is one run in the progress file: one start, one end, no resource' {
        (Invoke-Stamp -Verb 'plan' -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb 'apply' -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        Edit-FakeState { param($s) $s.agent_token_expired = $true }
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values -ExtraArgs @('-Progress', $file)
        $r.exit | Should -Be 0 -Because $r.output
        $r.output | Should -Match ([regex]::Escape([string] (Get-StampData 'avd').agent.registration.plan_again_line))
        @(Read-ProgressEvents -Path $file | Where-Object { $_.id -notlike 'terraform *' } | ForEach-Object { "$($_.kind) $($_.id) $($_.state)" }) | Should -Be @('stage plan started', 'account operator in', 'end plan done')
    }
    It 'a refusal ends with state failed and the refusal''s name, never its sentence' {
        (Invoke-Stamp -Verb 'plan' -Values $w.values).exit | Should -Be 0
        $r = Invoke-Stamp -Verb 'apply' -Values $w.values -Typed @('no') -ExtraArgs @('-Progress', $file)
        $r.exit | Should -Be 2
        $last = @(Read-ProgressEvents -Path $file)[-1]
        "$($last.kind) $($last.id) $($last.state) $($last.reason)" | Should -Be 'end apply failed confirm-phrase-mismatch'
        @($last.Keys | Sort-Object) | Should -Be @('id', 'kind', 'reason', 'seconds', 'state', 'utc')
    }
    It 'C4: a progress file that cannot be written (the path is a directory) warns once and the verb still ends ok' {
        $dir = Split-Path -Parent $file
        New-Item -ItemType Directory -Path $dir | Out-Null
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values -ExtraArgs @('-Progress', $dir)
        $r.exit | Should -Be 0 -Because $r.output
        @($r.lines | Where-Object { "$_" -match 'WARNING: the progress file could not be written' }).Count | Should -Be 1
        $r.output | Should -Match 'ok; read-back'
    }
    It 'without the switch nothing changes: no progress file, no word about one' {
        $r = Invoke-Stamp -Verb 'plan' -Values $w.values
        $r.exit | Should -Be 0
        $r.output | Should -Not -Match '(?i)progress'
        Test-Path -LiteralPath $file | Should -BeFalse
    }
}
