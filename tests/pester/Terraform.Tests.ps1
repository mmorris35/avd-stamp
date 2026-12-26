# J8b: the live Terraform client (lib/clients/Terraform.ps1) offline. A scripted terraform stands in for the CLI process (it
# receives the ProcessStartInfo the client built and answers from tests/pester/fixtures/terraform/, synthetic values only);
# the real 127.0.0.1 assertion endpoint runs with the test signer pair. No Azure, Graph or tenant call is made, no
# terraform process starts. Kinds: end-to-end through the seam (check 1, 2), unit (check 3 parser), end-to-end on the fakes
# (check 3 twin). The contract twin (fake vs live surface, Terraform included) is in LiveClients.Tests.ps1.
. (Join-Path $PSScriptRoot 'LiveClientsConstants.ps1')

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    . (Join-Path $PSScriptRoot 'LiveClientsConstants.ps1')
    $script:Fx = Join-Path $PSScriptRoot 'fixtures' 'terraform'
    function Get-TfFixture { param([string] $Name) Get-Content -LiteralPath (Join-Path $script:Fx $Name) -Raw }
    $script:Rules = Get-StampData 'terraform'
    function New-ScriptedTerraform {
        # Records every start info (file, arguments, the relevant environment entries) and answers per verb. -Exit overrides the
        # exit code per verb; -EchoToken writes the token it was handed to stdout and stderr (the scrub twin); -ProbeEndpoint
        # GETs the assertion endpoint with the URL and token from the environment during plan (the live-token proof).
        param([string] $VersionFixture = 'version-1.15.9.json', [string] $PlanFixture = 'plan-ca-reenable.json', [hashtable] $Exit = @{}, [string] $ErrorText = '', [switch] $EchoToken, [switch] $ProbeEndpoint, [switch] $MovesPending, [switch] $MovesStay, [switch] $ListFails)
        $rec = [pscustomobject]@{
            Calls = [System.Collections.Generic.List[object]]::new(); Probes = [System.Collections.Generic.List[object]]::new()
            Version = (Get-TfFixture $VersionFixture); Plan = (Get-TfFixture $PlanFixture); Exit = $Exit; ErrorText = $ErrorText; EchoToken = [bool] $EchoToken; ProbeEndpoint = [bool] $ProbeEndpoint
            Moves = [bool] $MovesPending; MovesStay = [bool] $MovesStay; ListFails = [bool] $ListFails
        }
        $rec | Add-Member -MemberType ScriptProperty -Name Runner -Value {
            $self = $this
            { param($StartInfo)
                $arguments = @($StartInfo.ArgumentList | ForEach-Object { [string] $_ })
                $verb = $arguments[1]
                $environment = @{}
                foreach ($k in @($StartInfo.Environment.Keys)) { if ($k -like 'TF_VAR_*' -or $k -like 'ARM_*' -or $k -in @('CHECKPOINT_DISABLE', 'TF_IN_AUTOMATION', 'TF_INPUT')) { $environment[[string] $k] = [string] $StartInfo.Environment[$k] } }
                $tokenFile = $null
                if ($environment.ContainsKey('TF_VAR_oidc_request_url')) {
                    # The per-run token file sits beside the plan file: its presence during the run (and absence after) is asserted.
                    $outArg = @($arguments | Where-Object { $_ -like '-out=*' })
                    if ($outArg.Count -eq 1) { $tokenFile = Join-Path (Split-Path -Parent $outArg[0].Substring(5)) 'assertion-token' }
                }
                $self.Calls.Add([pscustomobject]@{ verb = $verb; arguments = $arguments; environment = $environment; file = $StartInfo.FileName; workdir = $StartInfo.WorkingDirectory; token_file_present = $(if ($tokenFile) { Test-Path -LiteralPath $tokenFile } else { $null }) })
                if ($self.ProbeEndpoint -and $verb -eq 'plan') {
                    $r = Invoke-WebRequest -Uri "$($environment['TF_VAR_oidc_request_url'])?audience=api%3A%2F%2FAzureADTokenExchange" -Headers @{ Authorization = "Bearer $($environment['TF_VAR_oidc_request_token'])" } -SkipHttpErrorCheck -UseBasicParsing -TimeoutSec 15
                    $self.Probes.Add([pscustomobject]@{ status = [int] $r.StatusCode; body = [string] $r.Content })
                }
                $code = $(if ($self.Exit.ContainsKey($verb)) { [int] $self.Exit[$verb] } else { 0 })
                $stdout = switch ($verb) { 'version' { $self.Version } 'show' { $self.Plan } default { '' } }
                $stderr = $(if ($code -ne 0) { $self.ErrorText } else { '' })
                if ($self.EchoToken -and $environment.ContainsKey('TF_VAR_oidc_request_token')) {
                    $stdout = "token: $($environment['TF_VAR_oidc_request_token']) url: $($environment['TF_VAR_oidc_request_url'])"
                    $stderr = "Error: token $($environment['TF_VAR_oidc_request_token']) was refused`nmore"
                }
                # -MovesPending: every plan with a target is refused with Terraform's error until the state was told of both moves.
                if ($self.Moves -and $verb -eq 'plan' -and @($arguments | Where-Object { $_ -like '-target=*' }).Count -gt 0) { $code = 1; $stderr = "Warning: Resource targeting is in effect`n`nError: Moved resource instances excluded by targeting`n`nResource instances in your current state have moved" }
                if ($self.ListFails -and $verb -eq 'plan' -and @($arguments | Where-Object { $_ -like '-target=*' -or $_ -eq '-destroy' }).Count -eq 0) { $code = 1; $stderr = 'Error: Resource precondition failed' }
                if ($verb -eq 'show' -and $arguments[-1] -like '*moves-*') { $stdout = '{"format_version":"1.2","resource_changes":[{"address":"module.b.y","previous_address":"module.b.x","change":{"actions":["no-op"]}},{"address":"module.b.z","previous_address":"module.b.y","change":{"actions":["update"]}},{"address":"module.b.w","change":{"actions":["create"]}}]}' }
                if ($verb -eq 'state' -and -not $self.MovesStay -and @($self.Calls | Where-Object { $_.verb -eq 'state' }).Count -ge 2) { $self.Moves = $false }
                return [ordered]@{ exit = $code; stdout = $stdout; stderr = $stderr }
            }.GetNewClosure()
        }
        return $rec
    }
    function New-TfValues {
        # A values file's content with the stamp identity, the state dirs and every root input (documentation values).
        param([hashtable] $Changes = @{}, [switch] $World)
        $w = New-TestWorld
        $v = @{}
        foreach ($k in $w.valuesObject.Keys) { $v[$k] = $w.valuesObject[$k] }
        $v['client_id'] = $script:C; $v['signer'] = 'software'
        # The binary the client resolves (data cli.binary_values_key): an existing file is enough, the scripted runner never
        # starts it. CI runners have no terraform on PATH; without this the client refuses terraform-missing before the seam.
        $v['terraform_path'] = (Get-Process -Id $PID).Path
        $v['emergency_group_id'] = '55555555-5555-5555-5555-555555555555'
        $v['vm_device_ids'] = @('66666666-6666-6666-6666-666666666666')
        $v['location'] = 'eastus'
        $v['allow_device_based_push'] = $false
        foreach ($k in $Changes.Keys) { if ($null -eq $Changes[$k]) { $v.Remove($k) } else { $v[$k] = $Changes[$k] } }
        if ($World) { return [ordered]@{ values = $v; world = $w } }
        return $v
    }
    function New-TfSet {
        param([hashtable] $Values = (New-TfValues), $Terraform = (New-ScriptedTerraform))
        $saved = $env:STAMP_FAKE_CLIENTS
        try {
            $env:STAMP_FAKE_CLIENTS = $null
            $clients = New-StampClients -Values $Values -TerraformRunner $Terraform.Runner -SignerSource { New-TestSignerPair }
        } finally { $env:STAMP_FAKE_CLIENTS = $saved }
        return [ordered]@{ clients = $clients; terraform = $Terraform; values = $Values }
    }
    function Get-RefusalReason {
        param([Parameter(Mandatory)][scriptblock] $Block)
        try { $null = & $Block } catch {
            $ex = $_.Exception
            while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if ($ex -is [StampRefusal]) { return $ex.Reason }
            return "OTHER: $($ex.Message)"
        }
        return 'NO-THROW'
    }
    function Get-RefusalMessage {
        param([Parameter(Mandatory)][scriptblock] $Block)
        try { $null = & $Block } catch {
            $ex = $_.Exception
            while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
            return $ex.Message
        }
        return ''
    }
    $script:ChdirArg = "-chdir=$RepoRoot"
}

