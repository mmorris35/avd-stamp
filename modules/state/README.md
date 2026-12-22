# state

Read-only references for the private state location (design 3.4). The module declares no resource: it maps the inputs
(`resource_group_name`, `location`, the container name and the state key) to the `backend_settings` output the wrapper reads
when it builds the partial backend configuration at init.

The state resource group, the storage account (shared key off, public access closed between runs, selected networks with no
IP rule, TLS 1.2, blob versioning on), its two containers and the Storage Blob Data Contributor assignments for the stamp
identity and the operator are created once by `stamp bootstrap` (J10b; `lib/identity/BootstrapState.ps1`, settings in
`data/bootstrap.json` `state`), outside the stamp's own Terraform state, so `stamp undo` never deletes the state it runs
from and `stamp verify-clean` names them as kept. Nothing in Terraform claims them: bootstrap is the one owner.
