# The wrapper's Terraform argument lists. Check 10 (J4): Conditional Access and authentication strength writes are rate
# limited, so those two modules are applied first, as their own stage, at the parallelism data names. Every value
# comes from data/ca-templates.json 'apply'; nothing here is tuned in code.
Set-StrictMode -Version Latest

function Get-TerraformApplyStages {
    # Returns the ordered stages: @{ name; arguments }. Callers wrap the result in @().
    $apply = (Get-StampData 'ca-templates').apply
    $parallelism = [int] $apply.parallelism
    if ($parallelism -lt 1) { throw (New-Refusal 'apply-parallelism' "data/ca-templates.json apply.parallelism must be at least 1 (got $parallelism)") }
    $caArgs = @('apply', '-input=false', '-auto-approve', "-parallelism=$parallelism") + @($apply.targets | ForEach-Object { "-target=$_" })
    return @(
        [ordered]@{ name = 'ca'; arguments = $caArgs; reason = [string] $apply.reason },
        [ordered]@{ name = 'all'; arguments = @('apply', '-input=false', '-auto-approve'); reason = 'everything else at the default parallelism' }
    )
}