Describe 'check 1: the live Terraform client runs the pinned CLI the documented way (end-to-end through a scripted terraform)' {
    It 'Plan: version -json, init with the backend names, plan -out, show -json, in that order; -chdir=<root> first and the data environment on every run; the root variables and the per-call variables as TF_VAR_; the summary returned' {
        $set = New-TfSet
        $r = $set.clients.terraform.Plan($set.values, [ordered]@{ TF_VAR_ca_enforced = 'true' })
        $calls = @($set.terraform.Calls)
        @($calls | ForEach-Object { $_.verb }) | Should -Be @('version', 'init', 'plan', 'show')
        foreach ($c in $calls) {
            $c.arguments[0] | Should -Be $script:ChdirArg
            $c.workdir | Should -Be $RepoRoot
            $c.environment['CHECKPOINT_DISABLE'] | Should -Be '1'
            $c.environment['TF_IN_AUTOMATION'] | Should -Be '1'
            $c.environment['TF_INPUT'] | Should -Be '0'
        }
        $calls[0].arguments | Should -Be @($script:ChdirArg, 'version', '-json')
        $init = $calls[1]
        $init.arguments | Should -Contain '-input=false'
        $init.arguments | Should -Contain '-lockfile=readonly'
        $init.arguments | Should -Contain '-backend-config=storage_account_name=ststampexample'
        $init.arguments | Should -Contain '-backend-config=container_name=tfstate'
        $init.arguments | Should -Contain '-backend-config=key=avd-stamp.tfstate'
        $init.arguments | Should -Contain '-backend-config=use_azuread_auth=true'
        $init.environment['ARM_USE_OIDC'] | Should -Be 'true'
        $init.environment['ARM_CLIENT_ID'] | Should -Be $script:C
        $init.environment['ARM_TENANT_ID'] | Should -Be $script:T
        $init.environment['ARM_SUBSCRIPTION_ID'] | Should -Be $script:S
        $plan = $calls[2]
        $plan.arguments[1] | Should -Be 'plan'
        $plan.arguments | Should -Contain '-input=false'
        $plan.arguments | Should -Contain '-no-color'
        $plan.arguments | Should -Not -Contain '-auto-approve'
        @($plan.arguments | Where-Object { $_ -like '-target=*' }).Count | Should -Be 0
        $out = @($plan.arguments | Where-Object { $_ -like '-out=*' })
        $out.Count | Should -Be 1
        $planFile = $out[0].Substring(5)
        $planFile | Should -BeLike (Join-Path $set.values.state_dir 'terraform' '*')
        $plan.environment['TF_VAR_tenant_id'] | Should -Be $script:T
        $plan.environment['TF_VAR_client_id'] | Should -Be $script:C
        $plan.environment['TF_VAR_subscription_id'] | Should -Be $script:S
        $plan.environment['TF_VAR_profile'] | Should -Be 'personal-research'
        $plan.environment['TF_VAR_emergency_group_id'] | Should -Be '55555555-5555-5555-5555-555555555555'
        $plan.environment['TF_VAR_vm_device_ids'] | Should -Be '["66666666-6666-6666-6666-666666666666"]'
        $plan.environment['TF_VAR_allow_device_based_push'] | Should -Be 'false'
        $plan.environment['TF_VAR_resource_group_name'] | Should -Be 'rg-stamp-example'
        $plan.environment['TF_VAR_ca_enforced'] | Should -Be 'true'
        $plan.environment.ContainsKey('TF_VAR_terms_of_use_id') | Should -BeFalse -Because 'an optional key absent from the values file is not passed'
        $calls[3].arguments | Should -Be @($script:ChdirArg, 'show', '-json', $planFile)
        $r.resources_planned | Should -Be 3
        @($r.ca_state_changes).Count | Should -Be 1
        $r.ca_state_changes[0].display_name | Should -Be 'stamp: Block legacy authentication'
        $r.ca_state_changes[0].from | Should -Be 'enabledForReportingButNotEnforced'
        $r.ca_state_changes[0].to | Should -Be 'enabled'
    }
    It 'Apply with the data stages: per stage plan -out (targets and -parallelism kept, -auto-approve dropped), show -json, then apply <planfile> with no planning option; init once per client; resources_changed summed' {
        $set = New-TfSet
        $stages = @(Get-TerraformApplyStages)
        $r = $set.clients.terraform.Apply('run0', $stages, [ordered]@{ TF_VAR_ca_enforced = 'false'; TF_VAR_security_defaults_current = 'true' }, @())
        $calls = @($set.terraform.Calls)
        @($calls | ForEach-Object { $_.verb }) | Should -Be @('version', 'init', 'plan', 'show', 'apply', 'plan', 'show', 'apply')
        $caPlan = $calls[2]; $caApply = $calls[4]; $allPlan = $calls[5]; $allApply = $calls[7]
        $caPlan.arguments | Should -Contain '-target=module.authstrength'
        $caPlan.arguments | Should -Contain '-target=module.ca'
        $caPlan.arguments | Should -Contain '-parallelism=1'
        $caPlan.arguments | Should -Not -Contain '-auto-approve'
        @($caPlan.arguments | Where-Object { $_ -like '-out=*' }).Count | Should -Be 1
        $caFile = @($caPlan.arguments | Where-Object { $_ -like '-out=*' })[0].Substring(5)
        $caApply.arguments | Should -Be @($script:ChdirArg, 'apply', '-input=false', '-no-color', '-parallelism=1', $caFile)
        @($allPlan.arguments | Where-Object { $_ -like '-target=*' }).Count | Should -Be 0
        $allFile = @($allPlan.arguments | Where-Object { $_ -like '-out=*' })[0].Substring(5)
        $allFile | Should -Not -Be $caFile
        $allApply.arguments | Should -Be @($script:ChdirArg, 'apply', '-input=false', '-no-color', $allFile)
        foreach ($c in @($calls | Select-Object -Skip 2)) { $c.environment['TF_VAR_ca_enforced'] | Should -Be 'false'; $c.environment['TF_VAR_security_defaults_current'] | Should -Be 'true' }
        $r.resources_changed | Should -Be 6   # 3 per stage from the fixture
        # a second call on the same client: no second version check, no second init
        $null = $set.clients.terraform.Plan($set.values, @{})
        @($set.terraform.Calls | Where-Object { $_.verb -in @('version', 'init') }).Count | Should -Be 2
    }
    It 'Destroy with the undo stages: plan -destroy with the stage targets, show -json, then apply <planfile>' {
        $set = New-TfSet
        $gates = Get-StampData 'gates'
        $stages = @(foreach ($st in @($gates.undo.destroy_stages)) { [ordered]@{ name = [string] $st.name; arguments = @('destroy', '-input=false', '-auto-approve') + @($st.targets | ForEach-Object { "-target=$_" }) } })
        $stages.Count | Should -BeGreaterThan 0
        $r = $set.clients.terraform.Destroy($stages)
        $calls = @($set.terraform.Calls)
        $plans = @($calls | Where-Object { $_.verb -eq 'plan' })
        $plans.Count | Should -Be $stages.Count
        foreach ($p in $plans) { $p.arguments | Should -Contain '-destroy'; $p.arguments | Should -Not -Contain '-auto-approve' }
        @($plans[0].arguments | Where-Object { $_ -like '-target=*' }).Count | Should -Be @($stages[0].arguments | Where-Object { $_ -like '-target=*' }).Count
        @($calls | Where-Object { $_.verb -eq 'apply' }).Count | Should -Be $stages.Count
        foreach ($a in @($calls | Where-Object { $_.verb -eq 'apply' })) { $a.arguments[-1] | Should -BeLike '*.tfplan'; $a.arguments | Should -Not -Contain '-destroy' }
        $r.resources_changed | Should -Be (3 * $stages.Count)
    }
    It 'exit codes are surfaced: a plan that exits 1 is the named refusal terraform-failed carrying the code and the first error line; show and apply never ran' {
        $tf = New-ScriptedTerraform -Exit @{ plan = 1 }
        $set = New-TfSet -Terraform $tf
        Get-RefusalReason { $set.clients.terraform.Plan($set.values, @{}) } | Should -Be 'terraform-failed'
        Get-RefusalMessage { $set.clients.terraform.Plan($set.values, @{}) } | Should -Match 'terraform plan \(plan\) exited 1'
        @($tf.Calls | Where-Object { $_.verb -in @('show', 'apply') }).Count | Should -Be 0
    }
    It 'a state lock another run still holds is its own refusal (terraform-state-locked), and the lock id is in the log' {
        $set = New-TfSet -Terraform (New-ScriptedTerraform -Exit @{ plan = 1 } -ErrorText "`nError: Error acquiring the state lock`n`nLock Info:`n  ID: 0a0a0a0a-0000-4000-8000-00000000000a")
        Get-RefusalReason { $set.clients.terraform.Plan($set.values, @{}) } | Should -Be 'terraform-state-locked'
        Get-RefusalMessage { $set.clients.terraform.Plan($set.values, @{}) } | Should -Match 'the lock has to be released'
    }
    It 'twin: a terraform that is not the pinned version refuses by name (terraform-version) after the version run alone; nothing else ran' {
        $tf = New-ScriptedTerraform -VersionFixture 'version-1.14.0.json'
        $set = New-TfSet -Terraform $tf
        Get-RefusalReason { $set.clients.terraform.Plan($set.values, @{}) } | Should -Be 'terraform-version'
        Get-RefusalMessage { $set.clients.terraform.Plan($set.values, @{}) } | Should -Match "1\.14\.0.*pins $([regex]::Escape($script:Rules.cli.version))"
        @($tf.Calls | ForEach-Object { $_.verb }) | Should -Be @('version', 'version')
    }
    It 'a required root input missing from the values file (device_group_id) refuses by name before any process starts' {
        $tf = New-ScriptedTerraform
        $set = New-TfSet -Values (New-TfValues -Changes @{ device_group_id = $null }) -Terraform $tf
        Get-RefusalReason { $set.clients.terraform.Plan($set.values, @{}) } | Should -Be 'values-missing-key'
        Get-RefusalMessage { $set.clients.terraform.Plan($set.values, @{}) } | Should -Match "'device_group_id'"
        $tf.Calls.Count | Should -Be 0
    }
    It 'J9: vm_device_ids is optional: absent passes no TF_VAR_vm_device_ids (the root default applies), an empty list passes []' {
        $rules = (Get-StampData 'terraform').root_variables.variables
        [bool] $rules['vm_device_ids'].required | Should -BeFalse
        $absent = Get-TerraformRootVariables -Values (New-TfValues -Changes @{ vm_device_ids = $null })
        $absent.Contains('TF_VAR_vm_device_ids') | Should -BeFalse
        $empty = Get-TerraformRootVariables -Values (New-TfValues -Changes @{ vm_device_ids = @() })
        $empty['TF_VAR_vm_device_ids'] | Should -Be '[]'
        $one = Get-TerraformRootVariables -Values (New-TfValues)
        $one['TF_VAR_vm_device_ids'] | Should -Be '["66666666-6666-6666-6666-666666666666"]'
    }
    It 'the desktop''s size: a size in the values file reaches Terraform; without one nothing is passed and data''s standard size holds' {
        (Get-TerraformRootVariables -Values (New-TfValues -Changes @{ vm_size = 'Standard_D8as_v5' }))['TF_VAR_vm_size'] | Should -Be 'Standard_D8as_v5'
        (Get-TerraformRootVariables -Values (New-TfValues)).Contains('TF_VAR_vm_size') | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $RepoRoot 'main.tf') -Raw | Should -Match '(?m)^\s*vm_size\s*=\s*var\.vm_size\s*$'
    }
    It 'a size or a region that is on no list any more never stops a destroy: neither is passed; twin: a plan passes both' {
        $values = New-TfValues -Changes @{ vm_size = 'Standard_Gone'; location = 'goneregion' }
        $plan = Get-TerraformRootVariables -Values $values
        "$($plan['TF_VAR_vm_size']) $($plan['TF_VAR_location'])" | Should -Be 'Standard_Gone goneregion'
        $destroy = Get-TerraformRootVariables -Values $values -ForDestroy
        $destroy.Contains('TF_VAR_vm_size') -or $destroy.Contains('TF_VAR_location') | Should -BeFalse
        @($destroy.Keys).Count | Should -Be (@($plan.Keys).Count - 2)
        # through the client: what the destroy's own processes get
        $tf = New-ScriptedTerraform; $set = New-TfSet -Values $values -Terraform $tf
        $null = $set.clients.terraform.Destroy(@([ordered]@{ name = 'all'; arguments = @('destroy', '-input=false', '-auto-approve') }))
        @($tf.Calls | Where-Object { $_.environment.ContainsKey('TF_VAR_vm_size') -or $_.environment.ContainsKey('TF_VAR_location') }).Count | Should -Be 0
        $null = $set.clients.terraform.Plan($set.values, @{})
        @($tf.Calls | Where-Object { $_.environment.ContainsKey('TF_VAR_vm_size') }).Count | Should -BeGreaterThan 0
    }
    It 'a plan that changes the size of a desktop that exists says what that does: <case>' -ForEach @(
        @{ case = 'the size'; action = 'update'; names = @('size'); said = $true }
        @{ case = 'the size among others'; action = 'update'; names = @('encryption_at_host_enabled', 'size'); said = $true }
        @{ case = 'another attribute'; action = 'update'; names = @('tags'); said = $false }
        @{ case = 'a new desktop'; action = 'create'; names = @(); said = $false }
        @{ case = 'a replaced one has a warning of its own'; action = 'replace'; names = @('size'); said = $false }
    ) {
        $row = New-ChangeRow -Stage 'plan' -Change @{ address = 'module.avd.azurerm_windows_virtual_machine.session_host'; action = $action; attributes = $names }
        @(Get-DesktopSizeLine -Changes @($row)).Count | Should -Be ([int] $said)
    }
    It 'a values terraform_path that names no file refuses by name (terraform-missing) with no process started; the resolved binary is what the start info runs' {
        $tf = New-ScriptedTerraform
        $set = New-TfSet -Values (New-TfValues -Changes @{ terraform_path = (Join-Path ([System.IO.Path]::GetTempPath()) 'no-such-terraform') }) -Terraform $tf
        Get-RefusalReason { $set.clients.terraform.Plan($set.values, @{}) } | Should -Be 'terraform-missing'
        $tf.Calls.Count | Should -Be 0
        $tf2 = New-ScriptedTerraform
        $set2 = New-TfSet -Terraform $tf2
        $null = $set2.clients.terraform.Plan($set2.values, @{})
        foreach ($c in @($tf2.Calls)) { $c.file | Should -Be $set2.values.terraform_path }
    }
    It 'the per-run directory (plan file and token file) exists during the run and is gone after it, pass or fail' {
        $tf = New-ScriptedTerraform
        $set = New-TfSet -Terraform $tf
        $null = $set.clients.terraform.Plan($set.values, @{})
        $plan = @($tf.Calls | Where-Object { $_.verb -eq 'plan' })[0]
        $plan.token_file_present | Should -BeTrue
        $runDir = Split-Path -Parent (@($plan.arguments | Where-Object { $_ -like '-out=*' })[0].Substring(5))
        Test-Path -LiteralPath $runDir | Should -BeFalse
        $tf2 = New-ScriptedTerraform -Exit @{ show = 1 }
        $set2 = New-TfSet -Terraform $tf2
        Get-RefusalReason { $set2.clients.terraform.Plan($set2.values, @{}) } | Should -Be 'terraform-failed'
        $runDir2 = Split-Path -Parent (@(@($tf2.Calls | Where-Object { $_.verb -eq 'plan' })[0].arguments | Where-Object { $_ -like '-out=*' })[0].Substring(5))
        Test-Path -LiteralPath $runDir2 | Should -BeFalse
        # The endpoint is stopped too when the body fails: nothing answers on its address any more.
        $url2 = [string] @($tf2.Calls | Where-Object { $_.verb -eq 'plan' })[0].environment['TF_VAR_oidc_request_url']
        $url2 | Should -Match '^http://127\.0\.0\.1:\d+/'
        { Invoke-WebRequest -Uri $url2 -UseBasicParsing -TimeoutSec 5 -SkipHttpErrorCheck } | Should -Throw
    }
    It 'a stage flag outside data/terraform.json commands refuses by name; a stage not starting with apply or destroy refuses by name' {
        Get-RefusalReason { ConvertTo-TerraformStageArguments -StageArguments @('apply', '-var=x=1') -PlanFile 'p' -For plan } | Should -Be 'terraform-stage-arguments'
        Get-RefusalReason { ConvertTo-TerraformStageArguments -StageArguments @('plan') -PlanFile 'p' -For plan } | Should -Be 'terraform-stage-arguments'
        @(ConvertTo-TerraformStageArguments -StageArguments @('destroy', '-input=false', '-auto-approve', '-target=module.avd') -PlanFile 'p.tfplan' -For plan) | Should -Be @('plan', '-input=false', '-no-color', '-destroy', '-target=module.avd', '-out=p.tfplan')
        @(ConvertTo-TerraformStageArguments -StageArguments @('destroy', '-input=false', '-auto-approve', '-target=module.avd') -PlanFile 'p.tfplan' -For apply) | Should -Be @('apply', '-input=false', '-no-color', 'p.tfplan')
    }
}

