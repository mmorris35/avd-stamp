# The ONE offline world: a directory outside the repo holding the fake tenant that passes every gate and a values file that
# names it. cycle.ps1 -Offline builds it in-process; ui.ps1 -Offline builds the same one through New-PracticeWorld.ps1.
# Needs lib/Common.ps1 and tests/pester/fakes/Clients.ps1 loaded. Synthetic values only.
Set-StrictMode -Version Latest

function New-OfflineStampWorld {
    # Returns @{ root; values; state_dir; fake_dir }. Sets STAMP_FAKE_STATE_DIR and STAMP_FAKE_CLIENTS for this process and
    # the stamp.ps1 processes it starts.
    param([Parameter(Mandatory)][string] $Root, [string] $Reviewer = 'cycle')
    $repo = Get-RepoRoot
    if (-not (Test-Path -LiteralPath $Root)) { New-Item -ItemType Directory -Path $Root | Out-Null }
    $env:STAMP_FAKE_STATE_DIR = Join-Path $Root 'fake'
    $env:STAMP_FAKE_CLIENTS = Join-Path $repo 'tests' 'pester' 'fakes' 'Clients.ps1'
    New-FakeState -Dir $env:STAMP_FAKE_STATE_DIR | Out-Null
    Add-FakeStampTenant
    $fresh = Join-Path $Root 'freshness.json'
    [ordered]@{ reviewed_on = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd'); catalog_sha256 = (Get-FileHash -LiteralPath (Join-Path $repo 'data' 'catalog.json') -Algorithm SHA256).Hash.ToLowerInvariant(); reviewer = $Reviewer } | ConvertTo-Json | Set-Content -LiteralPath $fresh -Encoding utf8
    $stateDir = Join-Path $Root 'state'
    $values = Join-Path $Root 'values.json'
    [ordered]@{
        profile = 'personal-research'; mode = 'CMMC'; prior_records_dir = (Join-Path $Root 'prior'); state_dir = $stateDir; state_storage_account = 'ststampexample'; freshness_record = $fresh
        tenant_id = '11111111-2222-3333-4444-555555555555'; subscription_id = '44444444-4444-4444-4444-444444444444'
        stamp_admin_group_id = '22222222-2222-2222-2222-222222222222'; operator_user_object_id = '77777777-7777-7777-7777-777777777777'
        device_group_id = '33333333-3333-3333-3333-333333333333'; resource_group_name = 'rg-stamp-example'
        state_resource_group_name = 'rg-stamp-state-example'; location = 'eastus'
        # J9: the emergency group id the fake seeds (cross-checked against the group found by name) and the fake VM's device id.
        emergency_group_id = '12121212-1212-1212-1212-121212121212'; vm_device_ids = @('55555555-5555-5555-5555-555555555555')
        # J10: the stamp identity the fake tenant holds (stamp plan resolves client_id to it) and the signer the profile allows.
        client_id = (Get-FakeStampClientId); signer = 'software'; signer_thumbprint = [string] (Get-FakeSignerPair).Info.Thumbprint
        # What a connection needs (stamp bootstrap writes these three): the desktop's user and the Azure Virtual Desktop service principal.
        desktop_user_object_id = '77777777-7777-7777-7777-777777777777'; desktop_user_upn = 'operator@example.onmicrosoft.com'; avd_service_principal_object_id = '99999999-0000-4000-8000-000000000009'
    } | ConvertTo-Json | Set-Content -LiteralPath $values -Encoding utf8
    return [ordered]@{ root = $Root; values = $values; state_dir = $stateDir; fake_dir = $env:STAMP_FAKE_STATE_DIR }
}
