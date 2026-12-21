# ca

Conditional Access (design v1k sections 3.1, 3.2(b), 11 and 13). One `azuread_conditional_access_policy` per template in `data/ca-templates.json`, every one created with `state = enabledForReportingButNotEnforced`. The input `enforced` (root `ca_enforced`, set by the wrapper from the stamp's current record) is the only thing that makes them `enabled`: Terraform is the one writer of Conditional Access state (J7, review B1), and a precondition refuses `enabled` unless `enforced` is true. No condition, value or application id is written in `.tf`.

Guards, all lifecycle preconditions (a `check` block only warns on plan; a precondition fails it by name):
- the emergency group is a read-only data source with a postcondition: missing or fewer than the data minimum (2) refuses the plan;
- the module adds that group to every policy's `excluded_groups` itself (not an input), and a precondition fails any policy without it;
- every exclusion field (excluded users, groups, roles, guests; excluded applications, locations, platforms; an exclude-mode device filter) is compared with the template's `allowed_exclusions`, deny by default, and the plan fails by policy, field and value. A user or group allow list is honoured on the device-class templates only; the stamp-admin group is refused anywhere, in code;
- the MFA policy keeps section 11 A2: all users, all resources, the strength as its only grant control, no narrowing;
- the device-class block-all filter equals the data rendering exactly: `(device.enrollmentProfileName -in [...] -and device.trustType -eq "AzureAD" -and device.operatingSystem -eq "Windows") -or device.deviceId -in [...]`.

Twins are data fixtures under `tests/fixtures/ca-twins/`, the only path `templates_file` accepts, run with `expect_failures` in `tests/ca.tftest.hcl`.

Parallelism: Conditional Access writes are rate limited, so the wrapper applies `module.authstrength` and `module.ca` first as their own stage with `-parallelism=1` (`lib/TerraformArgs.ps1`, values from `data/ca-templates.json` `apply`), then the rest of the root.
