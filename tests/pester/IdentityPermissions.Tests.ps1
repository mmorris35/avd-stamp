# Check 1: identity as data. Every row cited; *.ReadWrite.All only from the allow list; two permissions refused always, in code [J3-1].
BeforeAll {
    . (Join-Path $PSScriptRoot 'IdentityHelpers.ps1')
    $script:DataPath = Join-Path (Get-RepoRoot) 'data' 'identity-permissions.json'
    function Save-Variant {
        param([scriptblock] $Edit)
        $data = Get-Content -LiteralPath $script:DataPath -Raw | ConvertFrom-Json
        & $Edit $data
        $path = Join-Path ([System.IO.Path]::GetTempPath()) ("idperm-" + [guid]::NewGuid().ToString('N') + '.json')
        $data | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding utf8
        $path
    }
    function New-Row {
        param([string] $Name, [string] $Learn = 'https://learn.microsoft.com/en-us/graph/permissions-reference', [string] $Scope = 'tenant')
        [pscustomobject]@{ name = $Name; id = [guid]::NewGuid().ToString(); scope = $Scope; reason = 'test row'; learn = $Learn }
    }
}

Describe 'data/identity-permissions.json (unit)' {
    It 'loads and every row carries a learn.microsoft.com citation, a GUID id and a scope' {
        $data = Get-IdentityPermissions
        $rows = @($data.graph_application_permissions) + @($data.azure_roles) + @($data.constrained_roles)
        $rows.Count | Should -BeGreaterThan 0
        foreach ($row in $rows) {
            $row.learn | Should -Match '^https://learn\.microsoft\.com/'
            $row.id | Should -Match '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
        }
        foreach ($row in @($data.azure_roles)) { $row.scope | Should -Be 'resource-group' }
        foreach ($row in @($data.graph_application_permissions)) { $row.scope | Should -Be 'tenant' }
    }
    It 'holds no tenant-wide write permission beyond the allow list and none of the always-refused ones' {
        $data = Get-IdentityPermissions
        $names = @($data.graph_application_permissions | ForEach-Object name)
        foreach ($n in (Get-IdentityAlwaysRefused)) { $names | Should -Not -Contain $n }
        foreach ($n in $names) {
            if ($n -clike '*.ReadWrite.All') { @($data.readwrite_all_allow_list) | Should -Contain $n }
        }
    }
    It 'the Role Based Access Control Administrator row is constrained to cited roles only' {
        $data = Get-IdentityPermissions
        $rbac = @($data.azure_roles | Where-Object name -eq 'Role Based Access Control Administrator')
        $rbac.Count | Should -Be 1
        @($rbac[0].constrained_role_ids).Count | Should -Be 3
        $cited = @($data.constrained_roles | ForEach-Object id)
        foreach ($id in $rbac[0].constrained_role_ids) { $cited | Should -Contain $id }
    }
}

