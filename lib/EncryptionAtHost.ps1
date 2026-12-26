# Encryption at host, from the first desktop on (data/avd.json encryption_at_host). Three places use this file:
#   stamp bootstrap   reads the subscription feature under the operator's sign-in, registers it when it is missing, waits to
#                     the data cap, and after it reads registered registers the resource provider again, once. A feature
#                     still not registered at the cap is said and never stops bootstrap.
#   stamp plan        decides the value. The VM that exists is read FIRST: when it has encryption at host the value is true,
#                     whatever the feature read says (sending false would turn it off, and may stop the VM to do so). A VM
#                     that exists and cannot be read refuses. Otherwise the feature must read registered: any other state,
#                     or a feature that cannot be read, refuses the plan (encryption-at-host-not-registered) and says to
#                     run bootstrap. A desktop built without it gets a line saying what turning it on does.
#   stamp apply       passes the value the plan recorded and reads nothing again, so a registration that finishes between
#                     plan and apply cannot make a change the plan did not show.
# The feature is a subscription-scope read, and the stamp identity's roles stop at its resource group, so the feature is
# read under the operator's sign-in (the bootstrap client plan already uses); the VM is read as the stamp identity.
Set-StrictMode -Version Latest

function Get-EncryptionAtHostRules { return (Get-StampData 'avd').encryption_at_host }

function Get-EncryptionAtHostFeatureUrl {
    param([Parameter(Mandatory)][string] $SubscriptionId, [string] $Suffix = '')
    $r = Get-EncryptionAtHostRules
    if (-not (Test-Guid $SubscriptionId)) { throw (New-Refusal 'subscription-id-shape' 'refused: subscription_id is not a GUID') }
    return "https://management.azure.com/subscriptions/$SubscriptionId/providers/Microsoft.Features/providers/$($r.provider_namespace)/features/$($r.feature_name)$Suffix`?api-version=$($r.api_version)"
}

function Read-EncryptionAtHostFeature {
    # The feature's state as the service words it (Registered, Registering, NotRegistered, ...). Throws when the read fails.
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)][string] $SubscriptionId)
    $read = $Client.Invoke('GET', (Get-EncryptionAtHostFeatureUrl -SubscriptionId $SubscriptionId), $null)
    return [string] (Get-LiveField (Get-LiveField $read 'properties') 'state')
}

