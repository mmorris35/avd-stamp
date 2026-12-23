# intune

Intune (design v1m sections 5 and 6; job J6). Every object is a `msgraph_resource` (microsoft/msgraph 0.6.0, pinned; each upgrade is gated by a full plan, enforce, undo and re-apply cycle) whose body is built from `data/intune.json`. No setting name, value, CSP path or Graph type is written in `.tf`.

- **One Windows compliance policy** (`windows10CompliancePolicy`, beta: the firewall and antivirus properties exist only there): Secure Boot, code integrity, TPM, firewall, antivirus, antispyware, Defender, real-time protection and signature freshness, and the password and disk settings in the profiles that keep them (`left_out` in data). Every value is an input (`compliance_values`, keyed by Graph property) with its default and Learn citation in data. An unknown key or a value off the allowed list fails the plan by name. The required `scheduledActionsForRule` (one block action) is data too.
- **Settings-catalog policies** (`deviceManagementConfigurationPolicy`, beta), one per data entry, each citing its CSP: the built-in administrator disabled (`LocalPoliciesSecurityOptions/Accounts_EnableAdministratorAccountStatus` = 0), screen lock after inactivity, and Microsoft accounts blocked.
- **Unassigned at apply (check 6).** Intune has no report-only state, so stamp apply assigns nothing (`assigned_count` is 0 and `assignment_state` is data's `unassigned`). The module outputs the `assign` URL per object and the ONE assignment body: the stamp's device group, from the input, as a `groupAssignmentTarget`. Enforce (J7) posts them.
- **Check 4 guard.** The target type must be on data's allow list and off its refused list (All Devices, All Users); the group id must be a GUID. Twins under `tests/fixtures/intune-twins/` (the only path `twins_file` accepts) prove the refusals in `tests/intune.tftest.hcl`.

The Win32 app object with its pinned installer hash, platform scripts and the update ring are later jobs; `installer_sha256` keeps its validation here.
