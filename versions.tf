terraform {
  # Terraform 1.15 line only; CI runs exactly 1.15.9.
  required_version = "~> 1.15.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "= 5.16.0"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "= 3.10.0"
    }
    # msgraph pinned 2026-12-19 (owner decision): each upgrade is gated by a full plan, enforce, undo and re-apply cycle.
    msgraph = {
      source  = "microsoft/msgraph"
      version = "= 0.6.0"
    }
    azapi = {
      source  = "azure/azapi"
      version = "= 2.14.0"
    }
    # random: the session host's local administrator password (modules/avd), sensitive and never an output.
    random = {
      source  = "hashicorp/random"
      version = "= 3.9.1"
    }
  }

  # Partial backend configuration: the storage account, container and key are
  # supplied at init time by the wrapper, never committed. State access uses the
  # same OIDC identity as the providers.
  backend "azurerm" {
    use_oidc = true
  }
}
