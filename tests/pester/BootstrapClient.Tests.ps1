# The live bootstrap client (J9: one Graph transport) with the transport and the az process scripted: no network, no sign-in.
# Every request the plan and the fleet identity tools make goes through lib/clients/Http.ps1 Send-LiveRequest with the
# operator's delegated token for the URL's resource; the client file itself never sees a token.
BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    . (Join-Path (Get-RepoRoot) 'lib' 'Common.ps1')
    . (Join-Path (Get-RepoRoot) 'lib' 'identity' 'BootstrapClient.ps1')
    $script:G = 'https://graph.microsoft.com/v1.0'
    $script:A = 'https://management.azure.com'
    $script:GraphToken = 'graph-' + [guid]::NewGuid().ToString('N')
    $script:ArmToken = 'arm-' + [guid]::NewGuid().ToString('N')
    function Get-Ok { param([string] $Body = '{"id":"x"}', [hashtable] $Headers = @{}) [ordered]@{ status = 200; headers = $Headers; body = $Body } }
    function Get-Status { param([int] $Status, [string] $Body = '', [hashtable] $Headers = @{}) [ordered]@{ status = $Status; headers = $Headers; body = $Body } }
    function New-ScriptedTransport {
        # Routes: @{ match = 'METHOD url' ('*' wildcard); reply = <response or scriptblock(n = hit count)> }; the first match answers.
        param([object[]] $Routes)
        $rec = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Routes = $Routes; Sleeps = [System.Collections.Generic.List[int]]::new(); Hits = @{} }
        $rec | Add-Member -MemberType ScriptProperty -Name Transport -Value {
            $self = $this
            { param($Request)
                $self.Calls.Add([ordered]@{ method = $Request.method; url = $Request.url; headers = @{} + $Request.headers; body = $Request.body; content_type = $Request.content_type })
                $key = "$($Request.method) $($Request.url)"
                foreach ($r in $self.Routes) {
                    if ($key -like $r.match) {
                        $n = 1 + $(if ($self.Hits.ContainsKey($r.match)) { $self.Hits[$r.match] } else { 0 })
                        $self.Hits[$r.match] = $n
                        if ($r.reply -is [scriptblock]) { return (& $r.reply $n) }
                        return $r.reply
                    }
                }
                throw "scripted transport: no route for $key"
            }.GetNewClosure()
        }
        $rec | Add-Member -MemberType ScriptProperty -Name Sleeper -Value {
            $self = $this
            { param([int] $Seconds) $self.Sleeps.Add($Seconds) }.GetNewClosure()
        }
        return $rec
    }
    function New-ScriptedAz {
        # Answers get-access-token per resource type and account show; records every argument list.
        param([int] $Exit = 0, [string] $Stderr = '')
        $rec = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Exit = $Exit; Stderr = $Stderr; GraphToken = $script:GraphToken; ArmToken = $script:ArmToken }
        $rec | Add-Member -MemberType ScriptProperty -Name Invoker -Value {
            $self = $this
            { param([string[]] $Arguments)
                $self.Calls.Add(@($Arguments))
                if ($self.Exit -ne 0) { return [pscustomobject]@{ exit = $self.Exit; stdout = ''; stderr = $self.Stderr } }
                $out = if ($Arguments -contains 'show') { [ordered]@{ tenantId = 't'; id = 's'; name = 'Example'; user = @{ name = 'operator@example.invalid' } } }
                elseif ($Arguments -contains 'arm') { [ordered]@{ accessToken = $self.ArmToken; expires_on = 4102444800; tokenType = 'Bearer' } }
                else { [ordered]@{ accessToken = $self.GraphToken; expires_on = 4102444800; tokenType = 'Bearer' } }
                return [pscustomobject]@{ exit = 0; stdout = ($out | ConvertTo-Json -Compress); stderr = '' }
            }.GetNewClosure()
        }
        return $rec
    }
    function New-Set {
        param([object[]] $Routes = @(), $Az = (New-ScriptedAz))
        $t = New-ScriptedTransport -Routes $Routes
        return [ordered]@{ client = (New-BootstrapClient -Transport $t.Transport -AzInvoker $Az.Invoker -Sleeper $t.Sleeper); transport = $t; az = $Az }
    }
    function Get-RefusalReason {
        param([Parameter(Mandatory)][scriptblock] $Block)
        try { $null = & $Block } catch {
            $ex = $_.Exception
            while ($null -ne $ex) { if ($ex -is [StampRefusal]) { return $ex.Reason }; $ex = $ex.InnerException }
            return "OTHER: $($_.Exception.Message)"
        }
        return 'NO-THROW'
    }
    function Get-ThrownMessage {
        param([Parameter(Mandatory)][scriptblock] $Block)
        try { $null = & $Block } catch { return $_.Exception.ToString() }
        return ''
    }
    $script:Rules = Get-StampData 'bootstrap-client'
    $script:Operator = (Get-StampData 'live-clients').operator
}

