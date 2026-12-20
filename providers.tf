# All four providers authenticate as the machine-bound stamp identity through
# OpenID Connect: the provider fetches a client assertion from a local endpoint
# (GET <oidc_request_url>?audience=api://AzureADTokenExchange with a Bearer
# per-run token, answered with {"value":"<jwt>"}). The URL and token are
# ephemeral, sensitive variables, so they are never written to a plan or state.
# Azure CLI fallback is off for every provider.
#
# Provider arguments, per each provider's own documentation for the pinned version:
# - hashicorp/azurerm 5.16.0: use_oidc, oidc_request_url, oidc_request_token
#   (internal/provider/provider.go; env fallbacks ARM_USE_OIDC, ARM_OIDC_REQUEST_URL, ARM_OIDC_REQUEST_TOKEN)
# - hashicorp/azuread 3.10.0: docs/index.md, "When authenticating as a Service Principal using Open ID Connect"
# - microsoft/msgraph 0.6.0: docs/index.md, oidc_request_token / oidc_request_url / use_oidc / use_cli
# - azure/azapi 2.14.0: docs/index.md, oidc_request_token / oidc_request_url / use_oidc

provider "azurerm" {
  features {}

  tenant_id       = var.tenant_id
  client_id       = var.client_id
  subscription_id = var.subscription_id

  use_oidc           = true
  oidc_request_url   = var.oidc_request_url
  oidc_request_token = var.oidc_request_token
  use_cli            = false
}

provider "azuread" {
  tenant_id = var.tenant_id
  client_id = var.client_id

  use_oidc           = true
  oidc_request_url   = var.oidc_request_url
  oidc_request_token = var.oidc_request_token
  use_cli            = false
}

provider "msgraph" {
  tenant_id = var.tenant_id
  client_id = var.client_id

  use_oidc           = true
  oidc_request_url   = var.oidc_request_url
  oidc_request_token = var.oidc_request_token
  use_cli            = false
}

provider "azapi" {
  tenant_id       = var.tenant_id
  client_id       = var.client_id
  subscription_id = var.subscription_id

  use_oidc           = true
  oidc_request_url   = var.oidc_request_url
  oidc_request_token = var.oidc_request_token
  use_cli            = false
}
