# The live Graph/ARM client (fleet identity design v2 section 6) without az: a scripted invoker stands in for the az
# process and records the argument list it would have run. No network, no sign-in.
BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    . (Join-Path (Get-RepoRoot) 'lib' 'identity' 'AzRestClient.ps1')
    function New-ScriptedInvoker {
        # Returns @{ Calls; Invoker }: each call records the arguments, a copy of the body file (content, mode, exists),
        # and answers from $Replies in order (the last repeats).
        param([object[]] $Replies)
        $rec = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Replies = $Replies; Sleeps = [System.Collections.Generic.List[int]]::new() }
        $rec | Add-Member -MemberType ScriptProperty -Name Invoker -Value {
            $self = $this
            { param([string[]] $Arguments)
                $body = $null
                $i = [array]::IndexOf($Arguments, '--body')
                if ($i -ge 0) {
                    $path = $Arguments[$i + 1].Substring(1)
                    $mode = if ($IsWindows) { 'n/a' } else { [string] [System.IO.File]::GetUnixFileMode($path) }
                    $body = [pscustomobject]@{ path = $path; text = (Get-Content -LiteralPath $path -Raw); mode = $mode }
                }
                $self.Calls.Add([pscustomobject]@{ args = @($Arguments); body = $body })
                $n = [math]::Min($self.Calls.Count, $self.Replies.Count) - 1
                return $self.Replies[$n]
            }.GetNewClosure()
        }
        $rec | Add-Member -MemberType ScriptProperty -Name Sleeper -Value {
            $self = $this
            { param([int] $Seconds) $self.Sleeps.Add($Seconds) }.GetNewClosure()
        }
        return $rec
    }
    function Get-Ok { param([string] $Out = '{"id":"x"}') [pscustomobject]@{ exit = 0; stdout = $Out; stderr = '' } }
}

Describe 'az rest argument list (unit)' {
    It 'a GET is exactly: rest --method get --url <url> --output json' {
        $rules = Get-AzRestRules
        $a = New-AzRestArguments -Method 'GET' -Url 'https://graph.microsoft.com/v1.0/subscribedSkus' -Rules $rules
        $a | Should -Be @('rest', '--method', 'get', '--url', 'https://graph.microsoft.com/v1.0/subscribedSkus', '--output', 'json')
    }
    It 'a PUT with a body adds --body @<file>' {
        $a = New-AzRestArguments -Method 'PUT' -Url 'https://management.azure.com/subscriptions/x?api-version=1' -BodyFile '/tmp/b.json' -Rules (Get-AzRestRules)
        $a | Should -Be @('rest', '--method', 'put', '--url', 'https://management.azure.com/subscriptions/x?api-version=1', '--body', '@/tmp/b.json', '--output', 'json')
    }
    It 'refuses a URL outside the data endpoints and a method outside the data list, before az runs' {
        $rec = New-ScriptedInvoker -Replies @((Get-Ok))
        $c = New-AzRestClient -Invoker $rec.Invoker -Sleeper $rec.Sleeper
        { $c.Invoke('GET', 'https://example.invalid/v1.0/me', $null) } | Should -Throw '*az-rest-url*'
        { $c.Invoke('GET', 'https://graph.microsoft.com/beta/me', $null) } | Should -Throw '*az-rest-url*'
        { $c.Invoke('HEAD', 'https://graph.microsoft.com/v1.0/me', $null) } | Should -Throw '*az-rest-method*'
        $rec.Calls.Count | Should -Be 0
    }
}

