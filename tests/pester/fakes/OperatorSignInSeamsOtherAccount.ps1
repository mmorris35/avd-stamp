# The S3 spike's seams (OperatorSignInSeams.ps1) with one change: the browser signed in as another account than the az login.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'OperatorSignInSeams.ps1')

function New-S3Seams {
    param([Parameter(Mandatory)][hashtable] $Values)
    $tenant = [string] $Values['tenant_id']
    $az = New-FakeAzSignIn -TenantId $tenant -Oid '77777777-7777-7777-7777-777777777777'
    $azJson = ([ordered]@{ accessToken = $az.Token; expires_on = 4102444800; tokenType = 'Bearer' } | ConvertTo-Json -Compress)
    $shared = New-FakeSignInShared
    $t = New-FakeSignInTransport -TenantId $tenant -Oid '88888888-8888-8888-8888-888888888888' -Shared $shared
    return @{
        Transport = $t.Transport
        AzInvoker = { param([string[]] $Arguments) $null = $Arguments; [pscustomobject]@{ exit = 0; stdout = $azJson; stderr = '' } }.GetNewClosure()
        Browser   = New-FakeBrowser -Mode 'valid' -Shared $shared
    }
}