Describe 'check 2 (NB7, review N1): the endpoint URL and per-run token reach the terraform PROCESS environment only' {
    It 'the built start info carries them in its Environment (provider names and backend names); argv has neither; after the run neither name exists in this session''s environment' {
        $tf = New-ScriptedTerraform
        $set = New-TfSet -Terraform $tf
        $null = $set.clients.terraform.Plan($set.values, @{})
        $plan = @($tf.Calls | Where-Object { $_.verb -eq 'plan' })[0]
        $token = $plan.environment['TF_VAR_oidc_request_token']
        $url = $plan.environment['TF_VAR_oidc_request_url']
        $token | Should -Not -BeNullOrEmpty
        $url | Should -Match '^http://127\.0\.0\.1:\d+/assertion$'
        $plan.environment['ARM_OIDC_REQUEST_TOKEN'] | Should -Be $token
        $plan.environment['ARM_OIDC_REQUEST_URL'] | Should -Be $url
        ($plan.arguments -join ' ') | Should -Not -Match ([regex]::Escape($token))
        ($plan.arguments -join ' ') | Should -Not -Match 'oidc_request'
        foreach ($name in 'TF_VAR_oidc_request_token', 'TF_VAR_oidc_request_url', 'ARM_OIDC_REQUEST_TOKEN', 'ARM_OIDC_REQUEST_URL') {
            [Environment]::GetEnvironmentVariable($name) | Should -BeNullOrEmpty -Because "$name must never land in the operator's session"
            Test-Path "Env:$name" | Should -BeFalse
        }
        # the version run (before the endpoint is up) carries no token at all
        @($tf.Calls | Where-Object { $_.verb -eq 'version' })[0].environment.ContainsKey('TF_VAR_oidc_request_token') | Should -BeFalse
    }
    It 'the token handed to terraform is the live per-run token: the scripted terraform GETs the endpoint with it during plan and is answered 200 with a JWT; after the run nothing listens' {
        $tf = New-ScriptedTerraform -ProbeEndpoint
        $set = New-TfSet -Terraform $tf
        $null = $set.clients.terraform.Plan($set.values, @{})
        $tf.Probes.Count | Should -Be 1
        $tf.Probes[0].status | Should -Be 200
        $jwt = ([string] ($tf.Probes[0].body | ConvertFrom-Json).value)
        ($jwt -split '\.').Count | Should -Be 3
        $url = @($tf.Calls | Where-Object { $_.verb -eq 'plan' })[0].environment['TF_VAR_oidc_request_url']
        { Invoke-WebRequest -Uri "$url`?audience=x" -UseBasicParsing -TimeoutSec 5 -SkipHttpErrorCheck } | Should -Throw
    }
    It 'stdout and stderr are scrubbed of the token and the URL before any line is logged or thrown' {
        Start-StampLogCapture
        $tf = New-ScriptedTerraform -EchoToken -Exit @{ plan = 1 }
        $set = New-TfSet -Terraform $tf
        $message = Get-RefusalMessage { $set.clients.terraform.Plan($set.values, @{}) }
        $plan = @($tf.Calls | Where-Object { $_.verb -eq 'plan' })[0]
        $token = $plan.environment['TF_VAR_oidc_request_token']
        $url = $plan.environment['TF_VAR_oidc_request_url']
        $message | Should -Not -Match ([regex]::Escape($token))
        $message | Should -Match ([regex]::Escape($script:Rules.oidc.scrub_replacement))
        $lines = @(Get-StampLogLines)
        @($lines | Where-Object { $_ -match [regex]::Escape($token) }).Count | Should -Be 0
        @($lines | Where-Object { $_ -match [regex]::Escape($url) }).Count | Should -Be 0
        @($lines | Where-Object { $_ -match 'terraform plan \(plan\): exit 1' }).Count | Should -Be 1
        $patterns = @((Get-StampData 'gates').bundle.forbidden_patterns)
        foreach ($p in $patterns) { @($lines | Where-Object { $_ -match $p }).Count | Should -Be 0 -Because "no log line may match the bundle pattern $p" }
    }
}