Describe 'the client (unit, scripted invoker)' {
    It 'Invoke runs az with the list, parses JSON, and passes the body through a 0600 temp file that is gone afterwards' {
        $rec = New-ScriptedInvoker -Replies @((Get-Ok '{"id":"abc","value":[1,2]}'))
        $c = New-AzRestClient -Invoker $rec.Invoker -Sleeper $rec.Sleeper
        $r = $c.Invoke('POST', 'https://graph.microsoft.com/v1.0/applications', '{"displayName":"x"}')
        $r.id | Should -Be 'abc'
        $rec.Calls.Count | Should -Be 1
        $call = $rec.Calls[0]
        $call.args[0..4] | Should -Be @('rest', '--method', 'post', '--url', 'https://graph.microsoft.com/v1.0/applications')
        $call.body.text | Should -BeExactly '{"displayName":"x"}'
        if (-not $IsWindows) { [System.IO.UnixFileMode] $call.body.mode | Should -Be ([System.IO.UnixFileMode] 'UserRead, UserWrite') }   # compare the flags, not their string order
        Test-Path -LiteralPath $call.body.path | Should -BeFalse
    }
    It 'a call with no body passes no --body, and empty output (204) is $null' {
        $rec = New-ScriptedInvoker -Replies @((Get-Ok ''))
        $c = New-AzRestClient -Invoker $rec.Invoker -Sleeper $rec.Sleeper
        $c.Invoke('DELETE', 'https://graph.microsoft.com/v1.0/applications/1', $null) | Should -BeNullOrEmpty
        $rec.Calls[0].args | Should -Not -Contain '--body'
    }
    It 'a non-zero exit is a named refusal carrying the first stderr line, and the body file is still deleted' {
        $rec = New-ScriptedInvoker -Replies @([pscustomobject]@{ exit = 1; stdout = ''; stderr = "`nERROR: Forbidden({`"error`":{`"code`":`"Authorization_RequestDenied`"}})`nsecond line" })
        $c = New-AzRestClient -Invoker $rec.Invoker -Sleeper $rec.Sleeper
        { $c.Invoke('POST', 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/namedLocations?x=1', '{}') } | Should -Throw '*az-rest-failed: az rest post https://graph.microsoft.com/v1.0/identity/conditionalAccess/namedLocations exited 1: ERROR: Forbidden*'
        Test-Path -LiteralPath $rec.Calls[0].body.path | Should -BeFalse
    }
    It 'retries only the data-listed error code, the data number of times, sleeping the data seconds' {
        $rules = Get-AzRestRules
        $pnf = [pscustomobject]@{ exit = 1; stdout = ''; stderr = 'ERROR: (PrincipalNotFound) Principal x does not exist in the directory' }
        $rec = New-ScriptedInvoker -Replies @($pnf, $pnf, (Get-Ok))
        $c = New-AzRestClient -Invoker $rec.Invoker -Sleeper $rec.Sleeper
        $c.Invoke('PUT', 'https://management.azure.com/subscriptions/s/providers/Microsoft.Authorization/roleAssignments/g?api-version=2022-04-01', '{}').id | Should -Be 'x'
        $rec.Calls.Count | Should -Be 3
        @($rec.Sleeps) | Should -Be @([int] $rules.retry.wait_seconds, [int] $rules.retry.wait_seconds)
        $rec2 = New-ScriptedInvoker -Replies @($pnf)
        $c2 = New-AzRestClient -Invoker $rec2.Invoker -Sleeper $rec2.Sleeper
        { $c2.Invoke('PUT', 'https://management.azure.com/x', '{}') } | Should -Throw '*az-rest-failed*PrincipalNotFound*'
        $rec2.Calls.Count | Should -Be ([int] $rules.retry.attempts + 1)
        $other = [pscustomobject]@{ exit = 1; stdout = ''; stderr = 'ERROR: (AuthorizationFailed) no' }
        $rec3 = New-ScriptedInvoker -Replies @($other)
        $c3 = New-AzRestClient -Invoker $rec3.Invoker -Sleeper $rec3.Sleeper
        { $c3.Invoke('PUT', 'https://management.azure.com/x', '{}') } | Should -Throw '*AuthorizationFailed*'
        $rec3.Calls.Count | Should -Be 1
    }
    It 'AccountShow runs az account show --output json and parses it' {
        $rec = New-ScriptedInvoker -Replies @((Get-Ok '{"id":"s","tenantId":"t"}'))
        $c = New-AzRestClient -Invoker $rec.Invoker -Sleeper $rec.Sleeper
        $a = $c.AccountShow()
        $a.tenantId | Should -Be 't'
        $rec.Calls[0].args | Should -Be @('account', 'show', '--output', 'json')
    }
    It 'the client code handles no token: no Authorization header, no get-access-token, no sign-in' {
        $code = (Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'lib' 'identity' 'AzRestClient.ps1') | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $code | Should -Not -Match '(?i)authorization|get-access-token|bearer|--headers'
        $code | Should -Not -Match "'login'"
    }
}
