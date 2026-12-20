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

Describe 'rendered values (end-to-end)' {
    BeforeAll {
        $script:Dir = New-TestRunDir
        $script:Ep = Start-AssertionEndpoint -Signer $script:Pair.Signer -SignerInfo $script:Pair.Info -ClientId $script:TestClientId -TenantId $script:TestTenantId -RunDir $script:Dir
        $script:Rendered = Export-ProviderValues -Endpoint $script:Ep -Path (Join-Path $script:Dir 'assertion.auto.tfvars.json')
    }
    AfterAll { Stop-AssertionEndpoint -Endpoint $script:Ep }
    It 'writes exactly the two J1 variables, pointing at the running endpoint, in a private file' {
        $values = Get-Content -LiteralPath $script:Rendered -Raw | ConvertFrom-Json
        @($values.PSObject.Properties.Name | Sort-Object) | Should -Be @('oidc_request_token', 'oidc_request_url')
        $values.oidc_request_url | Should -Be $script:Ep.Url
        $values.oidc_request_token | Should -Be ((Get-Content -LiteralPath $script:Ep.TokenPath -Raw).Trim())
        Test-PrivateFile -Path $script:Rendered | Should -BeTrue
        (Invoke-EndpointRequest -Url $values.oidc_request_url -Token $values.oidc_request_token).Status | Should -Be 200
    }
    It 'the rendered file name is one the repo gate refuses to commit (*.tfvars.json)' {
        $script:Rendered | Should -Match '\.tfvars\.json$'
        (Get-Content -LiteralPath (Join-Path $script:Root '.gitignore') -Raw) | Should -Match '(?m)^\*\.tfvars\.json$'
    }
    It 'terraform validate passes, and the root plan test accepts the rendered values (mock providers)' -Skip:(-not $HasTerraform) {
        $work = Join-Path $script:Dir 'tf'
        New-Item -ItemType Directory -Path $work | Out-Null
        Copy-Item (Join-Path $script:Root '*.tf') $work
        Copy-Item (Join-Path $script:Root '.terraform.lock.hcl') $work
        Copy-Item (Join-Path $script:Root 'modules') $work -Recurse
        New-Item -ItemType Directory -Path (Join-Path $work 'tests') | Out-Null
        # The copied root test loses its own oidc_request_* values, so the rendered file is their only source.
        $rootTest = Get-Content -LiteralPath (Join-Path $script:Root 'tests' 'root.tftest.hcl') | Where-Object { $_ -notmatch '^\s*oidc_request_(url|token)\s*=' }
        $rootTest | Should -Not -Match 'oidc_request_'
        $rootTest | Set-Content -LiteralPath (Join-Path $work 'tests' 'root.tftest.hcl')
        $env:CHECKPOINT_DISABLE = '1'
        $init = & terraform -chdir="$work" init -backend=false -lockfile=readonly -no-color 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $init
        $validate = & terraform -chdir="$work" validate -no-color 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $validate
        $validate | Should -Match 'Success'
        $test = & terraform -chdir="$work" test -no-color -var-file="$($script:Rendered)" 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $test
        $summary = [regex]::Match($test, 'Success! (\d+) passed, (\d+) failed')
        $summary.Success | Should -BeTrue -Because $test
        [int] $summary.Groups[1].Value | Should -BeGreaterThan 0
        [int] $summary.Groups[2].Value | Should -Be 0
        Write-Host ("terraform test with the rendered values: " + $summary.Value)
        # Twin: without the rendered file the same runs cannot start (the two ephemeral variables have no default).
        $without = & terraform -chdir="$work" test -no-color 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $without | Should -Match 'oidc_request_(url|token)'
    }
}