Describe 'a size or a region that is on no list any more' {
    It 'plan and apply refuse by name and say that the desktop goes on; undo removes it all the same: <key>' -ForEach @(
        @{ key = 'vm_size'; value = 'Standard_Gone'; refusal = 'desktop-size-unlisted'; says = 'keeps running\. Choose another size' }
        @{ key = 'location'; value = 'goneregion'; refusal = 'desktop-region-unlisted'; says = "keeps running\. It can't be moved" }
    ) {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        (Invoke-Stamp -Verb apply -Values $w.values -Typed @($Typed.apply)).exit | Should -Be 0
        Set-TestValues $w @{ $key = $value }
        foreach ($verb in 'plan', 'apply') {
            $r = Invoke-Stamp -Verb $verb -Values $w.values -Typed @($Typed.apply)
            $r.exit | Should -Be 2 -Because $r.output
            (Get-LatestReadback $w).refusal | Should -Be $refusal
            ($r.output -replace '\s+', ' ') | Should -Match $says
        }
        $phrases = (Get-StampData 'confirmations').phrases
        $u = Invoke-Stamp -Verb undo -Values $w.values -Typed @([string] $phrases.undo)
        $u.exit | Should -Be 0 -Because $u.output
        Test-Path -LiteralPath (Join-Path $w.state 'current.json') | Should -BeFalse
    }
}

