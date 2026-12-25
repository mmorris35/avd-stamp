# stamp key's live-only lines, run to their result: the REAL client set (lib/Clients.ps1 with the fake switch off: the
# bootstrap client under a scripted az, the signer source's Token through the real token request) against a scripted
# transport that answers a 200, a 404 and a 403. A wrong parameter, URL or body on a line that only the live path runs
# fails here and not on the first real call. No network, no sign-in, documentation values only.
BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    . (Join-Path $PSScriptRoot 'LiveClientsConstants.ps1')
    $script:G1 = 'https://graph.microsoft.com/v1.0'
    $script:ObjectId = 'aaaaaaaa-0000-4000-8000-00000000000a'
    $script:DisplayName = [string] (Get-StampData 'bootstrap').display_name
    $script:Rules = Get-StampData 'key'
    $script:TokenUrl = "POST https://login.microsoftonline.com/$script:T/oauth2/v2.0/token"
    function Get-Ok { param([string] $Body = '{}') [ordered]@{ status = 200; headers = @{}; body = $Body } }
    function Get-Status { param([int] $Status, [string] $Body = '') [ordered]@{ status = $Status; headers = @{}; body = $Body } }
    function New-TestCertificate {
        param([string] $Subject = 'CN=another computer', [int] $Days = 300)
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new($Subject, $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        return $request.CreateSelfSigned([datetime]::UtcNow.AddMinutes(-5), [datetime]::UtcNow.AddDays($Days))
    }
    function ConvertTo-GraphRow {
        # A keyCredentials row as the GET of ONE application returns it (with key); -Listed: as a list returns it (key null).
        param($Certificate, [string] $Name, [switch] $Listed)
        return [ordered]@{
            customKeyIdentifier = $Certificate.Thumbprint; displayName = $Name; keyId = [guid]::NewGuid().ToString(); type = 'AsymmetricX509Cert'; usage = 'Verify'
            startDateTime = $Certificate.NotBefore.ToUniversalTime().ToString('o'); endDateTime = $Certificate.NotAfter.ToUniversalTime().ToString('o')
            key = $(if ($Listed) { $null } else { [Convert]::ToBase64String($Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)) })
        }
    }
    function New-KeyLiveSet {
        <#
          The live client set with every seam scripted. The scripted Graph holds one application; a PATCH that is let through
          replaces its rows (as Graph does), so the GET after it answers what was sent. -Patch / -Single / -Token: the answer
          for that call when it is not the 200 (a response, or a scriptblock(n) for the token).
        #>
        param($Patch, $Single, $Token, [object[]] $Rows)
        $signer = Get-Signer -Name 'software'
        $old = [pscustomobject]@{ Signer = $signer; Info = (Get-SignerInfo -Signer $signer -Options @{ KeySource = 'test-in-memory'; ClientId = $script:C }) }
        $fresh = [pscustomobject]@{ Signer = $signer; Info = (Get-SignerInfo -Signer $signer -Options @{ KeySource = 'test-in-memory'; ClientId = $script:C }) }
        if (-not $Rows) { $Rows = @((ConvertTo-GraphRow -Certificate $old.Info.Certificate -Name "stamp signer $($old.Info.Thumbprint)")) }
        $world = [pscustomobject]@{ Rows = @($Rows); Old = $old; New = $fresh; Sleeps = [System.Collections.Generic.List[int]]::new(); Removed = [System.Collections.Generic.List[string]]::new(); Calls = [System.Collections.Generic.List[object]]::new(); TokenHits = 0; Patch = $Patch; Single = $Single; Token = $Token; Stale = 0; StaleRows = @(); Patched = $false; AfterPatch = $null; Made = $false }
        $world | Add-Member ScriptMethod Handle {
            param($Request)
            $world = $this
            $copy = @{}; foreach ($k in @($Request.headers.Keys)) { $copy[[string] $k] = [string] $Request.headers[$k] }
            $world.Calls.Add([pscustomobject]@{ method = [string] $Request.method; url = [string] $Request.url; body = $Request.body; headers = $copy })
            $key = "$($Request.method) $($Request.url)"
            $app = [ordered]@{ id = $script:ObjectId; appId = $script:C; displayName = $script:DisplayName }
            if ($key -ceq $script:TokenUrl) {
                $world.TokenHits++
                if ($world.Token -is [scriptblock]) { return (& $world.Token $world.TokenHits) }
                if ($null -ne $world.Token) { return $world.Token }
                return (Get-Ok ([ordered]@{ token_type = 'Bearer'; expires_in = 3599; access_token = 'stamp-' + [guid]::NewGuid().ToString('N') } | ConvertTo-Json -Compress))
            }
            if ($key -like "GET $script:G1/organization[?]*") { return (Get-Ok ([ordered]@{ value = @([ordered]@{ id = $script:T; verifiedDomains = @([ordered]@{ name = 'example.onmicrosoft.com'; isDefault = $true }) }) } | ConvertTo-Json -Depth 6 -Compress)) }
            if ($key -like "GET $script:G1/applications[?]*") {
                $listed = @($world.Rows | ForEach-Object { $r = [ordered]@{}; foreach ($k in $_.Keys) { $r[$k] = $_[$k] }; $r['key'] = $null; $r })
                return (Get-Ok ([ordered]@{ value = @($app + [ordered]@{ keyCredentials = $listed; passwordCredentials = @() }) } | ConvertTo-Json -Depth 6 -Compress))
            }
            if ($key -ceq "GET $script:G1/applications/$script:ObjectId`?`$select=$([string] $script:Rules.graph.select)") {
                if ($null -ne $world.Single) { return $world.Single }
                # After a PATCH: AfterPatch answers instead (a 404 or a 403 on the read-back line); Stale reads answer the list as it was before.
                if ($world.Patched -and $null -ne $world.AfterPatch) { return $world.AfterPatch }
                if ($world.Patched -and $world.Stale -gt 0) { $world.Stale--; return (Get-Ok (($app + [ordered]@{ keyCredentials = @($world.StaleRows) }) | ConvertTo-Json -Depth 6 -Compress)) }
                return (Get-Ok (($app + [ordered]@{ keyCredentials = @($world.Rows) }) | ConvertTo-Json -Depth 6 -Compress))
            }
            if ($key -ceq "PATCH $script:G1/applications/$script:ObjectId") {
                if ($null -ne $world.Patch) { return $world.Patch }
                $sent = @(([string] $Request.body | ConvertFrom-Json -AsHashtable -Depth 8)['keyCredentials'])
                $world.StaleRows = @($world.Rows); $world.Patched = $true
                $world.Rows = @($sent | ForEach-Object {
                    $r = [ordered]@{}; foreach ($k in $_.Keys) { $r[$k] = $_[$k] }
                    if (-not $r.Contains('customKeyIdentifier')) { $r['customKeyIdentifier'] = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String([string] $r['key'])).Thumbprint; $r['keyId'] = [guid]::NewGuid().ToString() }
                    $r })
                return (Get-Status 204)
            }
            throw "scripted transport: no route for $key"
        }
        $transport = { param($Request) return $world.Handle($Request) }.GetNewClosure()
        $world | Add-Member ScriptMethod Az {
            param([string[]] $Arguments)
            $out = if ($Arguments -contains 'show') { [ordered]@{ tenantId = $script:T; id = $script:S; name = 'Example'; user = @{ name = 'operator@example.invalid' } } }
            else { [ordered]@{ accessToken = 'operator-' + [guid]::NewGuid().ToString('N'); expires_on = 4102444800; tokenType = 'Bearer' } }
            return [pscustomobject]@{ exit = 0; stdout = ($out | ConvertTo-Json -Compress); stderr = '' }
        }
        $az = { param([string[]] $Arguments) return $world.Az($Arguments) }.GetNewClosure()
        # The signer source's own lookups are scripted (no certificate store on this host); its Token is NOT: it is the real request.
        $world | Add-Member ScriptMethod Source {
            param($what, $a)
            $world = $this
            switch ([string] $what) {
                ''       { return $world.Old }
                'find'   { return $world.Old }
                'new'    { $world.Made = $true; return $world.New }
                'open'   { return $world.New }
                'local'  {
                    # This PC's store: the old key, and the new one from the moment it is made (what is this computer's own is decided by the store).
                    return @(@($world.Old) + @(if ($world.Made) { $world.New }) | ForEach-Object { [pscustomobject]@{ Thumbprint = $_.Info.Thumbprint; Signer = 'software'; NotBefore = $_.Info.Certificate.NotBefore.ToUniversalTime(); NotAfter = $_.Info.Certificate.NotAfter.ToUniversalTime() } })
                }
                'remove' { $world.Removed.Add([string] $a); return $true }
            }
        }
        $source = { param($what, $values, $a) $null = $values; return $world.Source([string] $what, $a) }.GetNewClosure()
        $saved = $env:STAMP_FAKE_CLIENTS
        try { $env:STAMP_FAKE_CLIENTS = $null; $clients = New-StampClients -Values $script:LiveValues -Transport $transport -AzInvoker $az -Sleeper { param([int] $Seconds) $null = $Seconds } -SignerSource $source }
        finally { $env:STAMP_FAKE_CLIENTS = $saved }
        # The wall clock would really wait; the test clock writes the waits down. Everything else in the set is the live one.
        $clock = [pscustomobject]@{ World = $world }
        $clock | Add-Member ScriptMethod Now { return [datetime]::UtcNow }
        $clock | Add-Member ScriptMethod Sleep { param([int] $Seconds) $this.World.Sleeps.Add($Seconds) }
        $clients.clock = $clock
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('stamp-keylive-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $dir 'state') -Force | Out-Null
        $valuesPath = Join-Path $dir 'values.json'
        $file = [ordered]@{}; foreach ($k in ($script:LiveValues.Keys | Sort-Object)) { $file[$k] = $script:LiveValues[$k] }; $file['signer_thumbprint'] = [string] $old.Info.Thumbprint
        $file | ConvertTo-Json | Set-Content -LiteralPath $valuesPath -Encoding utf8
        $V = @{}; foreach ($k in $file.Keys) { $V[$k] = $file[$k] }; $V['values_path'] = $valuesPath
        return [pscustomobject]@{ clients = $clients; world = $world; V = $V; values = $valuesPath; state = (Join-Path $dir 'state'); readback = [pscustomobject]@{ tenant_id = ''; counts = @{} } }
    }
    function Get-Reason {
        param([Parameter(Mandatory)][scriptblock] $Block)
        try { $null = & $Block } catch {
            $ex = $_.Exception
            while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if ($ex -is [StampRefusal]) { return $ex.Reason }
            return "OTHER: $($ex.Message)"
        }
        return 'NO-THROW'
    }
    function Get-TokenError { param([string] $Code) return ([ordered]@{ error = 'invalid_client'; error_description = "$Code`: The certificate with identifier used to sign the client assertion is not registered on application. Trace ID: 00000000-0000-0000-0000-000000000000" } | ConvertTo-Json -Compress) }
}

