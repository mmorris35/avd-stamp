# state

Stub for the private state location (job J2). The module will describe the storage account, container and key that hold Terraform state, so the wrapper can pass them as a partial backend configuration and apply the per-run state firewall rule. It creates no resources yet: the storage account itself is made once by `stamp bootstrap`, outside the stamp's own state, so undo never deletes the state it runs from.
