# authstrength

The custom multifactor authentication strength (design v1k section 11), created through `msgraph_resource` because hashicorp/azuread 3.10.0 has no resource for `authenticationStrengthPolicy`. The combinations are data (`data/auth-strength.json`): six fixed combinations plus `deviceBasedPush` behind `allow_device_based_push` (default false). A precondition refuses any combination not on the data file's multifactor allow list, so `password` alone and both Temporary Access Pass modes can never be stamped. The read-back compares Graph's `allowedCombinations` with the same data, exactly.

The combinations are set when the strength is created and never patched: Graph refuses that PATCH, and it returns the list in its own order, which would look like a change on every plan (`ignore_changes`). To change them on a stamped tenant, run undo and apply again; until then the read-back reports the difference.