Describe 'check 3 (J7 owner N1): the plan summary names every Conditional Access policy whose state would change (unit over show -json fixtures)' {
    It 'an update from report-only to enabled is named "will re-enable"; a create and a no-op are not; the count excludes no-op' {
        $s = Get-TerraformPlanSummary -ShowJson (Get-TfFixture 'plan-ca-reenable.json')
        $s.resources_planned | Should -Be 3
        @($s.ca_state_changes).Count | Should -Be 1
        $s.ca_state_changes[0].id | Should -Be 'cccccccc-0000-0000-0000-000000000003'
        @(Get-CaStateChangeLines -Changes @($s.ca_state_changes)) | Should -Be @('will re-enable: stamp: Block legacy authentication (from enabledForReportingButNotEnforced)')
    }
    It 'an update from enabled to report-only is named "will set report-only"; an unknown after-state is named as unknown; a deleted policy is not named' {
        $s = Get-TerraformPlanSummary -ShowJson (Get-TfFixture 'plan-ca-reportonly.json')
        $s.resources_planned | Should -Be 3
        @($s.ca_state_changes).Count | Should -Be 2
        $lines = @(Get-CaStateChangeLines -Changes @($s.ca_state_changes))
        $lines.Count | Should -Be 2
        $lines | Should -Contain 'will set report-only: stamp: Require a compliant device (from enabled)'
        $lines | Should -Contain "will change state to '$($script:Rules.summary.unknown_state_label)': stamp: MFA for admins on Microsoft admin portals (from enabledForReportingButNotEnforced)"
        ($lines -join "`n") | Should -Not -Match 'Terms of use'
    }
    It 'a plan with only no-op and read rows counts 0 and prints the data none line' {
        $s = Get-TerraformPlanSummary -ShowJson (Get-TfFixture 'plan-none.json')
        $s.resources_planned | Should -Be 0
        @($s.ca_state_changes).Count | Should -Be 0
        @(Get-CaStateChangeLines -Changes @($s.ca_state_changes)) | Should -Be @([string] $script:Rules.summary.none_line)
        @(Get-CaStateChangeLines -Changes $null) | Should -Be @([string] $script:Rules.summary.none_line)
    }
    It 'show output that is not JSON, or empty, refuses by name' {
        Get-RefusalReason { Get-TerraformPlanSummary -ShowJson 'not json' } | Should -Be 'terraform-show-shape'
        Get-RefusalReason { Get-TerraformPlanSummary -ShowJson '' } | Should -Be 'terraform-show-shape'
    }
}

Describe 'check 3 twin (end-to-end on the fakes): a policy hand-set to report-only after enforce is named BEFORE the typed apply confirmation' {
    BeforeAll {
        $script:Phrases = (Get-StampData 'confirmations').phrases
        $script:ApplyTyped = @($Typed.apply)
    }
    It 'stamp plan records and prints "will re-enable: <name>"; stamp apply prints it before the prompt and the refusal; the policy is untouched' {
        $w = New-TestWorld
        (Invoke-Stamp -Verb plan -Values $w.values).exit | Should -Be 0
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $script:ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $e = Invoke-Stamp -Verb enforce -Values $w.values -Typed @([string] $script:Phrases.enforce)
        $e.exit | Should -Be 0 -Because $e.output
        $name = "stamp: $((Get-StampData 'ca-templates').templates['block-legacy-auth'].display_name)"
        Edit-FakeState { param($s) foreach ($p in $s.ca_policies) { if ($p.displayName -eq $name) { $p.state = 'enabledForReportingButNotEnforced' } } }
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0 -Because $p.output
        $p.output | Should -Match ([regex]::Escape("plan summary: will re-enable: $name (from enabledForReportingButNotEnforced)"))
        (Get-LatestReadback $w).counts.ca_policies_changing_state | Should -Be 1
        $record = Get-ChildItem (Join-Path $w.state 'plans') -Filter 'plan-*.json' | Sort-Object LastWriteTimeUtc, Name | Select-Object -Last 1 | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json -AsHashtable }
        @($record.ca_state_changes).Count | Should -Be 1
        $record.ca_state_changes[0].display_name | Should -Be $name
        $n = @((Read-FakeState).calls).Count
        $apply = Invoke-Stamp -Verb apply -Values $w.values -Typed @('')
        $apply.exit | Should -Be 2
        (Get-LatestReadback $w).refusal | Should -Be 'confirm-phrase-empty'
        $lines = @($apply.lines)
        $summaryAt = @(0..($lines.Count - 1) | Where-Object { $lines[$_] -match [regex]::Escape("will re-enable: $name") })
        $promptAt = @(0..($lines.Count - 1) | Where-Object { $lines[$_] -match 'This applies the plan shown above' })
        $refusalAt = @(0..($lines.Count - 1) | Where-Object { $lines[$_] -match 'no phrase was typed for apply' })
        $summaryAt.Count | Should -Be 1
        $promptAt.Count | Should -BeGreaterThan 0
        $refusalAt.Count | Should -BeGreaterThan 0
        $summaryAt[0] | Should -BeLessThan $promptAt[0]
        $summaryAt[0] | Should -BeLessThan $refusalAt[0]
        $s = Read-FakeState
        @($s.ca_policies | Where-Object { $_.displayName -eq $name } | ForEach-Object { $_.state }) | Should -Be @('enabledForReportingButNotEnforced')
        @($s.calls | Select-Object -Skip $n | Where-Object { $_ -like 'apply:*' -or $_ -like 'terraform *' }).Count | Should -Be 0
    }
    It 'with nothing hand-set, plan and apply print the none line (no Conditional Access policy changes state)' {
        $w = New-TestWorld
        $p = Invoke-Stamp -Verb plan -Values $w.values
        $p.exit | Should -Be 0
        $p.output | Should -Match ([regex]::Escape("plan summary: $([string] $script:Rules.summary.none_line)"))
        $a = Invoke-Stamp -Verb apply -Values $w.values -Typed $script:ApplyTyped
        $a.exit | Should -Be 0 -Because $a.output
        $a.output | Should -Match ([regex]::Escape("plan summary (run ")) 
        $a.output | Should -Match ([regex]::Escape([string] $script:Rules.summary.none_line))
    }
}