Describe 'stamp key through the live clients, every answer a 200' {
    BeforeAll {
        $script:set = New-KeyLiveSet
        $script:result = Invoke-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Name 'DESK-ALPHA'
        $script:calls = @($set.world.Calls)
    }
    It 'ends with the new key named in the values file, and a copy of the file as it was beside it' {
        $result.thumbprint | Should -Be $set.world.New.Info.Thumbprint
        $after = Get-Content -LiteralPath $set.values -Raw | ConvertFrom-Json -AsHashtable
        $after.signer | Should -Be ([string] $Rules.signer)
        $after.signer_thumbprint | Should -Be $set.world.New.Info.Thumbprint
        (Get-Content -LiteralPath "$($set.values).bak" -Raw | ConvertFrom-Json -AsHashtable).signer_thumbprint | Should -Be $set.world.Old.Info.Thumbprint
        $set.readback.counts.identity_certificates | Should -Be 2
    }
    It 'the calls in order: the ONE application is read with its certificates, ONE PATCH, the read after it, then three token requests' {
        $single = "$G1/applications/$ObjectId`?`$select=$([string] $Rules.graph.select)"
        $order = @($calls | Where-Object { $_.url -ceq $single -or $_.method -ceq 'PATCH' -or $_.url -like '*oauth2/v2.0/token' } | ForEach-Object { "$($_.method) $(if ($_.url -like '*token') { 'token' } else { 'application' })" })
        $order | Should -Be @('GET application', 'GET application', 'PATCH application', 'GET application', 'POST token', 'POST token', 'POST token')
    }
    It 'the PATCH carries the old row exactly as the single GET returned it, and the new one with its certificate and this computer''s name' {
        $patch = @($calls | Where-Object { $_.method -ceq 'PATCH' })
        $patch.Count | Should -Be 1
        $patch[0].url | Should -Be "$G1/applications/$ObjectId"
        $body = [string] $patch[0].body | ConvertFrom-Json -AsHashtable -Depth 8
        @($body.Keys) | Should -Be @('keyCredentials')
        $sent = @($body.keyCredentials)
        $sent.Count | Should -Be 2
        $first = (ConvertTo-GraphRow -Certificate $set.world.Old.Info.Certificate -Name "stamp signer $($set.world.Old.Info.Thumbprint)")
        @($sent[0].Keys | Sort-Object) | Should -Be @($first.Keys | Sort-Object) -Because 'no property added, dropped or renamed'
        foreach ($k in $first.Keys) {
            if ($k -ceq 'keyId') { continue }
            # The JSON reader turns the two dates into dates; the same instant goes back.
            if ($k -like '*DateTime') { (ConvertTo-KeyDate $sent[0][$k]) | Should -Be (ConvertTo-KeyDate $first[$k]) -Because "old row, $k" }
            else { [string] $sent[0][$k] | Should -Be ([string] $first[$k]) -Because "old row, $k" }
        }
        [string] $sent[0].keyId | Should -Match '^[0-9a-f-]{36}$'
        [string] $sent[1].key | Should -Be ([Convert]::ToBase64String($set.world.New.Info.Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)))
        [string] $sent[1].displayName | Should -Be 'stamp computer DESK-ALPHA'
        [string] $sent[1].type | Should -Be 'AsymmetricX509Cert'
        [string] $sent[1].usage | Should -Be 'Verify'
        $patch[0].headers['Authorization'] | Should -BeLike ('Bearer ' + 'operator-*') -Because 'the change is made under the operator''s sign-in'
    }
    It 'the token requests are the real ones: one per resource in data, each with an assertion the NEW certificate verifies' {
        $tokens = @($calls | Where-Object { $_.url -like '*oauth2/v2.0/token' })
        $scopes = (Get-StampData 'live-clients').token.scopes
        $want = @($scopes.Keys | ForEach-Object { [string] $scopes[$_] })
        $got = @($tokens | ForEach-Object { [uri]::UnescapeDataString((([string] $_.body -split '&' | Where-Object { $_ -like 'scope=*' }) -replace '^scope=', '')) })
        @($got | Sort-Object) | Should -Be @($want | Sort-Object)
        $got | Should -Contain 'https://storage.azure.com/.default' -Because 'Terraform''s state needs Azure Storage'
        foreach ($call in $tokens) {
            $jwt = [uri]::UnescapeDataString((([string] $call.body -split '&' | Where-Object { $_ -like 'client_assertion=*' }) -replace '^client_assertion=', ''))
            (Test-ClientAssertion -Jwt $jwt -Certificate $set.world.New.Info.Certificate -ClientId $C -Audience (Get-AssertionAudience -TenantId $T)).Valid | Should -BeTrue
            (Test-ClientAssertion -Jwt $jwt -Certificate $set.world.Old.Info.Certificate -ClientId $C -Audience (Get-AssertionAudience -TenantId $T)).Valid | Should -BeFalse -Because 'the new key alone'
        }
    }
    It 'stamp key -List reads the same application and counts its rows' {
        $list = Invoke-StampKeyList -Clients $set.clients -V $set.V -Readback $set.readback
        $list.rows | Should -Be 2
        $list.this_computer | Should -BeTrue
    }
}

