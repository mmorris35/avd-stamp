terraform {
  required_version = "~> 1.15.0"
}

# Read-only references (J10b, design 3.4): the backend settings the wrapper passes at init. No resource is declared here.
# The state resource group, the storage account, its containers and its data-plane roles are made once by `stamp bootstrap`
# (lib/identity/BootstrapState.ps1, every setting from data/bootstrap.json state), outside the stamp's own state, so undo can
# never destroy the state it runs from. One owner: bootstrap.