Describe 'check 5 (review B1): the live-seam check and its twin run clean as processes' {
    It 'ci/live-seam.ps1 exits 0 (no not-built client; the smoke refuses at sign-in)' {
        $pwsh = (Get-Process -Id $PID).Path
        $out = & $pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 'ci' 'live-seam.ps1') 2>&1 | ForEach-Object { "$_" }
        $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
        ($out -join "`n") | Should -Match 'marker hits \(not built, notbuilt, not-built, Stub:; case-insensitive\) in lib, ops, signers, modules, stamp.ps1, cycle.ps1 outside the known-unbuilt list = 0'
        ($out -join "`n") | Should -Match 'known unbuilt \(data/live-seam.json, printed, not counted\): modules/identity/main.tf \[J11 fence\]'
        ($out -join "`n") | Should -Not -Match 'signers/tpm.ps1 \[' -Because 'the TPM signer is built and left the known-unbuilt list'
        ($out -join "`n") | Should -Match "'exit 69' in stamp.ps1 = 0"
        ($out -join "`n") | Should -Match 'smoke stamp bootstrap exit 2'
    }
    It 'its two runs with the fakes off never see the Azure CLI folder of whoever starts it: that one stays empty (twin: a call of az that is given a folder writes into it)' {
        $own = Join-Path $TestDrive 'own-azure'; $twin = Join-Path $TestDrive 'twin-azure'; $dir = Join-Path $TestDrive 'az-stand-in'
        foreach ($d in $own, $twin, $dir) { $null = New-Item -ItemType Directory -Path $d }
        $seen = Join-Path $dir 'seen.txt'
        $saved = $env:PATH, $env:AZURE_CONFIG_DIR
        try {
            # On Windows the stamp starts the CLI's own python, never az.cmd (lib/clients/AzCli.ps1 Resolve-AzCliStart), so
            # the real CLI is asked there. Elsewhere a stand-in for az does the same (it writes into the folder it is given),
            # is signed in to nothing, and writes down which folder that was and what lay in it.
            if (-not $IsWindows) {
                Set-Content -LiteralPath (Join-Path $dir 'az') -Value '#!/bin/sh', ('echo "$AZURE_CONFIG_DIR" >> "' + $seen + '"'), ('ls -A "$AZURE_CONFIG_DIR" >> "' + $seen + '"'), 'touch "$AZURE_CONFIG_DIR/written"', 'exit 1'
                & chmod +x (Join-Path $dir 'az')
                $env:PATH = $dir + [System.IO.Path]::PathSeparator + $env:PATH
            }
            $env:AZURE_CONFIG_DIR = $twin
            $null = & az account show 2>&1
            $LASTEXITCODE | Should -Not -Be 0 -Because 'an empty folder holds no sign-in'
            @(Get-ChildItem -LiteralPath $twin -Force).Count | Should -BeGreaterThan 0 -Because 'twin: az writes into the folder it is given; if it did not, this test would prove nothing'
            if (Test-Path -LiteralPath $seen) { Remove-Item -LiteralPath $seen }

            $env:AZURE_CONFIG_DIR = $own
            $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $RepoRoot 'ci' 'live-seam.ps1') 2>&1 | ForEach-Object { "$_" }
            $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
        } finally { $env:PATH, $env:AZURE_CONFIG_DIR = $saved }
        @(Get-ChildItem -LiteralPath $own -Force | ForEach-Object Name) | Should -BeNullOrEmpty -Because 'no az of the two runs was given this folder'
        if (-not $IsWindows) {
            $lines = @(Get-Content -LiteralPath $seen | ForEach-Object Trim | Where-Object { $_ })
            $lines.Count | Should -BeGreaterThan 0 -Because 'without a call of az this test proves nothing'
            foreach ($l in $lines) { $l | Should -Match 'stamp-live-seam-[0-9a-f]{8}/azure$' -Because 'the folder is the run''s own, and a line that is no folder would be a file in it' }
        }
    }
    It 'ci/live-seam.ps1 -Twin exits 0: with a not-built client put back (a) and an unlisted Stub: line (b), the check fails by name both times' {
        $pwsh = (Get-Process -Id $PID).Path
        $out = & $pwsh -NoProfile -NonInteractive -File (Join-Path $RepoRoot 'ci' 'live-seam.ps1') -Twin 2>&1 | ForEach-Object { "$_" }
        $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
        ($out -join "`n") | Should -Match 'twin \(a\): ok'
        ($out -join "`n") | Should -Match 'twin \(b\): ok \(the check failed by name: an unlisted ''Stub:'' in lib/Common.ps1, 1 finding\)'
    }
}