Describe 'stamp key through the live clients: a 404 and a 403 on each live line' {
    It 'the GET of the ONE application answers <status>: refused as <reason>, no PATCH, no key in the values file' -ForEach @(@{ status = 404; reason = 'not-found' }, @{ status = 403; reason = 'forbidden' }) {
        $set = New-KeyLiveSet -Single (Get-Status $status '{"error":{"code":"Request_ResourceNotFound","message":"x"}}')
        $hash = (Get-FileHash -LiteralPath $set.values).Hash
        Get-Reason { Invoke-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Name 'DESK-ALPHA' } | Should -Be $reason
        @($set.world.Calls | Where-Object { $_.method -ceq 'PATCH' }).Count | Should -Be 0
        (Get-FileHash -LiteralPath $set.values).Hash | Should -Be $hash
    }
    It 'the PATCH answers <status>: refused as <reason>, no token asked for, the values file unchanged; the same command goes on with the same key' -ForEach @(@{ status = 404; reason = 'not-found' }, @{ status = 403; reason = 'forbidden' }) {
        $set = New-KeyLiveSet -Patch (Get-Status $status '{"error":{"code":"Authorization_RequestDenied","message":"Insufficient privileges to complete the operation."}}')
        $hash = (Get-FileHash -LiteralPath $set.values).Hash
        Get-Reason { Invoke-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Name 'DESK-ALPHA' } | Should -Be $reason
        $set.world.TokenHits | Should -Be 0
        (Get-FileHash -LiteralPath $set.values).Hash | Should -Be $hash
        (Read-KeyRecord -StateDir $set.state)['step'] | Should -Be 'uploading'
        $set.world.Patch = $null
        $again = Invoke-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Name 'DESK-ALPHA'
        $again.resumed | Should -BeTrue
        $again.rows | Should -Be 2
    }
    It 'the token request answers 401 with the data error twice, then 200: asked again after the data wait, and it ends well' {
        $set = New-KeyLiveSet -Token { param($n) if ($n -le 2) { Get-Status 401 (Get-TokenError 'AADSTS700027') } else { Get-Ok '{"token_type":"Bearer","expires_in":3599,"access_token":"x.y.z"}' } }
        $r = Invoke-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Name 'DESK-ALPHA'
        $r.thumbprint | Should -Be $set.world.New.Info.Thumbprint
        @($set.world.Sleeps) | Should -Be @([int] $Rules.proof.wait_seconds, [int] $Rules.proof.wait_seconds)
        $set.world.TokenHits | Should -Be 5
    }
    It 'the token request answers <status> with another error: refused as key-proof-failed at once, the values file unchanged' -ForEach @(@{ status = 403 }, @{ status = 404 }, @{ status = 401 }) {
        $set = New-KeyLiveSet -Token (Get-Status $status (Get-TokenError 'AADSTS700016'))
        $hash = (Get-FileHash -LiteralPath $set.values).Hash
        Get-Reason { Invoke-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Name 'DESK-ALPHA' } | Should -Be 'key-proof-failed'
        $set.world.TokenHits | Should -Be 1
        $set.world.Sleeps.Count | Should -Be 0
        (Get-FileHash -LiteralPath $set.values).Hash | Should -Be $hash
    }
    It 'the data error for longer than the data minutes: refused as key-not-accepted after exactly that long' {
        $set = New-KeyLiveSet -Token (Get-Status 401 (Get-TokenError 'AADSTS700027'))
        Get-Reason { Invoke-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Name 'DESK-ALPHA' } | Should -Be 'key-not-accepted'
        (@($set.world.Sleeps) | Measure-Object -Sum).Sum | Should -Be ([int] $Rules.proof.minutes * 60)
    }
}

