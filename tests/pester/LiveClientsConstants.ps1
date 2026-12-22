# Constants for LiveClients.Tests.ps1. Dot-sourced at the top of the file (discovery: the -ForEach tables read them) AND in
# BeforeAll (run: the tests read them), because Pester runs top-level code at discovery only. Documentation values only.
$script:T = '11111111-2222-3333-4444-555555555555'
$script:S = '44444444-4444-4444-4444-444444444444'
$script:C = '0c0c0c0c-0000-4000-8000-00000000000c'
$script:G = 'https://graph.microsoft.com/v1.0'
$script:GB = 'https://graph.microsoft.com/beta'
$script:A = 'https://management.azure.com'
$script:StAcct = "/subscriptions/$script:S/resourceGroups/rg-state-example/providers/Microsoft.Storage/storageAccounts/ststampexample"
$script:LiveValues = @{ profile = 'personal-research'; mode = 'CMMC'; signer = 'software'; tenant_id = $script:T; subscription_id = $script:S; client_id = $script:C; state_storage_account = 'ststampexample' }
