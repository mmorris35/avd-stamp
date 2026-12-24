# rehearsal/avd-only

A **pre-S1 test harness**, never the product path. It deploys ONLY `modules/avd` into one dedicated resource group with the operator's own Azure CLI sign-in (`use_cli = true`), and tears it down. Nothing in Entra, Intune or Conditional Access is touched: `entra_join` is the literal `false` in `main.tf` (no variable exists for it), there are no role assignments and no user assignment to the application group, and the root has no azuread or msgraph provider. The product root (`../../providers.tf`) keeps the OIDC-only providers of J1.

The owner's ask (2026-12-20): test only the spin-up and teardown of the desktop on an existing tenant, without anything that needs a licence. This is that test: the host pool, workspace, application group, network, Log Analytics and one Trusted Launch session host with the AVD agent registered. Connecting to the desktop needs a licence and is not part of the rehearsal.

## Files

| file | role |
|---|---|
| `versions.tf`, `providers.tf` | azurerm 5.16.0, azapi 2.14.0, random 3.9.1 (the same pins and lock hashes as the root); `backend "local" {}` filled by the script; CLI sign-in |
| `variables.tf`, `main.tf`, `outputs.tf` | the module call with `entra_join = false` and the rehearsal tag; the group name must start with the prefix in `data/avd.json` (`rehearsal.resource_group_prefix`, `stamp-rehearsal-`) |
| `Start-Rehearsal.ps1` | provider registered? subscription NAME and id printed; `terraform init` (state path from the values file), `plan`; the typed subscription id; `apply`; then the session host read back until it is registered (a heartbeat at or after the apply began) and healthy except the expected unjoined checks (`rehearsal.session_host_pass`; 15-minute cap from data) |
| `Stop-Rehearsal.ps1` | `terraform destroy`; VERIFY: `az group exists` is false and no resource carries the tag `stamp-rehearsal=<group>` (the tag listing is eventually consistent, so it is polled every `rehearsal.leftover_poll_seconds` up to `rehearsal.leftover_wait_minutes` until it is empty; the rule stays 0 leftovers); `NetworkWatcherRG` / `NetworkWatcher_<region>` named as created by Azure automatically, left in place; then the state file AND `terraform.tfstate.backup` are deleted |
| `lib/Rehearsal.ps1` | the helpers; refusals come from the wrapper's `lib/Common.ps1` |
| `values.example.json` | the shape of the operator's values file (never commit a real one) |
| `tests/rehearsal.tftest.hcl` | offline plan with mock providers: `terraform -chdir=rehearsal/avd-only test` |

Twins for every refusal: `tests/pester/Rehearsal.Tests.ps1` (fake az, terraform and clock in `tests/pester/fakes/RehearsalClients.ps1`).

## Values file (outside the repo)

```json
{
  "subscription_id": "<lowercase GUID, the one az account show returns>",
  "resource_group_name": "stamp-rehearsal-01",
  "location": "eastus",
  "vm_size": "Standard_D4as_v5",
  "state_dir": "/absolute/path/outside/the/repo"
}
```

`state_dir` must exist, lie outside the repository working tree and be mode 0700 (Windows: an ACL naming only you). The Terraform state written there holds the host pool registration token and the VM's local administrator password in plain text; both scripts refuse by name otherwise (`state-dir-in-repo`, `state-dir-mode`). The scripts never print either value and never run `terraform output -json` or `terraform show`.

## Run

```powershell
az login                                   # the operator's own sign-in; az account set -s <id> if needed
pwsh rehearsal/avd-only/Start-Rehearsal.ps1 -Values /path/to/values.json
# ... type the subscription id when asked ...
pwsh rehearsal/avd-only/Stop-Rehearsal.ps1 -Values /path/to/values.json
```

Exit codes: 0 ok, 1 error, 2 named refusal or failure. A failed spin-up (for example `session-host-not-healthy: SxSStackListenerCheck HealthCheckFailed`) leaves the state in place so `Stop-Rehearsal` can still clean up.

What the scripts read: `az account show` (subscription id and name), `az provider show --namespace Microsoft.DesktopVirtualization` (registrationState), the ARM GET `.../hostPools/<name>/sessionHosts?api-version=2024-04-03` (`properties.status`, `lastHeartBeat`, `sessionHostHealthCheckResults[].healthCheckName/healthCheckResult`), `az group exists`, `az resource list --tag`, `az network watcher list`, the values file, `data/avd.json`.

What "up" means here: the rehearsal host joins nothing (entra_join false), so the service's `DomainJoinedCheck` and `DomainTrustCheck` fail and the host is not `Available` (Learn: a host that fails the domain-join check cannot take connections). The pass rule in `data/avd.json` (`rehearsal.session_host_pass`) is: status one of the accepted list, a heartbeat at or after the moment the apply began, `SxSStackListenerCheck` reported as succeeded, and every other reported check succeeded except the two expected domain checks. The heartbeat reference is the apply, not the wait: an unjoined host's `lastHeartBeat` is written once, at registration (inside the apply's run command), and does not advance afterwards even while the agent stays connected to the broker and keeps running its health checks (live rehearsal 2026-12-21: unchanged for 24 minutes; a `Restart-Service RDAgentBootLoader` moved `updateState` to Succeeded and `lastHeartBeat` not at all). A heartbeat from before the apply began is a host left over from an earlier registration and never passes. It proves the agent registered and the host is otherwise healthy, never that a user can connect. The product path (entra_join true) must reach `Available`.

The agent MSIs are checked before the registration token is used: each must carry a Valid Authenticode signature whose signer organisation is `data/avd.json` `agent.signer_organization`, or the run command fails by name.

## Cost

Rehearsal defaults: `Standard_D4as_v5` in `eastus` (4 vCPU, 16 GiB), Windows, Premium SSD OS disk, no public IP.

Azure retail price read from the Azure Retail Prices API (`https://prices.azure.com/api/retail/prices`, filter `armRegionName eq 'eastus' and armSkuName eq 'Standard_D4as_v5' and priceType eq 'Consumption'`) on 2026-12-20: **Virtual Machines Dasv5 Series Windows, D4as v5: USD 0.356 per hour** (the Linux-rate meter is USD 0.172 per hour; the VM is created with `license_type = "Windows_Client"`, which bills the Linux rate only where the tenant holds a qualifying Windows licence). Plus the Premium SSD P10 disk and a small Log Analytics ingestion: under USD 0.40 per hour while running; Start VM on Connect is on, but the rehearsal VM is left running until you stop it.

**Stop-Rehearsal deletes the whole group.** Nothing from the rehearsal is meant to outlive it; the only thing Azure leaves behind is its own `NetworkWatcherRG`, which the script names and does not touch.

## Existing-group mode

Add `"use_existing_group": true` to the values file (default `false`) to rehearse inside a resource group that already exists, for example the one the fleet-test identity bootstrap creates (`ops/fleet-identity`), where that identity holds its only Contributor assignment. The root then passes `create_resource_group = false` to the module, which reads the group instead of creating it. In this mode `Stop-Rehearsal` destroys the rehearsal's resources and verifies that nothing carries the tag `stamp-rehearsal=<group>`, but KEEPS the group and never deletes it: deleting it would delete the identity's role assignment with it. The group still must carry the rehearsal prefix. `ops/fleet-identity/Remove-FleetIdentity.ps1` deletes it later.