Describe 'stamp key -Remove through the live clients' {
    BeforeEach {
        Mock Confirm-TypedPhrase { param($Name) $null = $Name; return $true }   # the typed word itself is tested end to end in Key.Tests.ps1
        $other = New-TestCertificate
        $script:set = New-KeyLiveSet
        $set.world.Rows = @($set.world.Rows) + @((ConvertTo-GraphRow -Certificate $other -Name 'stamp computer LAB-TWO'))
        $script:otherThumb = $other.Thumbprint
    }
    It 'a 204: the PATCH carries the rest as read, the row is gone at the read after it, and one token is asked for with the key in use' {
        $r = Remove-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Target 'LAB-TWO'
        $r.rows | Should -Be 1
        $r.own | Should -BeFalse
        $patch = @($set.world.Calls | Where-Object { $_.method -ceq 'PATCH' })
        $patch.Count | Should -Be 1
        $sent = @(([string] $patch[0].body | ConvertFrom-Json -AsHashtable -Depth 8).keyCredentials)
        $sent.Count | Should -Be 1
        [string] $sent[0].customKeyIdentifier | Should -Be $set.world.Old.Info.Thumbprint
        [string]::IsNullOrWhiteSpace([string] $sent[0].key) | Should -BeFalse
        $set.world.TokenHits | Should -Be 1
        $set.world.Removed.Count | Should -Be 0 -Because 'another computer''s key was never on this PC'
        Should -Invoke Confirm-TypedPhrase -Times 1 -Exactly -ParameterFilter { $Name -ceq [string] $Rules.remove.phrase }
    }
    It 'the PATCH answers <status>: refused as <reason>, and no token is asked for' -ForEach @(@{ status = 404; reason = 'not-found' }, @{ status = 403; reason = 'forbidden' }) {
        $set.world.Patch = Get-Status $status '{"error":{"code":"Authorization_RequestDenied","message":"x"}}'
        Get-Reason { Remove-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Target $otherThumb } | Should -Be $reason
        $set.world.TokenHits | Should -Be 0
        $set.world.Rows.Count | Should -Be 2
    }
    It 'the token after the removal answers 403: the refusal is the token request''s own, and nothing is deleted from this PC' {
        $set.world.Token = Get-Status 403 (Get-TokenError 'AADSTS700016')
        Get-Reason { Remove-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Target 'LAB-TWO' } | Should -Be 'token-request-failed'
        $set.world.Removed.Count | Should -Be 0
    }
}