Describe 'refusals (unit, twins)' {
    It 'refuses a row without a citation' {
        $p = Save-Variant { param($d) $d.graph_application_permissions[0].learn = '' }
        { Get-IdentityPermissions -Path $p } | Should -Throw '*identity-row-*'
    }
    It 'refuses a citation that is not a learn.microsoft.com page' {
        $p = Save-Variant { param($d) $d.graph_application_permissions[0].learn = 'https://example.invalid/not-learn' }
        { Get-IdentityPermissions -Path $p } | Should -Throw '*identity-row-uncited*'
    }
    It 'refuses a *.ReadWrite.All permission not on the allow list' {
        $p = Save-Variant { param($d) $d.graph_application_permissions += (New-Row 'Mail.ReadWrite.All') }
        { Get-IdentityPermissions -Path $p } | Should -Throw "*identity-readwrite-all-not-allowed*'Mail.ReadWrite.All'*"
    }
    It 'twin [B2]: a lowercase spelling of an always-refused permission refuses' -ForEach @(
        @{ name = 'directory.readwrite.all' }
        @{ name = 'ROLEMANAGEMENT.READWRITE.DIRECTORY' }
    ) {
        $p = Save-Variant { param($d) $d.graph_application_permissions += (New-Row $name) }
        { Get-IdentityPermissions -Path $p } | Should -Throw "*identity-permission-always-refused*"
    }
    It 'twin [B2]: a harmless name carrying an always-refused id refuses' -ForEach @(
        @{ id = '19dbc75e-c2e2-444c-a770-ec69d8559fc7' }
        @{ id = '9e3f62cf-ca93-4989-b6ce-bf83c28f9fe8' }
    ) {
        $p = Save-Variant { param($d) $r = New-Row 'User.Read.All'; $r.id = $id; $d.graph_application_permissions += $r }
        { Get-IdentityPermissions -Path $p } | Should -Throw "*identity-permission-always-refused*$id*"
    }
    It 'twin [B2]: a lowercase *.readwrite.all not on the allow list refuses' {
        $p = Save-Variant { param($d) $d.graph_application_permissions += (New-Row 'mail.readwrite.all') }
        { Get-IdentityPermissions -Path $p } | Should -Throw "*identity-readwrite-all-not-allowed*"
    }
    It 'accepts a *.ReadWrite.All permission that the allow list names' {
        $p = Save-Variant { param($d) $d.graph_application_permissions += (New-Row 'Mail.ReadWrite.All'); $d.readwrite_all_allow_list += 'Mail.ReadWrite.All' }
        { Get-IdentityPermissions -Path $p } | Should -Not -Throw
    }
    It '[J3-1] refuses <name> as a row even when the allow list names it' -ForEach @(
        @{ name = 'Directory.ReadWrite.All' }
        @{ name = 'RoleManagement.ReadWrite.Directory' }
    ) {
        $p = Save-Variant { param($d) $d.graph_application_permissions += (New-Row $name); $d.readwrite_all_allow_list += $name }
        { Get-IdentityPermissions -Path $p } | Should -Throw "*identity-permission-always-refused*'$name'*"
    }
    It '[J3-1] refuses an allow list that names <name>, with no such row' -ForEach @(
        @{ name = 'Directory.ReadWrite.All' }
        @{ name = 'RoleManagement.ReadWrite.Directory' }
    ) {
        $p = Save-Variant { param($d) $d.readwrite_all_allow_list += $name }
        { Get-IdentityPermissions -Path $p } | Should -Throw "*identity-permission-always-refused*'$name'*"
    }
    It '[J3-1] the always-refused list is code, not data' {
        (Get-IdentityAlwaysRefused) | Should -Be @('Directory.ReadWrite.All', 'RoleManagement.ReadWrite.Directory')
        $raw = Get-Content -LiteralPath (Join-Path (Get-RepoRoot) 'lib' 'identity' 'IdentityPermissions.ps1') -Raw
        $raw | Should -Match "'Directory\.ReadWrite\.All', 'RoleManagement\.ReadWrite\.Directory'"
    }
    It 'refuses an Azure role not scoped to the resource group' {
        $p = Save-Variant { param($d) $d.azure_roles[0].scope = 'subscription' }
        { Get-IdentityPermissions -Path $p } | Should -Throw '*identity-row-scope*'
    }
    It 'refuses a constraint on a role with no cited constrained_roles row' {
        $p = Save-Variant { param($d) $d.azure_roles[1].constrained_role_ids += '99999999-9999-9999-9999-999999999999' }
        { Get-IdentityPermissions -Path $p } | Should -Throw '*identity-constraint-uncited*'
    }
    It 'refuses a duplicate row' {
        $p = Save-Variant { param($d) $d.graph_application_permissions += $d.graph_application_permissions[0] }
        { Get-IdentityPermissions -Path $p } | Should -Throw '*identity-row-duplicate*'
    }
}

Describe 'ReadWrite.All classifier (property, 400 generated names, seed 20261220)' {
    It 'refuses exactly the *.ReadWrite.All names outside the allow list and accepts the rest' {
        $rng = [System.Random]::new(20261220)
        $resources = 'Mail', 'Files', 'Sites', 'Calendars', 'Notes', 'Chat', 'Team', 'Device', 'Printer', 'Reports', 'Agreement', 'Place'
        $suffixes = '.Read.All', '.ReadWrite.All', '.ReadWrite', '.Read', '.ReadBasic.All', '.ReadWrite.OwnedBy', '.Create', '.Send'
        $base = Get-Content -LiteralPath $script:DataPath -Raw | ConvertFrom-Json
        $allow = @($base.readwrite_all_allow_list)
        $refusedCount = 0; $acceptedCount = 0
        for ($i = 0; $i -lt 400; $i++) {
            $name = $resources[$rng.Next($resources.Count)] + $suffixes[$rng.Next($suffixes.Count)]
            if ($rng.Next(10) -eq 0) { $name = $name.ToLowerInvariant() }
            $p = Save-Variant { param($d) $d.graph_application_permissions += (New-Row $name) }
            $threw = $false
            try { Get-IdentityPermissions -Path $p | Out-Null } catch { $threw = $true; $_.Exception.Message | Should -Match 'identity-readwrite-all-not-allowed' }
            # B2: case-insensitive, so a lowercase spelling is the same permission.
            $expected = ($name -like '*.ReadWrite.All') -and ($allow -notcontains $name)
            $threw | Should -Be $expected -Because "$name"
            if ($threw) { $refusedCount++ } else { $acceptedCount++ }
            Remove-Item -LiteralPath $p -Force
        }
        Write-Host "classifier: refused $refusedCount, accepted $acceptedCount of 400"
        $refusedCount | Should -BeGreaterThan 20
        $acceptedCount | Should -BeGreaterThan 20
    }
}
