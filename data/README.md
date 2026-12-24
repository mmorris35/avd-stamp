# data/

Finite choices and rules the wrapper reads at run time. Nothing here is a secret or a tenant value.
Every file is committed, reviewed and merged like code: only a reviewed pull request changes a value.

| file | holds | read by |
|---|---|---|
| profiles.json | allowed `profile` and `mode` values; `allowed_signers` per profile | `lib/Values.ps1` (profile, mode); signer selection (J3) reads `allowed_signers` |
| confirmations.json | the typed confirmations (apply, undo, enforce), and the prompt texts | `lib/Confirm.ps1` |
| freshness.json | the freshness record's maximum age in days, and the path of the committed catalog | `lib/Freshness.ps1` |
| catalog.json | the committed catalog whose sha256 the freshness record must name | `lib/Freshness.ps1` |
| state-firewall.json | the stamp's rule-name prefix and the between-runs network state, and how long a run waits for the data plane to answer | `lib/StateFirewall.ps1` |
| connect.json | the status card (row labels, value words, reasons), the ONE readiness rule (`connect_ready`: the three rows it uses, the accepted session host statuses, the outside-PC rule), the remote sign-in read and its clicks, and the two address shapes `stamp connect` may open | `lib/Connect.ps1`, `lib/clients/Launcher.ps1` |
| avd.json | the session host VM's name (`session_host.vm_name`, the ONE source: the root module, the leftover-device gate and the fakes all read it); the AVD region, VM size and image lists, the RDP properties, the agent download links, the Entra-join extension, the desktop ARM type; the rehearsal rules (group prefix, tag key, expected session host status, wait cap, network watcher names, values keys) | `modules/avd` (variable validations and resource arguments); `rehearsal/avd-only` (root validation and `lib/Rehearsal.ps1`) |
| ca-templates.json | the Conditional Access templates (conditions, grants, per-field exclusion allow lists), the report-only state value, the emergency-group minimum, the device-class filter pieces, the admin role template ids, the sign-in frequency, the staged-apply parallelism and targets | `modules/ca` (every policy, every guard); `lib/TerraformArgs.ps1` (apply stages); `lib/CaReadback.ps1` (state value) |
| auth-strength.json | the custom strength's combinations, the optional deviceBasedPush behind its input, the multifactor allow list | `modules/authstrength` (the policy and its precondition); `lib/CaReadback.ps1` (expected allowedCombinations) |
| breakglass.json | the emergency group's display name, the account naming, the member minimum, the password length, the operator's delegated scopes (with Learn pages) and the MFA method types reported | `lib/breakglass.ps1` (`stamp breakglass`); `lib/CaReadback.ps1` (the group's display name) |
| intune.json | the Windows compliance policy (every setting's default and Learn citation, the required block scheduled action), the settings-catalog policies (CSP, settingDefinitionId and value per setting), the Graph URLs, API versions and types, the assignment target type with its allow and refused lists, the unassigned-until-enforce state | `modules/intune` (every body and guard); `lib/Readback.ps1` `Invoke-IntuneReadback` (expected values and assignment) |
| singletons.json | the tenant singletons (Security Defaults: Graph URL, property, documented default with its Learn page, the Terraform variable names, who may change it), and where the write-once prior record lives (state storage account container and sha algorithm) | `modules/tenant-singletons` (the held resource); `lib/Singletons.ps1` (record, refusals, restore-before-destroy) |
| workstation.json | `stamp workstation`: the record key and where the record is kept, the wait for the desktop's device (poll, cap), the group member write (URLs, read-back attempts), every line and refusal it prints, the host pool field read back, Learn's words on what a session does when it locks | `lib/Workstation.ps1` (the step, its read-back, the three status rows) |