Describe 'the read after the PATCH, through the live clients: asked again while Graph answers the older list' {
    It 'stamp key: two older answers (200), then the new list: two waits of the data seconds, ONE PATCH, and it ends well' {
        $set = New-KeyLiveSet
        $set.world.Stale = 2
        $result = Invoke-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Name 'DESK-ALPHA'
        $result.rows | Should -Be 2
        $wait = [int] $Rules.graph.readback.wait_seconds
        @($set.world.Sleeps | Where-Object { $_ -eq $wait }).Count | Should -Be 2
        @($set.world.Calls | Where-Object { $_.method -ceq 'PATCH' }).Count | Should -Be 1
        $at = [array]::IndexOf(@($set.world.Calls | ForEach-Object { $_.method }), 'PATCH')
        @($set.world.Calls | Select-Object -Skip ($at + 1) | Where-Object { $_.method -ceq 'GET' -and $_.url -like "$G1/applications/$ObjectId*" }).Count | Should -Be 3 -Because 'two older answers and the one that shows the change'
    }
    It 'stamp key: the older list for every read: refused as key-row-lost after the data reads, the values file unchanged' {
        $set = New-KeyLiveSet
        $set.world.Stale = 99
        $hash = (Get-FileHash -LiteralPath $set.values).Hash
        Get-Reason { Invoke-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Name 'DESK-ALPHA' } | Should -Be 'key-row-lost'
        $set.world.Sleeps.Count | Should -Be ([int] $Rules.graph.readback.attempts - 1)
        (Get-FileHash -LiteralPath $set.values).Hash | Should -Be $hash
        $set.world.TokenHits | Should -Be 0
    }
    It 'stamp key: the read after the PATCH answers <status>: refused as <reason>, no token asked for, the values file unchanged' -ForEach @(@{ status = 404; reason = 'not-found' }, @{ status = 403; reason = 'forbidden' }) {
        $set = New-KeyLiveSet
        $set.world.AfterPatch = Get-Status $status '{"error":{"code":"x","message":"scripted"}}'
        $hash = (Get-FileHash -LiteralPath $set.values).Hash
        Get-Reason { Invoke-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Name 'DESK-ALPHA' } | Should -Be $reason
        $set.world.TokenHits | Should -Be 0
        (Get-FileHash -LiteralPath $set.values).Hash | Should -Be $hash
    }
    It 'stamp key -Remove: two older answers, then the row is off; one token with the key in use' {
        $other = New-TestCertificate
        $set = New-KeyLiveSet
        $set.world.Rows = @($set.world.Rows) + @((ConvertTo-GraphRow -Certificate $other -Name 'stamp computer LAB-TWO'))
        $set.world.Stale = 2
        Mock Confirm-TypedPhrase { param($Name) $null = $Name; return $true }   # the typed word itself is tested end to end in Key.Tests.ps1
        $r = Remove-StampKey -Clients $set.clients -V $set.V -Readback $set.readback -StateDir $set.state -Target 'LAB-TWO'
        $r.rows | Should -Be 1
        @($set.world.Sleeps | Where-Object { $_ -eq [int] $Rules.graph.readback.wait_seconds }).Count | Should -Be 2
        $set.world.TokenHits | Should -Be 1
    }
}

