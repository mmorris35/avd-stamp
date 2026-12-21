terraform {
  required_version = "~> 1.15.0"

  # The same exact pin as the root versions.tf and .terraform.lock.hcl (CI runs init -lockfile=readonly).
  required_providers {
    azuread = {
      source  = "hashicorp/azuread"
      version = "= 3.10.0"
    }
  }
}
