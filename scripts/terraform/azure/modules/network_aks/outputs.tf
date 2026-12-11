output "AKS_SUBNET_ID" { value = azapi_resource.subnet.id }
output "VNET_ID" { value = azurerm_virtual_network.this.id }