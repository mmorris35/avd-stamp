# Check 6: all four J1 providers reach the endpoint through the ephemeral variables; the rendered values validate with Terraform.
# Decided at discovery so -Skip can read it: the Terraform step runs wherever terraform is on PATH (build host, CI).
$HasTerraform = [bool] (Get-Command terraform -ErrorAction SilentlyContinue)

BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    $script:Root = Get-RepoRoot
    $script:Pair = New-TestSignerPair
}

Describe 'providers.tf and variables.tf (unit)' {
    It 'declares oidc_request_url and oidc_request_token as ephemeral and sensitive' {
        $vars = Get-Content -LiteralPath (Join-Path $script:Root 'variables.tf') -Raw
        foreach ($v in 'oidc_request_url', 'oidc_request_token') {
            $block = [regex]::Match($vars, "variable `"$v`" \{(?<body>[^}]*)\}").Groups['body'].Value
            $block | Should -Match 'ephemeral\s*=\s*true'
            $block | Should -Match 'sensitive\s*=\s*true'
        }
    }
    It 'all four providers use OIDC with the endpoint URL and token variables, and no CLI fallback' {
        $tf = Get-Content -LiteralPath (Join-Path $script:Root 'providers.tf') -Raw
        $blocks = [regex]::Matches($tf, 'provider "(?<name>[a-z]+)" \{(?<body>(?:[^{}]|\{[^{}]*\})*)\}')
        @($blocks | ForEach-Object { $_.Groups['name'].Value } | Sort-Object) | Should -Be @('azapi', 'azuread', 'azurerm', 'msgraph')
        foreach ($b in $blocks) {
            $body = $b.Groups['body'].Value
            $body | Should -Match 'use_oidc\s*=\s*true'
            $body | Should -Match 'oidc_request_url\s*=\s*var\.oidc_request_url'
            $body | Should -Match 'oidc_request_token\s*=\s*var\.oidc_request_token'
            $body | Should -Match 'use_cli\s*=\s*false'
            $body | Should -Not -Match 'client_secret'
        }
    }
}

Describe 'provider environment (end-to-end)' {
    BeforeAll {
        $script:Dir = New-TestRunDir
        $script:Ep = Start-AssertionEndpoint -Signer $script:Pair.Signer -SignerInfo $script:Pair.Info -ClientId $script:TestClientId -TenantId $script:TestTenantId -RunDir $script:Dir
        $script:EnvValues = Get-ProviderEnvironment -Endpoint $script:Ep
    }
    AfterAll { if (-not $script:Ep.Stopped) { Stop-AssertionEndpoint -Endpoint $script:Ep } }
    It 'returns exactly the two J1 variables as TF_VAR_ entries, pointing at the running endpoint' {
        @($script:EnvValues.Keys | Sort-Object) | Should -Be @('TF_VAR_oidc_request_token', 'TF_VAR_oidc_request_url')
        $script:EnvValues.TF_VAR_oidc_request_url | Should -Be $script:Ep.Url
        $script:EnvValues.TF_VAR_oidc_request_token | Should -Be ((Get-Content -LiteralPath $script:Ep.TokenPath -Raw).Trim())
        (Invoke-EndpointRequest -Url $script:EnvValues.TF_VAR_oidc_request_url -Token $script:EnvValues.TF_VAR_oidc_request_token).Status | Should -Be 200
    }
    It 'twin [B3]: no second copy of the token is written: the run dir holds only the token file' {
        @(Get-ChildItem -LiteralPath $script:Ep.RunDir -File | ForEach-Object Name) | Should -Be @('assertion-token')
    }
    It 'terraform validate passes, and the root plan test accepts the values from the environment (mock providers)' -Skip:(-not $HasTerraform) {
        $work = Join-Path $script:Dir 'tf'
        New-Item -ItemType Directory -Path $work | Out-Null
        Copy-Item (Join-Path $script:Root '*.tf') $work
        Copy-Item (Join-Path $script:Root '.terraform.lock.hcl') $work
        Copy-Item (Join-Path $script:Root 'modules') $work -Recurse
        Copy-Item (Join-Path $script:Root 'data') $work -Recurse   # J5: modules/avd reads its lists from data/avd.json
        New-Item -ItemType Directory -Path (Join-Path $work 'tests') | Out-Null
        # The copied root test loses its own oidc_request_* values, so the environment is their only source.
        $rootTest = Get-Content -LiteralPath (Join-Path $script:Root 'tests' 'root.tftest.hcl') | Where-Object { $_ -notmatch '^\s*oidc_request_(url|token)\s*=' }
        $rootTest | Should -Not -Match 'oidc_request_'
        $rootTest | Set-Content -LiteralPath (Join-Path $work 'tests' 'root.tftest.hcl')
        $env:CHECKPOINT_DISABLE = '1'
        $init = & terraform -chdir="$work" init -backend=false -lockfile=readonly -no-color 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $init
        $validate = & terraform -chdir="$work" validate -no-color 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $validate
        $validate | Should -Match 'Success'
        try {
            foreach ($k in $script:EnvValues.Keys) { Set-Item -Path "env:$k" -Value $script:EnvValues[$k] }
            $test = & terraform -chdir="$work" test -no-color 2>&1 | Out-String
            $rc = $LASTEXITCODE
        } finally {
            foreach ($k in $script:EnvValues.Keys) { Remove-Item -Path "env:$k" -ErrorAction SilentlyContinue }
        }
        $rc | Should -Be 0 -Because $test
        $summary = [regex]::Match($test, 'Success! (\d+) passed, (\d+) failed')
        $summary.Success | Should -BeTrue -Because $test
        [int] $summary.Groups[1].Value | Should -BeGreaterThan 0
        [int] $summary.Groups[2].Value | Should -Be 0
        Write-Host ("terraform test with the values from the environment: " + $summary.Value)
        # Twin: without the environment the same runs cannot start (the two ephemeral variables have no default).
        $without = & terraform -chdir="$work" test -no-color 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $without | Should -Match 'oidc_request_(url|token)'
    }
    It 'refuses after Stop' {
        Stop-AssertionEndpoint -Endpoint $script:Ep
        { Get-ProviderEnvironment -Endpoint $script:Ep } | Should -Throw '*endpoint-stopped*'
    }
}
