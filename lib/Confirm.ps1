# Typed confirmations (design v1k sections 3.2 and 3.3). Phrases live in data/confirmations.json, never here.
Set-StrictMode -Version Latest

function Read-TypedLine {
    # Reads one line from the reader. The default reader uses the console; tests pass a scripted reader.
    param([Parameter(Mandatory)][string] $Prompt, [scriptblock] $Reader)
    if ($Reader) { return [string] (& $Reader $Prompt) }
    if ([Console]::IsInputRedirected) {
        Write-Information -MessageData "$Prompt`: " -InformationAction Continue
        return [string] [Console]::In.ReadLine()
    }
    return [string] (Read-Host -Prompt $Prompt)
}

function Confirm-TypedTenant {
    # apply: the operator types the tenant's default domain AND the tenant id; both must equal what Graph returns.
    param(
        [Parameter(Mandatory)] $Graph,
        [scriptblock] $Reader
    )
    $prompts = (Get-StampData 'confirmations').prompts
    $org = $Graph.GetOrganization()
    $expectedDomain = [string] $org.default_domain
    $expectedTenant = [string] $org.tenant_id
    if ([string]::IsNullOrWhiteSpace($expectedDomain) -or -not (Test-Guid $expectedTenant)) {
        throw (New-Refusal 'graph-organization-invalid' 'Graph returned no default domain or no tenant id: refusing to confirm')
    }

    $typedDomain = (Read-TypedLine -Prompt $prompts.domain -Reader $Reader).Trim()
    if ([string]::IsNullOrWhiteSpace($typedDomain)) {
        throw (New-Refusal 'confirm-domain-empty' 'refused: no tenant domain was typed')
    }
    if ($typedDomain -ne $expectedDomain) {
        throw (New-Refusal 'confirm-domain-mismatch' "refused: the typed domain does not match the tenant's default domain")
    }
    $typedTenant = (Read-TypedLine -Prompt $prompts.tenant_id -Reader $Reader).Trim()
    if ([string]::IsNullOrWhiteSpace($typedTenant)) {
        throw (New-Refusal 'confirm-tenant-id-empty' 'refused: no tenant id was typed')
    }
    if ($typedTenant -ne $expectedTenant) {
        throw (New-Refusal 'confirm-tenant-id-mismatch' 'refused: the typed tenant id does not match the tenant')
    }
    return [ordered]@{ tenant_id = $expectedTenant }
}

function Confirm-TypedPhrase {
    # undo and enforce: their own phrase from data/confirmations.json, typed exactly (after trimming).
    param(
        [Parameter(Mandatory)][string] $Name,
        [scriptblock] $Reader
    )
    $data = Get-StampData 'confirmations'
    if (-not $data.phrases.ContainsKey($Name)) {
        throw (New-Refusal 'phrase-undefined' "no confirmation phrase named '$Name' in data/confirmations.json")
    }
    $expected = [string] $data.phrases[$Name]
    $typed = (Read-TypedLine -Prompt "$($data.prompts.phrase) for $Name" -Reader $Reader).Trim()
    if ([string]::IsNullOrWhiteSpace($typed)) {
        throw (New-Refusal 'confirm-phrase-empty' "refused: no phrase was typed for $Name")
    }
    if ($typed -cne $expected) {
        throw (New-Refusal 'confirm-phrase-mismatch' "refused: the typed phrase does not match the $Name phrase")
    }
    return $true
}