Describe 'the request (unit)' {
    It 'refuses a URL outside the data endpoints and a method outside the data list, before any token read or request' {
        $set = New-Set
        Get-RefusalReason { $set.client.Invoke('GET', 'https://example.invalid/v1.0/me', $null) } | Should -Be 'bootstrap-url'
        Get-RefusalReason { $set.client.Invoke('GET', "https://graph.microsoft.com/beta/me", $null) } | Should -Be 'bootstrap-url'
        Get-RefusalReason { $set.client.Invoke('HEAD', "$G/me", $null) } | Should -Be 'bootstrap-method'
        $set.transport.Calls.Count | Should -Be 0
        $set.az.Calls.Count | Should -Be 0
    }
    It 'the data endpoints are exactly Graph v1.0, its Conditional Access paths and ARM, mapped to the graph, graph_operator and arm token resources (J12)' {
        @($Rules.endpoints.Keys | Sort-Object) | Should -Be @('https://graph.microsoft.com/v1.0/', 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/', 'https://management.azure.com/')
        $Rules.endpoints['https://graph.microsoft.com/v1.0/'] | Should -Be 'graph'
        $Rules.endpoints['https://graph.microsoft.com/v1.0/identity/conditionalAccess/'] | Should -Be 'graph_operator'
        $Rules.endpoints['https://management.azure.com/'] | Should -Be 'arm'
        @($Operator.bootstrap_resources | Sort-Object) | Should -Be @('arm', 'graph', 'graph_operator')
        $Operator.signin_resource | Should -Be 'graph_operator'
    }
    It 'J12: a client built without the operator sign-in refuses a Conditional Access URL by name (signin-unwired) before any request; the az token never serves it' {
        $set = New-Set
        Get-RefusalReason { $set.client.Invoke('GET', "$G/identity/conditionalAccess/policies", $null) } | Should -Be 'signin-unwired'
        $set.transport.Calls.Count | Should -Be 0
    }
}

Describe 'the client (unit, scripted transport and az)' {
    It 'a Graph GET carries the operator Graph token from az account get-access-token --resource-type ms-graph, read once and cached; a filter space is percent-encoded' {
        $set = New-Set -Routes @(@{ match = "GET $G/applications?*"; reply = (Get-Ok '{"value":[{"id":"a1"}]}') })
        $r = $set.client.Invoke('GET', "$G/applications?`$filter=displayName eq 'x'", $null)
        @($r.value).Count | Should -Be 1
        $null = $set.client.Invoke('GET', "$G/applications?`$filter=displayName eq 'y'", $null)
        $set.transport.Calls.Count | Should -Be 2
        $set.transport.Calls[0].url | Should -Be "$G/applications?`$filter=displayName%20eq%20'x'"
        $set.transport.Calls[0].headers['Authorization'] | Should -Be "Bearer $GraphToken"
        $set.az.Calls.Count | Should -Be 1 -Because 'one token read per resource, cached for the run'
        @($set.az.Calls[0]) | Should -Be @($Operator.token_arguments['graph'])
        @($set.az.Calls | Where-Object { @($_) -contains 'login' }).Count | Should -Be 0
    }
    It 'an ARM PUT carries the operator ARM token (--resource-type arm) and the JSON body as sent' {
        $set = New-Set -Routes @(@{ match = "PUT $A/subscriptions/s/resourcegroups/rg?api-version=*"; reply = (Get-Ok '{"id":"/subscriptions/s/resourcegroups/rg","name":"rg"}') })
        $r = $set.client.Invoke('PUT', "$A/subscriptions/s/resourcegroups/rg?api-version=2021-04-01", '{"location":"eastus"}')
        $r.name | Should -Be 'rg'
        $set.transport.Calls[0].headers['Authorization'] | Should -Be "Bearer $ArmToken"
        $set.transport.Calls[0].body | Should -Be '{"location":"eastus"}'
        $set.transport.Calls[0].content_type | Should -Be 'application/json'
        @($set.az.Calls[0]) | Should -Be @($Operator.token_arguments['arm'])
    }
    It 'a call with no body sends none, and an empty answer (204) is $null' {
        $set = New-Set -Routes @(@{ match = "DELETE $G/applications/1"; reply = (Get-Status 204) })
        $set.client.Invoke('DELETE', "$G/applications/1", $null) | Should -BeNullOrEmpty
        $set.transport.Calls[0].body | Should -BeNullOrEmpty
    }
    It 'a non-2xx answer is the transport''s named refusal carrying the error code and never the token' {
        $set = New-Set -Routes @(@{ match = "POST $G/applications*"; reply = (Get-Status 403 '{"error":{"code":"Authorization_RequestDenied","message":"Insufficient privileges"}}') })
        Get-RefusalReason { $set.client.Invoke('POST', "$G/applications", '{}') } | Should -Be 'forbidden'
        $msg = Get-ThrownMessage { $set.client.Invoke('POST', "$G/applications", '{}') }
        $msg | Should -Match 'Authorization_RequestDenied'
        $msg | Should -Not -Match ([regex]::Escape($GraphToken))
    }
    It 'no az sign-in is the named refusal operator-not-signed-in, before any request' {
        $set = New-Set -Az (New-ScriptedAz -Exit 1 -Stderr "ERROR: Please run 'az login' to setup account.")
        Get-RefusalReason { $set.client.Invoke('GET', "$G/subscribedSkus", $null) } | Should -Be 'operator-not-signed-in'
        $set.transport.Calls.Count | Should -Be 0
    }
    It 'retries only the data-listed error code, the data number of times, sleeping the data seconds' {
        $url = "$A/subscriptions/s/providers/Microsoft.Authorization/roleAssignments/g?api-version=2022-04-01"
        $set = New-Set -Routes @(@{ match = "PUT $url"; reply = { param($n) if ($n -lt 3) { Get-Status 400 '{"error":{"code":"PrincipalNotFound","message":"Principal g does not exist in the directory"}}' } else { Get-Ok '{"id":"x"}' } } })
        $set.client.Invoke('PUT', $url, '{}').id | Should -Be 'x'
        $set.transport.Calls.Count | Should -Be 3
        @($set.transport.Sleeps) | Should -Be @([int] $Rules.retry.wait_seconds, [int] $Rules.retry.wait_seconds)

        $set2 = New-Set -Routes @(@{ match = "PUT $url"; reply = (Get-Status 400 '{"error":{"code":"PrincipalNotFound","message":"still replicating"}}') })
        Get-ThrownMessage { $set2.client.Invoke('PUT', $url, '{}') } | Should -Match 'PrincipalNotFound'
        $set2.transport.Calls.Count | Should -Be (1 + [int] $Rules.retry.attempts)
        $set2.transport.Sleeps.Count | Should -Be ([int] $Rules.retry.attempts)

        $set3 = New-Set -Routes @(@{ match = "PUT $url"; reply = (Get-Status 403 '{"error":{"code":"AuthorizationFailed","message":"no"}}') })
        Get-RefusalReason { $set3.client.Invoke('PUT', $url, '{}') } | Should -Be 'forbidden'
        $set3.transport.Calls.Count | Should -Be 1 -Because 'only the listed code is retried'
    }
    It 'List follows @odata.nextLink (Graph) and nextLink (ARM) to the end through the one paging path' {
        $set = New-Set -Routes @(
            @{ match = "GET $G/subscribedSkus"; reply = (Get-Ok ('{"value":[{"id":"1"},{"id":"2"}],"@odata.nextLink":"' + $G + '/subscribedSkus?$skiptoken=p2"}')) },
            @{ match = "GET $G/subscribedSkus?`$skiptoken=p2"; reply = (Get-Ok '{"value":[{"id":"3"}]}') },
            @{ match = "GET $A/subscriptions/s/resourcegroups?api-version=1"; reply = (Get-Ok ('{"value":[{"name":"a"}],"nextLink":"' + $A + '/subscriptions/s/resourcegroups?api-version=1&$skiptoken=n"}')) },
            @{ match = "GET $A/subscriptions/s/resourcegroups?api-version=1&`$skiptoken=n"; reply = (Get-Ok '{"value":[{"name":"b"}]}') }
        )
        @($set.client.List("$G/subscribedSkus") | ForEach-Object id) | Should -Be @('1', '2', '3')
        @($set.client.List("$A/subscriptions/s/resourcegroups?api-version=1") | ForEach-Object name) | Should -Be @('a', 'b')
        $set.transport.Calls.Count | Should -Be 4
    }
    It 'AccountShow runs az account show --output json and parses it; no other CLI verb exists in the client' {
        $set = New-Set
        $a = $set.client.AccountShow()
        $a.tenantId | Should -Be 't'
        @($set.az.Calls[0]) | Should -Be @($Operator.account_show_arguments)
        @($set.az.Calls[0]) | Should -Be @('account', 'show', '--output', 'json')
    }
}

Describe 'one transport (static)' {
    It 'the client file builds requests only: no Authorization header, no token read, no sign-in, no HttpClient of its own' {
        $code = (Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'lib' 'identity' 'BootstrapClient.ps1') | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $code | Should -Not -Match '(?i)authorization|get-access-token|bearer|HttpClient\]|Invoke-RestMethod|Invoke-WebRequest'
        $code | Should -Not -Match "'login'"
    }
    It 'the former CLI REST path is gone: `az rest` appears 0 times in lib/, ops/, data/ and the identity tools (count asserted)' {
        $files = @(Get-ChildItem -LiteralPath (Join-Path (Get-RepoRoot) 'lib'), (Join-Path (Get-RepoRoot) 'ops'), (Join-Path (Get-RepoRoot) 'data') -Recurse -File)
        $hits = @($files | ForEach-Object { Select-String -LiteralPath $_.FullName -Pattern 'az rest' -SimpleMatch } | ForEach-Object { "$($_.Path):$($_.LineNumber)" })
        $hits | Should -BeNullOrEmpty
        $hits.Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path (Get-RepoRoot) 'lib' 'identity' 'AzRestClient.ps1') | Should -BeFalse
    }
}