Describe 'D2 and D4: the live client names each resource a plan changes by address and action, never by value (unit and seam, over a show -json fixture)' {
    BeforeAll { $script:Planted = 'PLANTED-SECRET-9d1f47c2-do-not-log' }
    It 'the fixture holds a create, an update, a delete, a replace, a no-op and a read, and the planted value in before and after' {
        $rows = @((Get-TfFixture 'plan-all-actions.json' | ConvertFrom-Json -AsHashtable -Depth 32).resource_changes)
        @($rows | ForEach-Object { @($_.change.actions) -join ',' }) | Should -Be @('create', 'update', 'delete', 'delete,create', 'no-op', 'read')
        @([regex]::Matches((Get-TfFixture 'plan-all-actions.json'), [regex]::Escape($script:Planted))).Count | Should -BeGreaterThan 6
    }
    It 'unit: four rows, each an address and an action; no-op and read are left out, as in the count' {
        $s = Get-TerraformPlanSummary -ShowJson (Get-TfFixture 'plan-all-actions.json')
        $s.resources_planned | Should -Be 4
        @($s.changes | ForEach-Object { "$($_.address) $($_.action)" }) | Should -Be @(
            'module.authstrength.msgraph_resource.strength create',
            'module.tenant_singletons.msgraph_update_resource.security_defaults[0] update',
            'module.intune.msgraph_resource.compliance delete',
            'module.avd.azurerm_windows_virtual_machine.session_host replace')
        @($s.changes | ForEach-Object { @($_.Keys | Sort-Object) -join ',' } | Sort-Object -Unique) | Should -Be @('action,address', 'action,address,attributes')
        @($s.changes[1].attributes) | Should -Be @('body.isEnabled')   # the planted note is the same before and after
    }
    It 'unit: the names of what changes, never a value: <case>' -ForEach @(
        @{ case = 'one attribute of many'; before = @{ size = 'a'; rdp = 'SECRET-1' }; after = @{ size = 'a'; rdp = 'SECRET-2' }; unknown = @{}; names = @('rdp') }
        @{ case = 'gone and new'; before = @{ old = 1 }; after = @{ new = 1 }; unknown = @{}; names = @('new', 'old') }
        @{ case = 'not known yet'; before = @{ id = 'SECRET-1' }; after = @{}; unknown = @{ id = $true }; names = @('id (unknown until apply)') }
        @{ case = 'inside the body'; before = @{ body = @{ properties = @{ assignedUser = 'SECRET-1'; other = 1 } } }; after = @{ body = @{ properties = @{ assignedUser = 'SECRET-2'; other = 1 } } }; unknown = @{}; names = @('body.properties.assignedUser') }
        @{ case = 'a list in the body is named, not opened'; before = @{ body = @{ settings = @(@{ v = 'SECRET-1' }) } }; after = @{ body = @{ settings = @(@{ v = 'SECRET-2' }) } }; unknown = @{}; names = @('body.settings') }
        @{ case = 'an empty list is not nothing'; before = @{ rules = @() }; after = @{ rules = $null }; unknown = @{}; names = @('rules') }
        @{ case = 'the same moment written in another way'; before = @{ at = '2026-12-24T00:00:00Z'; size = 1 }; after = @{ at = '2026-12-24T00:00:00.000Z'; size = 2 }; unknown = @{}; names = @('at', 'size') }
        @{ case = 'nothing differs, but Terraform calls it an update'; before = @{ size = 'SECRET-1' }; after = @{ size = 'SECRET-1' }; unknown = @{}; names = @('no name found: look more closely before you build') }
        @{ case = 'a map that is not a body is not opened: its keys are not ours'; before = @{ tags = @{ 'SECRET-1' = 'x' } }; after = @{ tags = @{ 'SECRET-2' = 'x' } }; unknown = @{}; names = @('tags') }
        @{ case = 'a name the bundle scan refuses'; before = @{ admin_password = 'SECRET-1' }; after = @{ admin_password = 'SECRET-2' }; unknown = @{}; names = @('(a name that is not written here)') }
        @{ case = 'a key that is no name'; before = @{ body = @{ 'SECRET 1!' = 1 } }; after = @{ body = @{ 'SECRET 1!' = 2 } }; unknown = @{}; names = @('(a name that is not written here)') }
        @{ case = 'deep: named where the depth ends'; before = @{ body = @{ a = @{ b = @{ c = @{ d = 1 } } } } }; after = @{ body = @{ a = @{ b = @{ c = @{ d = 2 } } } } }; unknown = @{}; names = @('body.a.b.c') }
    ) {
        $json = @{ resource_changes = @(@{ address = 'module.avd.x.y'; type = 'x'; change = @{ actions = @('update'); before = $before; after = $after; after_unknown = $unknown } }) } | ConvertTo-Json -Depth 20
        $s = Get-TerraformPlanSummary -ShowJson $json
        @($s.changes[0].attributes) | Should -Be $names
        $lines = @(Get-TerraformChangeLines -Changes @(New-ChangeRow -Stage 'plan' -Change $s.changes[0]))
        $lines | Should -Be @('plan (plan): module.avd.x.y: update', "plan (plan): what changes in module.avd.x.y: $($names -join ', ')")
        (($s | ConvertTo-Json -Depth 9) + ($lines -join '')) | Should -Not -Match 'SECRET'
    }
    It 'unit: the address list holds no attribute values: a value planted in before and after is nowhere in the summary or its lines (owner''s check)' {
        $s = Get-TerraformPlanSummary -ShowJson (Get-TfFixture 'plan-all-actions.json')
        ($s | ConvertTo-Json -Depth 16) | Should -Not -Match ([regex]::Escape($script:Planted))
        $lines = @(Get-TerraformChangeLines -Changes @($s.changes | ForEach-Object { [ordered]@{ stage = 'plan'; address = $_.address; action = $_.action } }))
        $lines.Count | Should -Be 4
        ($lines -join "`n") | Should -Not -Match ([regex]::Escape($script:Planted))
        $lines[3] | Should -Be 'plan (plan): module.avd.azurerm_windows_virtual_machine.session_host: replace'
    }
    It 'through the seam: Plan logs one line per changed resource and returns the rows with their stage; the planted value reaches no log line' {
        $tf = New-ScriptedTerraform -PlanFixture 'plan-all-actions.json'
        $set = New-TfSet -Terraform $tf
        Start-StampLogCapture
        $r = $set.clients.terraform.Plan($set.values, [ordered]@{ TF_VAR_ca_enforced = 'false' })
        $r.resources_planned | Should -Be 4
        @($r.changes | ForEach-Object { "$($_.stage) $($_.action)" }) | Should -Be @('plan create', 'plan update', 'plan delete', 'plan replace')
        $lines = @(Get-StampLogLines)
        @($lines | Where-Object { $_ -match 'plan \(plan\): module\.\S+: (create|update|delete|replace)$' }).Count | Should -Be 4
        @($lines | Where-Object { $_ -match [regex]::Escape($script:Planted) }).Count | Should -Be 0
    }
    It 'Apply and Destroy return the rows of every stage (the fake''s surface)' {
        $tf = New-ScriptedTerraform -PlanFixture 'plan-all-actions.json'
        $set = New-TfSet -Terraform $tf
        $stages = @(Get-TerraformApplyStages)
        $r = $set.clients.terraform.Apply('p1', $stages, [ordered]@{ TF_VAR_ca_enforced = 'false' }, @($set.clients.terraform.Plan($set.values, @{}).changes))
        $r.resources_changed | Should -Be 8
        @($r.changes | ForEach-Object { $_.stage } | Sort-Object -Unique) | Should -Be @('all', 'ca')
        @($r.changes).Count | Should -Be 8
    }
    It 'Apply refuses a delete or replace that the recorded plan does not list (<name>): plan-changed, and no apply process starts for that stage' -ForEach @(
        @{ name = 'nothing listed'; edit = { @() } }
        @{ name = 'the replace is listed as an update'; edit = { param($rows) @($rows | ForEach-Object { [ordered]@{ address = $_.address; action = $(if ($_.action -eq 'replace') { 'update' } else { $_.action }) } }) } }
        @{ name = 'the delete is not listed'; edit = { param($rows) @($rows | Where-Object { $_.action -ne 'delete' }) } }
    ) {
        $tf = New-ScriptedTerraform -PlanFixture 'plan-all-actions.json'
        $set = New-TfSet -Terraform $tf
        $rows = @($set.clients.terraform.Plan($set.values, @{}).changes)
        $planned = @(& $edit $rows)
        $e = { $set.clients.terraform.Apply('p1', @(Get-TerraformApplyStages), @{}, $planned) } | Should -Throw -PassThru
        $ex = $e.Exception; while ($null -ne $ex.InnerException -and $ex -isnot [StampRefusal]) { $ex = $ex.InnerException }
        $ex.Reason | Should -Be 'plan-changed'
        $ex.Message | Should -Match "Nothing of the step 'ca' was done"
        @($set.terraform.Calls | Where-Object { $_.verb -eq 'apply' }).Count | Should -Be 0
    }
    It 'a caller that gives Apply no list of planned changes is refused before any process, live and fake; a listed delete and replace go on, and an unlisted create or update does too' {
        $tf = New-ScriptedTerraform -PlanFixture 'plan-all-actions.json'
        $set = New-TfSet -Terraform $tf
        { $set.clients.terraform.Apply('p1', @(Get-TerraformApplyStages), @{}) } | Should -Throw '*no list of the changes*'
        @($set.terraform.Calls).Count | Should -Be 0
        { (New-FakeClients).terraform.Apply('p1', @(Get-TerraformApplyStages), @{}) } | Should -Throw '*no list of the changes*'
        $planned = @($set.clients.terraform.Plan($set.values, @{}).changes | Where-Object { $_.action -in 'delete', 'replace' })
        $planned.Count | Should -Be 2
        $set.clients.terraform.Apply('p1', @(Get-TerraformApplyStages), @{}, $planned).resources_changed | Should -Be 8
    }
    It 'moves (<name>): a targeted stage that Terraform refuses for moved addresses is settled first, then planned again' -ForEach @(
        @{ name = 'apply, stage ca'; stages = { @(Get-TerraformApplyStages)[0] }; method = 'Apply' }
        @{ name = 'undo, stage identity'; stages = { $d = @((Get-StampData 'gates').undo.destroy_stages)[0]; [ordered]@{ name = [string] $d.name; arguments = @('destroy', '-input=false', '-auto-approve') + @($d.targets | ForEach-Object { "-target=$_" }) } }; method = 'Destroy' }
    ) {
        $set = New-TfSet -Terraform (New-ScriptedTerraform -MovesPending)
        Start-StampLogCapture
        $list = @(& $stages)
        $null = if ($method -eq 'Apply') { $set.clients.terraform.Apply('p1', $list, @{}, @()) } else { $set.clients.terraform.Destroy($list) }
        $calls = @($set.terraform.Calls | Where-Object { $_.verb -notin 'version', 'init' })
        @($calls | ForEach-Object { $_.verb }) | Should -Be @('plan', 'plan', 'show', 'state', 'state', 'plan', 'show', 'apply')
        @($calls[1].arguments | Where-Object { $_ -like '-target=*' -or $_ -eq '-destroy' }).Count | Should -Be 0 -Because 'the list comes from a plan of the whole root, and never a destroy plan'
        @($calls[3].arguments | Select-Object -Skip 1) | Should -Be @('state', 'mv', 'module.b.y', 'module.b.z')
        @($calls[4].arguments | Select-Object -Skip 1) | Should -Be @('state', 'mv', 'module.b.x', 'module.b.y') -Because 'an address is left before another resource takes it'
        @($calls[5].arguments | Where-Object { $_ -like '-target=*' }).Count | Should -BeGreaterThan 0
        $calls[7].arguments[-1] | Should -Not -BeLike '*moves-*' -Because 'the plan that gave the list is never applied'
        @(Get-StampLogLines | Where-Object { $_ -match 'Error: Moved resource instances|module\.b\.' }).Count | Should -Be 0 -Because 'it is settled: one line about it, no error, no address'
    }
    It 'moves: when Terraform still refuses after the settling, the stage is refused and does not go round again' {
        $set = New-TfSet -Terraform (New-ScriptedTerraform -MovesPending -MovesStay)
        $e = { $set.clients.terraform.Apply('p1', @(Get-TerraformApplyStages), @{}, @()) } | Should -Throw -PassThru
        $ex = $e.Exception; while ($null -ne $ex.InnerException -and $ex -isnot [StampRefusal]) { $ex = $ex.InnerException }
        $ex.Reason | Should -Be 'terraform-moves-pending'
        @($set.terraform.Calls | Where-Object { $_.verb -eq 'state' }).Count | Should -Be 2
        @($set.terraform.Calls | Where-Object { $_.verb -eq 'apply' }).Count | Should -Be 0
    }
    It 'moves: a moved resource that is gone, named in the plan''s drift only, is on the list; one named in both is there once' {
        $m = @(Get-TerraformMoves -ShowJson '{"resource_changes":[{"address":"b.c[0]","previous_address":"b.c","change":{"actions":["no-op"]}}],"resource_drift":[{"address":"b.c[0]","previous_address":"b.c","change":{"actions":["no-op"]}},{"address":"b.tok[0]","previous_address":"b.tok","change":{"actions":["delete"]}}]}')
        @($m | ForEach-Object { "$($_.from) > $($_.to)" }) | Should -Be @('b.c > b.c[0]', 'b.tok > b.tok[0]')
    }
    It 'moves: undo goes on when the plan that lists them fails: the targeted stage is left out and the last one, without a target, removes everything; twin: apply refuses by name' {
        $set = New-TfSet -Terraform (New-ScriptedTerraform -MovesPending -ListFails)
        Start-StampLogCapture
        $stages = @(foreach ($st in @((Get-StampData 'gates').undo.destroy_stages)) { [ordered]@{ name = [string] $st.name; arguments = @('destroy', '-input=false', '-auto-approve') + @($st.targets | ForEach-Object { "-target=$_" }) } })
        @($stages[-1].arguments | Where-Object { $_ -like '-target=*' }).Count | Should -Be 0 -Because 'the way out needs a last stage without targets'
        $null = $set.clients.terraform.Destroy($stages)
        $calls = @($set.terraform.Calls | Where-Object { $_.verb -notin 'version', 'init' })
        @($calls | ForEach-Object { $_.verb }) | Should -Be @('plan', 'plan', 'plan', 'show', 'apply')
        $calls[2].arguments | Should -Contain '-destroy'
        @(Get-StampLogLines | Where-Object { $_ -match 'removes everything at once' }).Count | Should -Be 1
        $e = { $set.clients.terraform.Apply('p1', @(Get-TerraformApplyStages), @{}, @()) } | Should -Throw -PassThru
        $ex = $e.Exception; while ($null -ne $ex.InnerException -and $ex -isnot [StampRefusal]) { $ex = $ex.InnerException }
        $ex.Reason | Should -Be 'terraform-moves-list-failed'
        $ex.Message | Should -Match 'Resource precondition failed'
    }
    It 'moves: a ring refuses, and nothing is written' {
        { Get-TerraformMoves -ShowJson '{"resource_changes":[{"address":"a","previous_address":"b"},{"address":"b","previous_address":"a"}]}' } | Should -Throw '*wait for each other*'
        @(Get-TerraformMoves -ShowJson '{"resource_changes":[{"address":"a"},{"address":"b","previous_address":"b"}]}').Count | Should -Be 0
    }
    It 'B: a destroy stage that fails is marked with its name, so undo can say which stage stopped' {
        $tf = New-ScriptedTerraform -Exit @{ plan = 1 } -ErrorText 'Error: boom'
        $set = New-TfSet -Terraform $tf
        $gates = Get-StampData 'gates'
        $stages = @(foreach ($st in @($gates.undo.destroy_stages)) { [ordered]@{ name = [string] $st.name; arguments = @('destroy', '-input=false', '-auto-approve') + @($st.targets | ForEach-Object { "-target=$_" }) } })
        $caught = $null
        try { $null = $set.clients.terraform.Destroy($stages) } catch { $caught = $_.Exception }
        $caught | Should -Not -BeNullOrEmpty
        Get-FailedStageName -Exception $caught | Should -Be ([string] $stages[0].name)
        Get-FailedStageName -Exception ([System.Exception]::new('plain')) | Should -Be '(not named)'
    }
}