Describe 'the signer source''s own lines with nothing scripted (lib/clients/Tokens.ps1 New-StampSignerSource)' {
    BeforeAll {
        $script:src = New-StampSignerSource
        $script:values = @{ profile = 'personal-research'; signer = 'software'; tenant_id = $T; client_id = [guid]::NewGuid().ToString() }
    }
    It 'Get-KeyValuesFor names another signer and key in a COPY; the values themselves stay as they are' {
        $copy = Get-KeyValuesFor -Values $values -SignerName 'tpm' -Thumbprint ('A' * 40)
        $copy.signer | Should -Be 'tpm'; $copy.signer_thumbprint | Should -Be ('A' * 40); $copy.client_id | Should -Be $values.client_id
        $values.signer | Should -Be 'software'; $values.ContainsKey('signer_thumbprint') | Should -BeFalse
    }
    It 'Find answers nothing when the values file names no key, and nothing when the named key is not on this PC' {
        $src.Find($values) | Should -BeNullOrEmpty
        $src.Find((Get-KeyValuesFor -Values $values -SignerName 'software' -Thumbprint ('B' * 40))) | Should -BeNullOrEmpty
    }
    It 'Open refuses a key that is not on this PC by the signer''s own name, and a signer the profile does not allow by the profile''s' {
        { $src.Open($values, 'software', ('B' * 40)) } | Should -Throw '*refused: software-signer-*'
        $enclave = @{} + $values; $enclave['profile'] = 'customer-enclave'
        { $src.Open($enclave, 'software', ('B' * 40)) } | Should -Throw '*signer-not-allowed*'
    }
    It 'Request-StampKeyToken refuses a resource that data does not name, before any request' {
        $e = { Request-StampKeyToken -Values $values -Pair ([pscustomobject]@{ Signer = $null; Info = $null }) -Resource 'nowhere' -Transport { throw 'no request may be sent' } } | Should -Throw -PassThru
        $e.Exception.Reason | Should -Be 'token-resource'
    }
    It 'off Windows there is no store: Local is empty, New and Remove refuse by name' -Skip:($IsWindows) {
        @($src.Local($values)).Count | Should -Be 0
        { $src.New($values, 'software') } | Should -Throw '*software-signer-needs-windows*'
        { $src.New($values, 'tpm') } | Should -Throw '*tpm-signer-unavailable*'
        { $src.Remove($values, ('B' * 40)) } | Should -Throw '*signer-cert-not-local*'
    }
    It 'on Windows, through the real store: New makes a key, Local and Find and Open see it, it signs a probe, Remove deletes it' -Skip:(-not $IsWindows) {
        $pair = $src.New($values, 'software')
        try {
            $thumb = [string] $pair.Info.Thumbprint
            @($src.Local($values) | Where-Object { $_.Thumbprint -eq $thumb -and $_.Signer -eq 'software' }).Count | Should -Be 1
            $named = Get-KeyValuesFor -Values $values -SignerName 'software' -Thumbprint $thumb
            $src.Find($named).Info.Thumbprint | Should -Be $thumb
            $opened = $src.Open($values, 'software', $thumb)
            $opened.Info.Provider | Should -Be ([string] (Get-SignerSettings).software.provider)
            { Assert-KeyProbe -Pair $opened -V $named } | Should -Not -Throw
            $src.Remove($values, $thumb) | Should -BeTrue
            @($src.Local($values) | Where-Object { $_.Thumbprint -eq $thumb }).Count | Should -Be 0
            $src.Find($named) | Should -BeNullOrEmpty
        }
        finally { Get-ChildItem Cert:\CurrentUser\My | Where-Object Thumbprint -eq $pair.Info.Thumbprint | Remove-Item -DeleteKey -Force -ErrorAction SilentlyContinue }
    }
}
