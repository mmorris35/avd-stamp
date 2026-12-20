# Check 8: no private key, certificate or token file in the tree; the J3 code names no tenant and makes no network call.
BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    $script:Root = Get-RepoRoot
    $script:Tracked = Get-TrackedFiles
}

Describe 'tracked files (unit)' {
    It 'tracks no *.pfx, *.pem, *.key, *.p12, *.cer or *.crt file' {
        @($script:Tracked | Where-Object { $_ -match '\.(pfx|pem|key|p12|cer|crt)$' }) | Should -BeNullOrEmpty
    }
    It 'tracks no token file, tfvars.json (other than the example) or state' {
        @($script:Tracked | Where-Object { $_ -match '(^|/)assertion-token$' }) | Should -BeNullOrEmpty
        @($script:Tracked | Where-Object { $_ -match '\.tfvars(\.json)?$' -and $_ -ne 'example.tfvars.json' }) | Should -BeNullOrEmpty
    }
    It 'no tracked text contains a private key block or a bearer-token literal' {
        foreach ($f in $script:Tracked) {
            $path = Join-Path $script:Root $f
            if ($f -match '\.(png|jpg|ico)$' -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            $text = Get-Content -LiteralPath $path -Raw -ErrorAction SilentlyContinue
            if ($null -eq $text) { continue }
            $text | Should -Not -Match 'BEGIN [A-Z ]*PRIVATE KEY' -Because $f
            $text | Should -Not -Match '(?i)^\s*oidc_request_token\s*[=:]\s*"[A-Za-z0-9_-]{40,}"' -Because $f
        }
    }
    It '.gitignore keeps the saved tooling and the operator files out' {
        $gi = Get-Content -LiteralPath (Join-Path $script:Root '.gitignore') -Raw
        # \r? because a Windows checkout ends each line with CRLF (B4).
        $gi | Should -Match '(?m)^tools/\r?$'
        $gi | Should -Match '(?m)^\.stamp/\r?$'
    }
}

Describe 'J3 code (unit)' {
    It 'lib/identity, lib/assertion-endpoint and signers make no network call and name no tenant' {
        $files = @(Get-ChildItem (Join-Path $script:Root 'lib' 'identity'), (Join-Path $script:Root 'lib' 'assertion-endpoint'), (Join-Path $script:Root 'signers') -Recurse -Filter '*.ps1')
        foreach ($f in $files) {
            $t = Get-Content -LiteralPath $f.FullName -Raw
            $t | Should -Not -Match 'Invoke-RestMethod|Invoke-WebRequest|HttpClient\]|Connect-(Mg|Az)|az login' -Because $f.Name
            $t | Should -Not -Match '\.onmicrosoft\.com' -Because $f.Name
        }
    }
    It 'tests use only loopback and documentation addresses' {
        foreach ($f in @(Get-ChildItem $PSScriptRoot -Recurse -Filter '*.ps1')) {
            $ips = @([regex]::Matches((Get-Content -LiteralPath $f.FullName -Raw), '\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b') | ForEach-Object Value | Sort-Object -Unique)
            foreach ($ip in $ips) { $ip | Should -Match '^(127\.0\.0\.\d+|0\.0\.0\.0|10\.0\.0\.5|203\.0\.113\.\d+|198\.51\.100\.\d+|192\.0\.2\.\d+)$' -Because $f.Name }
        }
    }
    It 'the exchange audience and the token endpoint template are data, not literals in lib' {
        $libs = @(Get-ChildItem (Join-Path $script:Root 'lib' 'identity'), (Join-Path $script:Root 'lib' 'assertion-endpoint'), (Join-Path $script:Root 'signers') -Recurse -Filter '*.ps1')
        foreach ($f in $libs) {
            $t = Get-Content -LiteralPath $f.FullName -Raw
            # Comments may quote the contract; code lines may not carry the literals.
            $code = ($t -split "`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
            $code | Should -Not -Match 'api://AzureADTokenExchange' -Because $f.Name
            $code | Should -Not -Match 'login\.microsoftonline\.com' -Because $f.Name
        }
    }
}
