# ops/fleet-identity

The fleet-test workload identity: one single-tenant app registration and service principal that an automation agent uses to rehearse the AVD side inside ONE resource group and to READ the identity side, never to write it (fleet identity design v2). It is the product's own bootstrap (`lib/identity/BootstrapPlan.ps1`) run with the `fleet-test` permission profile from `data/identity-permissions.json`; there is no second bootstrap path.

| file | role |
|---|---|
| `Invoke-FleetIdentityBootstrap.ps1` | design section 4: pre-checks, resource group, the plan with `-Profile fleet-test`, the named location, the report-only location policy, the section 2 read-back; `-EnableLocationPolicy` switches the policy on (separate run) |
| `Remove-FleetIdentity.ps1` | design section 5: removes everything above and verifies every count is 0 |
| `lib/FleetIdentity.ps1` | the logic; every Graph and ARM call goes through the client object (`lib/identity/BootstrapClient.ps1` live, on the repository's one REST transport `lib/clients/Http.ps1`; `tests/pester/fakes/FleetIdentityAzure.ps1` in tests) |
| `fleet-az` | the root-owned sudo wrapper for the key host (design section 3, with C1). NOT installed by this repository |
| `values.example.json` | the shape of the operator's private values file |

## What the identity holds (profile fleet-test)

- Graph application permissions: Policy.Read.All, Group.Read.All, Organization.Read.All, DeviceManagementConfiguration.Read.All. No `*ReadWrite*` permission: `lib/identity/IdentityPermissions.ps1` refuses one in a profile named fleet-test, in code, and the read-back refuses one after the bootstrap.
- Azure: Contributor on the one resource group; the custom role `stamp fleet-test reader` on the subscription, with exactly four read actions (data `custom_roles`). No other role; the read-back compares the role's actions with the data file as a set.
- Credential: one certificate (public `.cer` only crosses). No password credential: the plan refuses one before any request, and the read-back refuses one after.

## Values file (outside the repository)

The tenant id, subscription id, group, names and egress address are the operator's own and never live in this public repository. Copy `values.example.json` somewhere private, fill it in, and pass its path with `-Values`. `data/fleet-identity.json` lists exactly the keys it holds and the rules each must meet (lowercase GUIDs, the rehearsal group prefix, a region on the AVD list, one IPv4 address as `/32`).

## Run (operator, Linux or macOS)

The scripts never sign in and never handle a token: every Graph and ARM call goes through the repository's one REST transport (`lib/clients/Http.ps1`) with the operator's delegated token, read once per resource from the operator's own Azure CLI sign-in (`az account get-access-token`) by `lib/clients/Tokens.ps1` and held in memory. The CLI itself is called for that token read and for `az account show` only, and only on Linux or macOS (cmd.exe re-parses arguments passed to `az.cmd`).

```bash
export AZURE_CONFIG_DIR=~/.azure-fleet-identity   # the CLI's folder for this sign-in; without it the scripts look in the stamp's own (lib/clients/AzCli.ps1)
az login --use-device-code --tenant <tenant id>   # the page must show the app "Microsoft Azure CLI" and no other (S2)
az account set --subscription <subscription id>
pwsh ops/fleet-identity/Invoke-FleetIdentityBootstrap.ps1 -Values /private/fleet-identity.values.json -Certificate /private/stamp-fleet-test.cer
# after `stamp enforce` the tenant blocks this device code sign-in: leave --use-device-code out, on a machine with a browser
# ... the section 7 proof as the identity, through the wrapper on the key host ...
pwsh ops/fleet-identity/Invoke-FleetIdentityBootstrap.ps1 -Values /private/fleet-identity.values.json -EnableLocationPolicy
# and, to remove everything:
pwsh ops/fleet-identity/Remove-FleetIdentity.ps1 -Values /private/fleet-identity.values.json
```

Both scripts print the S2 line first, then refuse unless `az account show` returns the values file's tenant and subscription, before any request. Exit codes: 0 ok, 1 error, 2 named refusal.

The bootstrap: (1) read-only pre-checks: a Workload ID licence in `subscribedSkus` (skuPartNumber from data, capabilityStatus Enabled), no application with the display name, no group with the name; (2) the group, tagged `stamp-rehearsal=<group>`; (3 to 5) the plan: application with the certificate, service principal, four app-role grants, Contributor on the group, the custom role defined at and assigned on the subscription; (6) the named location (the egress address) and the location policy (the one service principal, all resources, every location except the named one, block), created report-only; then the read-back; (8) counts only. A partial run is cleaned up by the remover, then run again.

`-EnableLocationPolicy` refuses unless exactly one policy has the name, it is still report-only, and it targets exactly the identity's own service principal; then it asks the operator to type the tenant's default domain and tenant id (`lib/Confirm.ps1`), switches it on, and reads the state back.

The remover checks the group FIRST: it refuses, before deleting anything, a group that does not carry the tag `stamp-rehearsal=<group>` or that holds any resource without it (run `Stop-Rehearsal` first). Then it deletes the location policy, the named location, the role assignments, the custom role, the group (and waits until it is gone), the service principal and the application, hard-deletes both from `deletedItems`, and verifies every count is 0. It is safe to run again.

The section 7 proof (as the identity, through the wrapper): `az account show` returns the tenant and subscription; a Graph GET `/identity/conditionalAccess/policies?$top=1` returns 200; a Graph POST of a named location returns 403; `az group create` in another group name returns AuthorizationFailed.

## The wrapper (`fleet-az`) and the key host

The key pair is made on the key host by root, RSA 3072, with a 30-day self-signed certificate; the private key stays in a root-only 0600 file in a root-only 0700 directory. Root installs `fleet-az` with the four `@...@` values filled in (agent user, tenant id, app id, PEM path; it refuses to run while any placeholder remains), as root:root 0755 under the name the sudoers line uses, and records its sha256. Sudoers holds exactly one line for the agent user, naming the wrapper, with no wildcard and no argument pattern.

What the wrapper does (design v2 section 3 with the v3 delta): refuses unless `SUDO_USER` is the agent user; allows exactly `az`, `terraform` or `pwsh` (literal compare, fixed absolute paths `/usr/bin/az`, `/usr/local/bin/terraform`, `/usr/bin/pwsh`; pwsh runs the rehearsal scripts, whose az and terraform children share the same config dir) or `--whoami`; makes a fresh 0700 dir with `mktemp -d`, removed by a trap on EXIT, INT, TERM, HUP, QUIT and PIPE; as root, uses the PEM only to sign ONE RS256 client assertion (header `x5t#S256`, claims aud = the tenant's token endpoint, iss = sub = the app id, a fresh jti, exp = now + 600 s) with openssl, written into that dir; **C1**: scans the dir for `PRIVATE KEY` and for every line of the PEM's private key block (32+ characters), and on any hit or scan error deletes the dir and refuses (`c1-key-material`); chowns the dir to the agent user; drops with `runuser -u <agent> -- env -i HOME=... PATH=/usr/bin:/usr/local/bin AZURE_CONFIG_DIR=<dir> CHECKPOINT_DISABLE=1 AZURE_CORE_COLLECT_TELEMETRY=0 POWERSHELL_TELEMETRY_OPTOUT=1 ... /bin/bash -c '<readonly script>' fleet-az <tool> "$@"`, where the script (as the agent) runs `az login --service-principal --federated-token "$(< assertion)"`, deletes the assertion file and execs the tool; `--whoami` runs `id -u` through the same function with a script that only execs; returns the tool's exit code.

Why no `az login --certificate` as root: azure-cli keeps the certificate's PATH in its profile and re-reads the PEM on every token request, which the agent can't do (proofs on the key host, 2026-12-20). The telemetry opt-outs matter too: azure-cli's detached telemetry uploader otherwise writes `logs/telemetry.log` into the dir after the wrapper has removed it.

**One call is good for one assertion window (C2, v3).** The assertion is valid for 10 minutes; tokens azure-cli obtains inside that window live about an hour. A call that needs a NEW resource token after minute 10 fails closed (the agent can't sign another assertion), and a run longer than about an hour fails closed too. If a rehearsal apply outlives its token, run `Stop-Rehearsal` (a fresh call, a fresh assertion) to clean up.

Install proofs (root, after install):
- `sudo <wrapper> az account show` works (as the agent user);
- `sudo <wrapper> --whoami` prints the agent user's uid, not 0 (it runs `id -u` through the same drop function as az and terraform);
- `sudo <wrapper> bash` is refused (`tool-not-allowed`);
- after a call, no `/tmp/fleet-az.*` dir remains;
- the C1 scan reports `key-material scan of the config dir: 0 hits` on stderr for a real sign-in;
- `sudo -l -U <agent>` shows exactly the one line.

Rotation: when the 30 days are up the sign-in fails closed. Renewal is a new certificate and a keyCredential swap under the owner's sign-in.

## Mappings

Least privilege and separate identities (NIST SP 800-53 AC-6, AC-2); certificate credential, no shared secret (IA-5); location restriction on a workload identity (AC-17, SC-7); verified removal (AC-2(3)).
