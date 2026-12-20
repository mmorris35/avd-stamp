# tflint configuration. CI installs tflint and this ruleset by exact version
# and checks each download against a sha256 before running.
plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "azurerm" {
  enabled = true
  version = "0.33.0"
  source  = "github.com/terraform-linters/tflint-ruleset-azurerm"
}
