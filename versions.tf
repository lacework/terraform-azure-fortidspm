# Provider requirements for the scan_engine module.
#
# azurerm is pinned below 4.0: the legacy azurerm_virtual_machine (needed for
# the inline data disk) and the storage_account_name arguments this module
# uses are the 3.x shapes, and a generated root declares no constraint of its own.
#
# azuread is required because graph_roles.tf grants the scan engine's managed
# identity Microsoft Graph app roles. It needs no provider block of its own: it
# picks up credentials from the ARM_* environment variables the caller already
# exports.
#
# azapi lists the VM sizes the subscription may use (main.tf vm_skus); azurerm
# has no data source for that. Same as azuread: no provider block, ARM_* env.
#
# No `provider` block: the location comes from the provider the root passes in.

terraform {
  required_version = ">= 1.2"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 3.107, < 4.0" # default_outbound_access_enabled on azurerm_subnet
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = ">= 2.47, < 4.0"
    }
    azapi = {
      source  = "Azure/azapi"
      version = ">= 2.0, < 3.0" # JMESPath in response_export_values
    }
    lacework = {
      source  = "lacework/lacework"
      version = ">= 2.8.0" # lacework_integration_azure_fortidspm tenant_level first shipped in 2.8.0
    }
  }
}
