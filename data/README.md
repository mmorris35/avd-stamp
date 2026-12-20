# data/

Finite choices and rules the wrapper reads at run time. Nothing here is a secret or a tenant value.
Every file is committed, reviewed and merged like code: only a reviewed pull request changes a value.

| file | holds | read by |
|---|---|---|
| profiles.json | allowed `profile` and `mode` values; `allowed_signers` per profile | `lib/Values.ps1` (profile, mode); signer selection (J3) reads `allowed_signers` |
| confirmations.json | the typed phrases for undo and enforce, and the prompt texts | `lib/Confirm.ps1` |
| freshness.json | the freshness record's maximum age in days, and the path of the committed catalog | `lib/Freshness.ps1` |
| catalog.json | the committed catalog whose sha256 the freshness record must name | `lib/Freshness.ps1` |
| state-firewall.json | the stamp's rule-name prefix and the between-runs network state | `lib/StateFirewall.ps1` |
| avd.json | the AVD region, VM size and image lists, the RDP properties, the agent download links, the Entra-join extension, the desktop ARM type; the rehearsal rules (group prefix, tag key, expected session host status, wait cap, network watcher names, values keys) | `modules/avd` (variable validations and resource arguments); `rehearsal/avd-only` (root validation and `lib/Rehearsal.ps1`) |
