# Personal-tenant deployment: Azure CLI user auth and local state. Set ARM_SUBSCRIPTION_ID before
# running (azurerm 5 requires it): export ARM_SUBSCRIPTION_ID=$(az account show --query id -o tsv)
provider "azurerm" {
  features {}

  # azurerm 5 registers no resource providers by default, so name the ones this stack needs: the
  # plan and function app, the storage account, the user-assigned identity and its role
  # assignments, and the test Log Analytics workspace.
  resource_providers_to_register = [
    "Microsoft.Authorization",
    "Microsoft.ManagedIdentity",
    "Microsoft.OperationalInsights",
    "Microsoft.Storage",
    "Microsoft.Web",
  ]

  # The flex module's storage account is keyless, so data-plane reads go through Entra ID.
  storage_use_azuread = true
}

# azapi authenticates exactly like azurerm (the az CLI login here).
provider "azapi" {}
