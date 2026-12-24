# The desktop's agent is installed and registered ONCE per virtual machine (data/avd.json agent.registration).
# The host pool's registration token lives agent.registration_token_hours. When it has run out the service answers without
# it, the provider drops it from the state, and a plan would make a new one and send it to the run command, which would
# install the agent again on a working desktop. So:
#   modules/avd       the run command never follows a later token or script (lifecycle ignore_changes); a virtual machine
#                     that is replaced or rebuilt gets a new run. The token is made only when the plan asks for it.
#   stamp plan        asks for it. If the plan would then make a NEW token that no run of the agent's setup needs, it is made
#                     again without one. Nothing changes for a desktop that has registered, before or after the token runs out.
#   stamp apply       passes the value the plan recorded.
# What this file reads (rule 7): data/avd.json (reviewed pull request only) and the plan's own list of changes.
Set-StrictMode -Version Latest

function Get-AgentRegistrationRules { return (Get-StampData 'avd').agent.registration }

function Test-UnneededAgentToken {
    # Whether a plan would make a new registration token although the agent's setup would not run (create or replace).
    param([AllowNull()] $Plan)
    $rules = Get-AgentRegistrationRules
    $changes = if ($null -ne $Plan -and $Plan.Contains('changes')) { @($Plan.changes | Where-Object { $null -ne $_ }) } else { @() }
    $makes = { param([string] $Address) @($changes | Where-Object { [string] $_.address -ceq $Address -and [string] $_.action -cin 'create', 'replace' }).Count -gt 0 }
    return ((& $makes ([string] $rules.token_address)) -and -not (& $makes ([string] $rules.run_command_address)))
}

function Get-AgentRegistrationTerraformVariables {
    param([Parameter(Mandatory)][bool] $Needed)
    return [ordered]@{ "TF_VAR_$([string] (Get-AgentRegistrationRules).terraform_variable)" = $(if ($Needed) { 'true' } else { 'false' }) }
}

function Get-PlannedAgentRegistration {
    # stamp apply: the value the plan record holds. A record from before the key existed refuses: apply never decides it.
    param([Parameter(Mandatory)] $Plan)
    $key = [string] (Get-AgentRegistrationRules).plan_record_key
    if (-not $Plan.Contains($key) -or $null -eq $Plan[$key]) { throw (New-Refusal 'plan-stale' "refused: the plan on record (run $($Plan.run_id)) does not say whether the desktop's agent has to register; run stamp plan again") }
    return [bool] $Plan[$key]
}
