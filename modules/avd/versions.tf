terraform {
  required_version = "~> 1.15.0"

  # The same exact pins as the root versions.tf and .terraform.lock.hcl (CI runs init -lockfile=readonly).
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
}