Describe 'C1 (progress, through the live client and a scripted terraform): each CLI run is a stage event, started then done or failed' {
    AfterEach { Stop-StampProgress }
    It 'Plan: version, init, plan and show each start and end, in order, with seconds; no token or endpoint address in the file' {
        $file = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-progress-" + [guid]::NewGuid().ToString('N').Substring(0, 8)) 'progress.jsonl'
        Start-StampProgress -Path $file
        $tf = New-ScriptedTerraform
        $set = New-TfSet -Terraform $tf
        $null = $set.clients.terraform.Plan($set.values, @{})
        $events = @(Get-Content -LiteralPath $file | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable })
        @($events | ForEach-Object { "$($_.kind) $($_.id) $($_.state)" }) | Should -Be @(
            'stage terraform version started', 'stage terraform version done', 'stage terraform init started', 'stage terraform init done',
            'stage terraform plan (plan) started', 'stage terraform plan (plan) done', 'stage terraform show (plan) started', 'stage terraform show (plan) done')
        foreach ($e in $events) { $e.seconds | Should -BeGreaterOrEqual 0 }
        $plan = @($tf.Calls | Where-Object { $_.verb -eq 'plan' })[0]
        $raw = Get-Content -LiteralPath $file -Raw
        $raw | Should -Not -Match ([regex]::Escape($plan.environment['TF_VAR_oidc_request_token']))
        $raw | Should -Not -Match '127\.0\.0\.1'
    }
    It 'a run that exits non-zero is a failed stage, and the refusal is the one it was before' {
        $file = Join-Path ([System.IO.Path]::GetTempPath()) ("stamp-progress-" + [guid]::NewGuid().ToString('N').Substring(0, 8)) 'progress.jsonl'
        Start-StampProgress -Path $file
        $set = New-TfSet -Terraform (New-ScriptedTerraform -Exit @{ plan = 1 } -ErrorText 'Error: boom')
        Get-RefusalReason { $set.clients.terraform.Plan($set.values, @{}) } | Should -Be 'terraform-failed'
        $last = @(Get-Content -LiteralPath $file | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable })[-1]
        "$($last.kind) $($last.id) $($last.state)" | Should -Be 'stage terraform plan (plan) failed'
    }
}
