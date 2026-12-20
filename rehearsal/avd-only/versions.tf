terraform {
  required_version = "~> 1.15.0"

  # Only azurerm and azapi (plus random, pulled in by the module): no azuread, no msgraph. The rehearsal
  # cannot reach Entra, Intune or Conditional Access by structure (tests/pester/Rehearsal.Tests.ps1 greps for that).
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "= 5.16.0"
    }
    azapi = {
      source  = "azure/azapi"
      version = "= 2.14.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "= 3.9.1"
    }
  }

  # Local state OUTSIDE the repo working tree [R1]: Start-Rehearsal passes -backend-config="path=<state_dir>/terraform.tfstate"
  # from the values file (Terraform does not allow a variable inside a backend block, so the path is partial
  # configuration). State holds the registration token and the admin password in plain text, which is why the
  # script refuses a path inside the repo and a directory whose mode is not 0700 (or whose Windows ACL names
  # anyone but the current user).
  backend "local" {}
}
