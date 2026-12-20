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
