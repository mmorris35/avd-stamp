# tenant-singletons

Tenant-wide settings that exist before the stamp (design v1m section 3.6). Nothing here is created or deleted: Security Defaults (`/policies/identitySecurityDefaultsEnforcementPolicy`, property `isEnabled`) is **held** through `msgraph_update_resource` (microsoft/msgraph 0.6.0).

**Gate (W2), read 2026-12-21 from the provider's docs/resources/update_resource.md at v0.6.0:** "When `msgraph_update_resource` is deleted, no operation will be performed, and these properties will stay unchanged." Destroy is a state-only drop, the case section 3.6 planned for, so restore is an explicit wrapper step.

The wrapper (`lib/Singletons.ps1`, driven by `data/singletons.json`) does the rest:
- **apply:** reads the current value from Graph, and writes the write-once prior record (current value, read time, content sha256) to the private state storage account, container `prior`, blob `securityDefaults.json`, then reads it back. That account is the ONE record location on the live path (review N1); offline the fake storage client stands for it. Apply refuses, by name, a singleton whose current value differs from its documented default and has no record (a crashed earlier run cannot save the stamped value as "prior"), a record that cannot be written or read back, and a record whose sha does not match its content. Then it passes the recorded value as both `security_defaults_current` and `security_defaults_is_enabled`, so the plan holds the value as it is.
- **J6 never changes isEnabled** (review B1): the module's precondition refuses `is_enabled != current` unless `allow_change`, which only enforce (J7) sets. Twin: `tests/singletons.tftest.hcl`.
- **undo (restore-before-destroy):** reads the record (missing: refused by name; sha mismatch: refused), PATCHes the recorded value back, reads it back (a mismatch refuses), and only then runs `terraform destroy`.
- **readback:** per singleton, the current value and whether the prior record exists.

Without the wrapper (no current value), the singleton is skipped and named in `skipped_singletons`, never defaulted.
