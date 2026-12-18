terraform {
  required_version = ">= 1.17.0, < 2.0.0"

  required_providers {
    # azapi reads bring-your-own workspaces and Application Insights by resource id (any
    # subscription) and, when asked, lists the host keys. 2.10.0 has every argument used here; the
    # tests are run against exactly that version to prove it.
    azapi = {
      source  = "Azure/azapi"
      version = ">= 2.10.0, < 3.0.0"
    }
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 5.0.0, < 6.0.0"
    }
  }
}
