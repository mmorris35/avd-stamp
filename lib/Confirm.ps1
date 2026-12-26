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

function Assert-ValuesTenant {
    # The tenant this run would change is the one the values file names: Graph's tenant id must equal tenant_id, or refuse
    # naming both. Nothing is typed; the domain and id are printed so the operator sees them before any confirmation.
    param([Parameter(Mandatory)] $Graph, [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string] $TenantId)
    $org = $Graph.GetOrganization()
    $domain = [string] $org.default_domain
    $got = [string] $org.tenant_id
    if ([string]::IsNullOrWhiteSpace($domain) -or -not (Test-Guid $got)) {
        throw (New-Refusal 'graph-organization-invalid' 'Graph returned no default domain or no tenant id: refusing to go on')
    }
    if ($got -ine $TenantId) {
        throw (New-Refusal 'tenant-mismatch' "refused: the signed-in tenant is $domain ($got); the values file's tenant_id is '$TenantId'. Sign in to the right tenant or fix the values file")
    }
    Write-StampLog "tenant: $domain ($got), the values file's tenant"
    return [ordered]@{ tenant_id = $got }
}

function Show-PhraseRequest {
    # What will happen, then the exact words to type, alone on their own line. -About names another prompt text (the cycle's).
    # -Fill: what stands in for {name} in the prompt and the words.
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)] $Data, [string] $About = $Name, [hashtable] $Fill = @{})
    if (-not $Data.prompts.ContainsKey($About)) { throw (New-Refusal 'phrase-undefined' "no prompt text named '$About' in data/confirmations.json") }
    foreach ($line in @('') + @($Data.prompts[$About]) + @('', [string] $Data.prompts.instruction, '', "    $($Data.phrases[$Name])", '')) { foreach ($k in $Fill.Keys) { $line = ([string] $line).Replace("{$k}", [string] $Fill[$k]) }; Write-Information -MessageData $line -InformationAction Continue }
}

function Confirm-TypedPhrase {
    # The named phrase from data/confirmations.json, shown in the prompt and typed exactly (after trimming).
    # -Note: a sentence of this run that belongs to the question. The terminal has it in the log just above; the page adds it.
    param(
        [Parameter(Mandatory)][string] $Name,
        [scriptblock] $Reader,
        [hashtable] $Fill = @{},
        [string] $Note = ''
    )
    $data = Get-StampData 'confirmations'
    if (-not $data.phrases.ContainsKey($Name)) {
        throw (New-Refusal 'phrase-undefined' "no confirmation phrase named '$Name' in data/confirmations.json")
    }
    $expected = [string] $data.phrases[$Name]
    foreach ($k in $Fill.Keys) { $expected = $expected.Replace("{$k}", [string] $Fill[$k]) }
    Show-PhraseRequest -Name $Name -Data $data -Fill $Fill
    # C3: the phrase's NAME (never its words) goes to the progress file before the line is read, so a page knows what to ask.
    $more = [ordered]@{}
    if ($Fill.Count -gt 0) { $more['fill'] = $Fill }
    if ($Note) { $more['note'] = $Note }
    Write-StampProgress -Kind ([string] (Get-StampData 'terraform').progress.confirm_kind) -Id $Name -State started -More $more
    $typed = (Read-TypedLine -Prompt ([string] $data.prompts.entry) -Reader $Reader).Trim()
    if ([string]::IsNullOrWhiteSpace($typed)) {
        throw (New-Refusal 'confirm-phrase-empty' "refused: no phrase was typed for $Name")
    }
    if ($typed -cne $expected) {
        throw (New-Refusal 'confirm-phrase-mismatch' "refused: the typed phrase does not match the $Name phrase")
    }
    return $true
}
