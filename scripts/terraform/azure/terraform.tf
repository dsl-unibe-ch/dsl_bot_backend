terraform {
  required_version = "= 1.16.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "= 5.3.0"
    }
    azapi = {
      source  = "azure/azapi"
      version = "= 2.12.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "= 3.9.1"
    }

  }
}

