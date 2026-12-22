terraform {
  required_version = "~> 1.15.0"
}

# No resources (J11). The stamp identity's app registration, its certificate credential, its role grants AND its fencing (the
# workload-identity location fence: a named location from allowed_ip_ranges and a Conditional Access policy targeting the
# stamp's service principal) are created by `stamp bootstrap` under the operator's sign-in, OUTSIDE Terraform state
# (lib/identity/Bootstrap.ps1, lib/identity/Fence.ps1; data/identity-fence.json), so undo can never destroy the identity it
# runs as or the fence that bounds it. The module keeps the identity inputs for plan and validate and claims nothing.
