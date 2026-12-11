variable "resource_group_name" { type = string }
variable "resource_group_location" { type = string }
variable "vnet_id" { type = string }

variable "tags" {
  type    = map(string)
  default = {}
}

variable "postgres_server_name" { type = string }
variable "postgres_sku_name" { type = string }
variable "postgres_storage_mb" { type = number }
variable "postgres_version" { type = string }
variable "postgres_subnet_name" { type = string }
variable "postgres_subnet_address_prefix" { type = string }
variable "postgres_nsg_name" { type = string }
variable "postgres_auto_grow_enabled" { type = bool }
variable "storage_public_network_access_enabled" { type = bool }

variable "storage_account_name" { type = string }
variable "backup_retention_days" { type = number }
