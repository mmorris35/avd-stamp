# Pre-S1 test harness, NOT the product path: the operator's own Azure CLI sign-in (use_cli = true). The product
# root (../../providers.tf) keeps J1's OIDC-only providers. No azuread or msgraph provider block exists here.
provider "azurerm" {
  features {}

  subscription_id = var.subscription_id
  use_cli         = true
}

provider "azapi" {
  subscription_id = var.subscription_id
  use_cli         = true
}