function Complete-EncryptionAtHostFeature {
    <#
      .SYNOPSIS
      stamp bootstrap. Reads the feature. When it does not read registered: registers it ONCE (not again while the service
      says a registration is in progress), notes in state_dir that a registration is pending, and polls to the data cap.
      When it reads registered and a registration was pending (from this run or an earlier one), the resource provider is
      registered again, once, and waited for (Learn: the register command "suggests running az provider register ... after
      the feature is registered to propagate the changes"); the note is then removed. A feature not registered at the cap,
      a provider still registering, or a read or registration the service refuses, is logged and is NOT an error: it never
      blocks the first connection.
      Returns @{ writes; state; registered }.
    #>
    param([Parameter(Mandatory)] $Client, [Parameter(Mandatory)] $Clock, [Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $SubscriptionId, [Parameter(Mandatory)][string] $StateDir)
    $r = Get-EncryptionAtHostRules
    $want = [string] $r.registered_state
    $marker = Join-Path $StateDir ([string] $r.pending_marker_file)
    $writes = 0
    try {
        $state = Read-EncryptionAtHostFeature -Client $Client -SubscriptionId $SubscriptionId
        if ($state -cne $want) {
            if (@($r.in_progress_states) -cnotcontains $state) {
                $null = $Client.Invoke('POST', (Get-EncryptionAtHostFeatureUrl -SubscriptionId $SubscriptionId -Suffix '/register'), $null)
                $writes++
                Write-StampLog "encryption at host: the subscription feature read $state; registration asked for (a registration, not a purchase)"
            } else { Write-StampLog "encryption at host: the subscription feature reads $state; waiting for it" }
            Write-JsonFile -Path $marker -Value ([ordered]@{ feature = "$($r.provider_namespace)/$($r.feature_name)"; asked_utc = (Get-Date).ToUniversalTime().ToString('o') })
            $reads = 0
            for ($i = 1; $i -le [int] $r.poll.attempts; $i++) {
                $state = Read-EncryptionAtHostFeature -Client $Client -SubscriptionId $SubscriptionId
                $reads = $i
                if ($state -ceq $want) { break }
                if ($i -lt [int] $r.poll.attempts) { $Clock.Sleep([int] $r.poll.wait_seconds) }
            }
            if ($state -cne $want) {
                Write-StampLog ([string] $r.bootstrap_line_not_registered).Replace('{state}', $state).Replace('{reads}', [string] $reads)
                return [ordered]@{ writes = $writes; state = $state; registered = $false }
            }
        }
        if (Test-Path -LiteralPath $marker -PathType Leaf) {
            # Registered now, and not yet followed by the provider registration: once, so the feature takes effect; then waited for.
            try {
                $writes += [int] (Complete-ResourceProviders -Client $Client -Clock $Clock -Rules $Rules -Missing @([string] $r.provider_namespace) -SubscriptionId $SubscriptionId)
                Remove-Item -LiteralPath $marker -Force
                Write-StampLog "encryption at host: the subscription feature reads $want; $($r.provider_namespace) registered again so that it takes effect"
            } catch [StampRefusal] { Write-StampLog "encryption at host: the subscription feature reads $want, but $($r.provider_namespace) did not finish registering again ($($_.Exception.Reason)); run bootstrap again later" }
        } else { Write-StampLog "encryption at host: the subscription feature reads $want" }
    } catch {
        # A read or a registration the service refused: said, never an error: bootstrap itself is done. The plan refuses until the feature is registered.
        Write-StampLog ([string] $r.bootstrap_line_failed).Replace('{reason}', (Get-ReadFailure -ErrorRecord $_))
        return [ordered]@{ writes = $writes; state = 'unread'; registered = $false }
    }
    return [ordered]@{ writes = $writes; state = $state; registered = $true }
}

function Resolve-EncryptionAtHost {
    <#
      .SYNOPSIS
      stamp plan: the value for this plan, @{ enabled; source }. The VM first (as the stamp identity): on there means true.
      A VM that exists and cannot be read refuses (encryption-at-host-vm-unreadable). No VM, or a VM without it: the feature
      (the operator's sign-in) must read registered; any other state or a failed read refuses
      (encryption-at-host-not-registered). A VM without it adds note: what turning it on does, for the plan record.
    #>
    param([Parameter(Mandatory)] $Clients, [Parameter(Mandatory)][hashtable] $V)
    $r = Get-EncryptionAtHostRules
    $ids = Find-StampAvdResources -Arm $Clients.arm -V $V
    $vm = $null
    if ($ids.virtual_machine) {
        try { $vm = $Clients.arm.GetVirtualMachine($ids.virtual_machine) }
        catch { throw (New-Refusal 'encryption-at-host-vm-unreadable' "refused: the desktop's virtual machine exists but could not be read ($((Get-ReadFailure -ErrorRecord $_))), so the plan cannot tell whether encryption at host is on. Nothing is planned: a plan that sent 'off' could turn it off on a desktop that has it") }
        if ($null -ne $vm -and [bool] $vm.encryption_at_host) {
            Write-StampLog "$([string] $r.plan_line_on) (read from the virtual machine)"
            return [ordered]@{ enabled = $true; source = 'vm' }
        }
    }
    # No desktop yet, or one without it: the feature must read registered, or the plan refuses and says to run bootstrap.
    # A desktop is never planned without encryption at host, and a feature that was not read is not taken as registered.
    $state = $null
    try { $state = Read-EncryptionAtHostFeature -Client $Clients.bootstrap -SubscriptionId (Get-RequiredValue -V $V -Key 'subscription_id') }
    catch { throw (New-Refusal 'encryption-at-host-not-registered' ([string] $r.plan_refusal_unread).Replace('{reason}', (Get-ReadFailure -ErrorRecord $_))) }
    if ($state -cne [string] $r.registered_state) { throw (New-Refusal 'encryption-at-host-not-registered' ([string] $r.plan_refusal_not_registered).Replace('{state}', $(if ($state) { $state } else { '(no state)' }))) }
    if ($null -ne $vm) {
        # A desktop built without it: what turning it on does to a running desktop, from the provider's source (data turn_on_source).
        Write-StampLog ([string] $r.plan_line_turning_on)
        return [ordered]@{ enabled = $true; source = 'feature'; note = [string] $r.plan_line_turning_on }
    }
    Write-StampLog ([string] $r.plan_line_on)
    return [ordered]@{ enabled = $true; source = 'feature' }
}

function Write-PlannedDiskNote {
    # stamp apply, before the typed confirmation: what the recorded plan said about the disk of a desktop that exists.
    param([Parameter(Mandatory)] $Plan)
    $key = [string] (Get-EncryptionAtHostRules).plan_record_note_key
    if ($Plan.Contains($key) -and $Plan[$key]) { Write-StampLog "plan summary (run $($Plan.run_id)): $([string] $Plan[$key])" }
}

function Get-EncryptionAtHostTerraformVariables {
    # TF_VAR_<data terraform_variable> = true|false: passed by stamp plan (what Resolve-EncryptionAtHost decided) and by
    # stamp apply (what the plan recorded).
    param([Parameter(Mandatory)][bool] $Enabled)
    return [ordered]@{ "TF_VAR_$([string] (Get-EncryptionAtHostRules).terraform_variable)" = $(if ($Enabled) { 'true' } else { 'false' }) }
}

function Get-PlannedEncryptionAtHost {
    # stamp apply: the value the plan record holds. A record from before the key existed refuses: apply never decides it.
    param([Parameter(Mandatory)] $Plan)
    $key = [string] (Get-EncryptionAtHostRules).plan_record_key
    if (-not $Plan.Contains($key) -or $null -eq $Plan[$key]) { throw (New-Refusal 'plan-stale' "refused: the plan on record (run $($Plan.run_id)) does not say whether encryption at host is on; run stamp plan again") }
    return [bool] $Plan[$key]
}
